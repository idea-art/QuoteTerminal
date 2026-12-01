#!/usr/bin/env python3
"""QuoteTerminal SQLite 数据层（Python 写端）。

设计目标：
  - 清单 + K线 + 快照入 SQLite，作为 Swift 端按需读取的真相源，
    消灭"每次 reload 全量 decode 6MB bridge.json"的内存峰值。
  - bridge.json / live.json 继续写，作为 DB 不可用时的降级回退，功能零损失。
  - 零第三方依赖：仅用标准库 sqlite3，兼容刷新进程的 Python 3.9。

WAL 模式：写端(full 刷新,低频)与读端(App 按需查询,高频)可并发，读不阻塞写。

CLI:
  python3 sqlite_store.py --selftest      纯内存库自检，不碰真实数据
  python3 sqlite_store.py --migrate       从 bridge.json + plist 一次性导入现有数据
  python3 sqlite_store.py --stats         打印真实库的表行数与体积
"""
import json
import os
import plistlib
import sqlite3
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
DB_PATH = HERE / "quotes.sqlite3"
SCHEMA = json.loads((HERE / "sqlite_schema.json").read_text(encoding="utf-8"))
SCHEMA_VERSION = int(SCHEMA["schema_version"])

# 与 sync_watchlist.py 完全一致的 plist 合并规则（DB 迁移时用）
PLIST_PATH = Path(os.path.expanduser("~/Library/Preferences/com.frank.quoteterminal.plist"))
ADDED_KEY = "QuoteTerminal.addedWatchlist"
REMOVED_KEY = "QuoteTerminal.removedCodes"

DDL = """
CREATE TABLE IF NOT EXISTS meta (
  key TEXT PRIMARY KEY, value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS watchlist (
  code TEXT PRIMARY KEY, name TEXT NOT NULL, market TEXT NOT NULL,
  sort_order INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS klines (
  code TEXT PRIMARY KEY, bars TEXT NOT NULL,
  bar_count INTEGER NOT NULL, updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS quotes (
  code TEXT PRIMARY KEY, payload TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS minutes (
  code TEXT PRIMARY KEY, points TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS news (
  code TEXT PRIMARY KEY, items TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS holdings (
  code TEXT PRIMARY KEY, points TEXT NOT NULL, updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_watchlist_order ON watchlist(sort_order);
"""


def connect(path: Path = DB_PATH) -> sqlite3.Connection:
    """打开连接并建表；WAL 允许读写并发。path 可为 ':memory:'（自检）。"""
    if str(path) == ":memory:":
        con = sqlite3.connect(":memory:")
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        con = sqlite3.connect(str(path), timeout=10)
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("PRAGMA synchronous=NORMAL")
    con.executescript(DDL)
    return con


def _set_meta(con, key, value):
    con.execute(
        "INSERT INTO meta(key,value) VALUES(?,?) "
        "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
        (key, str(value)),
    )


def schema_ok(con) -> bool:
    row = con.execute("SELECT value FROM meta WHERE key='schema_version'").fetchone()
    return bool(row) and int(row[0]) == SCHEMA_VERSION


def _plist_watchlist():
    """从 plist 读 (added, removed)，与 sync_watchlist 逻辑一致。"""
    added, removed = [], []
    if not PLIST_PATH.exists():
        return added, removed
    try:
        d = plistlib.loads(PLIST_PATH.read_bytes())
    except Exception:
        return added, removed
    a = d.get(ADDED_KEY)
    if isinstance(a, bytes):
        try:
            a = json.loads(a)
        except Exception:
            a = []
    added = [w for w in (a or []) if isinstance(w, dict) and w.get("code")]
    removed = [str(c) for c in (d.get(REMOVED_KEY) or [])]
    return added, removed


def effective_watchlist(bridge):
    """最终清单 = bridge 基线 - 删除 + 新增（去重保序），与 App/刷新进程一致。"""
    base = bridge.get("watchlist", [])
    added, removed = _plist_watchlist()
    rm = set(removed)
    result = [w for w in base if w.get("code") not in rm]
    have = {w.get("code") for w in result}
    for w in added:
        c = w["code"]
        if c not in have and c not in rm:
            result.append({"code": c, "name": w.get("name", c.upper()),
                           "market": w.get("market", "?")})
            have.add(c)
    return result


def write_watchlist(con, items):
    """全量替换清单表（低频 full 刷新调用，事务保证原子）。"""
    con.execute("DELETE FROM watchlist")
    con.executemany(
        "INSERT INTO watchlist(code,name,market,sort_order) VALUES(?,?,?,?)",
        [(w["code"], w.get("name", w["code"].upper()), w.get("market", "?"), i)
         for i, w in enumerate(items)],
    )


def read_watchlist(con):
    return [dict(code=r[0], name=r[1], market=r[2]) for r in con.execute(
        "SELECT code,name,market FROM watchlist ORDER BY sort_order")]


def write_klines(con, klines, updated_at=""):
    """upsert K线；每条按 code 存 JSON，Swift 端按 code 查询只 decode 单个标的。

    v3.18「单调不缩短」最后防线：短数组不覆盖已有长历史，按日期合并（新值覆盖同日）。
    这样即使某个调用方漏了上层合并，存储层也不会把 2000 根截成 12 根。
    """
    rows = []
    for c, bars in klines.items():
        bars = bars or []
        row = con.execute("SELECT bars FROM klines WHERE code=?", (c,)).fetchone()
        if row:
            try:
                old = json.loads(row[0]) or []
            except Exception:
                old = []
            if old and len(bars) < len(old):
                by_date = {b.get("date"): b for b in old if b.get("date")}
                for b in bars:
                    if b.get("date"):
                        by_date[b["date"]] = b
                bars = [by_date[d] for d in sorted(by_date)]
        rows.append((c, json.dumps(bars, ensure_ascii=False, separators=(",", ":")),
                     len(bars), updated_at))
    con.executemany(
        "INSERT INTO klines(code,bars,bar_count,updated_at) VALUES(?,?,?,?) "
        "ON CONFLICT(code) DO UPDATE SET bars=excluded.bars,"
        "bar_count=excluded.bar_count,updated_at=excluded.updated_at", rows,
    )


def read_kline(con, code):
    row = con.execute("SELECT bars FROM klines WHERE code=?", (code,)).fetchone()
    return json.loads(row[0]) if row else None


def write_quotes(con, quotes, updated_at=""):
    con.executemany(
        "INSERT INTO quotes(code,payload,updated_at) VALUES(?,?,?) "
        "ON CONFLICT(code) DO UPDATE SET payload=excluded.payload,updated_at=excluded.updated_at",
        [(c, json.dumps(q, ensure_ascii=False, separators=(",", ":")), updated_at)
         for c, q in quotes.items()],
    )


def write_map(con, table, column, mapping, updated_at=""):
    """通用 map→表 upsert（minutes/news/holdings）。"""
    con.executemany(
        f"INSERT INTO {table}(code,{column},updated_at) VALUES(?,?,?) "
        f"ON CONFLICT(code) DO UPDATE SET {column}=excluded.{column},updated_at=excluded.updated_at",
        [(c, json.dumps(v, ensure_ascii=False, separators=(",", ":")), updated_at)
         for c, v in mapping.items()],
    )


def write_bridge(con, bridge):
    """把一次 full bridge 全量落库（清单+K线+快照+分时+新闻+持仓+meta）。"""
    now = bridge.get("captured_at", "")
    with con:
        write_watchlist(con, bridge.get("watchlist", []))
        write_klines(con, bridge.get("klines", {}), now)
        write_quotes(con, bridge.get("quotes", {}), now)
        write_map(con, "minutes", "points", bridge.get("minutes", {}), now)
        write_map(con, "news", "items", bridge.get("news", {}), now)
        write_map(con, "holdings", "points", bridge.get("holdings", {}), now)
        _set_meta(con, "schema_version", SCHEMA_VERSION)
        _set_meta(con, "captured_at", now)
        _set_meta(con, "source", bridge.get("source", ""))
        _set_meta(con, "market_status", bridge.get("market_status", ""))


def write_live(con, patch):
    """高频轻量补丁只更新 quotes/minutes/news + meta，不碰 K线/清单。"""
    now = patch.get("captured_at", "")
    with con:
        write_quotes(con, patch.get("quotes", {}), now)
        write_map(con, "minutes", "points", patch.get("minutes", {}), now)
        write_map(con, "news", "items", patch.get("news", {}), now)
        _set_meta(con, "captured_at", now)
        _set_meta(con, "market_status", patch.get("market_status", ""))


def migrate(bridge_path=None, db_path=None):
    """从现有 bridge.json 一次性导入；清单用 bridge+plist 的 effective 集合。"""
    bridge_path = Path(bridge_path) if bridge_path else (HERE / "bridge.json")
    db_path = Path(db_path) if db_path else DB_PATH
    bridge = json.loads(bridge_path.read_text(encoding="utf-8"))
    wl = effective_watchlist(bridge)
    bridge = dict(bridge)
    bridge["watchlist"] = wl
    con = connect(db_path)
    try:
        write_bridge(con, bridge)
        counts = {t: con.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0]
                  for t in ("watchlist", "klines", "quotes", "minutes", "news", "holdings")}
        return counts
    finally:
        con.close()


def stats(db_path=None):
    db_path = Path(db_path) if db_path else DB_PATH
    if not db_path.exists():
        return {"error": "db not found", "path": str(db_path)}
    con = sqlite3.connect(str(db_path))
    out = {"path": str(db_path), "size_mb": round(db_path.stat().st_size / 1024 / 1024, 2)}
    for t in ("meta", "watchlist", "klines", "quotes", "minutes", "news", "holdings"):
        out[t] = con.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0]
    out["schema_version"] = con.execute(
        "SELECT value FROM meta WHERE key='schema_version'").fetchone()
    con.close()
    return out


def selftest():
    con = connect(":memory:")
    sample = {
        "schema": 1, "captured_at": "2026-11-22T08:00:00+08:00",
        "source": "test", "market_status": "open",
        "watchlist": [{"code": "hk00700", "name": "腾讯控股", "market": "HK"},
                      {"code": "cmoil", "name": "布伦特原油", "market": "BULK"}],
        "klines": {"hk00700": [{"date": "2026-01-01", "open": 1, "close": 2,
                                "high": 3, "low": 0.5, "volume": 100}]},
        "quotes": {"hk00700": {"name": "腾讯控股", "price": 344.0}},
        "minutes": {}, "news": {}, "holdings": {},
    }
    write_bridge(con, sample)
    assert schema_ok(con)
    assert read_watchlist(con) == sample["watchlist"]
    assert read_kline(con, "hk00700")[0]["close"] == 2.0
    assert read_kline(con, "nope") is None
    assert con.execute("SELECT payload FROM quotes WHERE code='hk00700'").fetchone()[0].find("344") > 0
    write_live(con, {"captured_at": "2026-11-22T08:01:00+08:00", "market_status": "closed",
                     "quotes": {"hk00700": {"name": "腾讯控股", "price": 345.0}},
                     "minutes": {}, "news": {}})
    assert con.execute("SELECT payload FROM quotes WHERE code='hk00700'").fetchone()[0].find("345") > 0
    assert read_kline(con, "hk00700") is not None  # live 不碰 K线
    # 清单全量替换
    write_watchlist(con, [{"code": "cmgold", "name": "伦敦金", "market": "BULK"}])
    assert [w["code"] for w in read_watchlist(con)] == ["cmgold"]
    con.close()
    print("[PASS] sqlite_store selftest")


def main():
    args = sys.argv[1:]
    if "--selftest" in args:
        selftest()
    elif "--migrate" in args:
        print(json.dumps(migrate(), ensure_ascii=False, indent=2))
    elif "--stats" in args:
        print(json.dumps(stats(), ensure_ascii=False, indent=2))
    else:
        print(__doc__)


if __name__ == "__main__":
    main()
