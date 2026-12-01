"""v3.18 数据稳定性回归测试：针对 2026-11-27 三起数据事故的审查结论。

覆盖：非法代码入口、全体同时陈旧缺口、失败退避、raw/DB 双源合并、
短历史不缩短、备源缓存 key 隔离、网络重试。
"""
import json
import sqlite3
import sys
import tempfile
import time
import types
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fetch_live as F  # noqa: E402
import sqlite_store as S  # noqa: E402

P = FA = 0


def check(name, cond, detail=""):
    global P, FA
    if cond:
        P += 1
        print(f"[PASS] {name}")
    else:
        FA += 1
        print(f"[FAIL] {name} {detail}")


print("=== 1. 非法代码入口防线 ===")
if hasattr(F, "sanitize_codes"):
    ok, bad = F.sanitize_codes(["hk00700", "小鹏", "赛力斯", "", "HK00700 "])
    check("sanitize_codes 过滤中文/空串", ok == ["hk00700"] and len(bad) == 3, str((ok, bad)))
else:
    check("sanitize_codes 存在", False, "未实现")

check("canonical_code 不把中文当美股 ticker",
      not str(F.canonical_code("小鹏")).startswith("us小"),
      F.canonical_code("小鹏"))

# fetch_quotes 入口防线：mock http_get 与 fetch_bulk_quotes，断言 URL 无中文
_orig_http, _orig_bulk = F.http_get, F.fetch_bulk_quotes
_urls = []
try:
    F.http_get = lambda url, **kw: (_urls.append(url), "")[1]
    F.fetch_bulk_quotes = lambda codes: {}
    F.fetch_quotes(["hk00700", "小鹏"])
    check("fetch_quotes 拦截非法代码", _urls and all(u.isascii() for u in _urls), str(_urls))
except Exception as e:
    check("fetch_quotes 拦截非法代码", False, f"抛异常 {e}")
finally:
    F.http_get, F.fetch_bulk_quotes = _orig_http, _orig_bulk


print("=== 2. 全体同时陈旧的缺口检测（事故真实形态）===")
_d = F.datetime.now(F.timezone(F.timedelta(hours=8))).date()
_all_stale = []
for i in range(10):
    _d2 = _d - F.timedelta(days=i + 6)
    if _d2.weekday() < 5:
        _all_stale.append(_d2.isoformat())
_all_stale.reverse()
_stale_data = {c: _all_stale for c in ("hk00700", "hk01810", "hk03690")}


class _C:
    def close(self):
        pass


class _StaleDB:
    def connect(self):
        return _C()

    def read_kline(self, con, code):
        return [{"date": x} for x in _stale_data.get(code, [])]


_orig_sqlite = F._sqlite
try:
    F._sqlite = _StaleDB()
    hit = F._gap_stale_codes(list(_stale_data), {}, force=True)
    check("全体同时跳空时仍能识别缺口", len(hit) >= 1, str(hit))
finally:
    F._sqlite = _orig_sqlite


print("=== 3. 失败不应写入 24h 退避 ===")
# 用最小 mock 跑一遍 fill_missing：gap 标的抓取抛异常，检查 marks 未写 gap_at
_orig = {k: getattr(F, k) for k in
         ("_bridge_meta", "_load_upgrade_marks", "_gap_stale_codes", "_market_open",
          "_minute_freshness", "fetch_kline", "write_raw", "atomic_write_json")}
_written = {}
try:
    F._bridge_meta = lambda: ({}, {})
    F._load_upgrade_marks = lambda: {}
    F._gap_stale_codes = lambda codes, marks, force=False: {"hk00700"}
    F._market_open = lambda: False
    F._minute_freshness = lambda *a, **k: (False, "")
    F.fetch_kline = lambda c, **k: (_ for _ in ()).throw(RuntimeError("net down"))
    F.write_raw = lambda c, f: None
    F.atomic_write_json = lambda p, obj, **k: _written.update(obj)
    F.fill_missing(["hk00700"])
    mark = _written.get("hk00700", {})
    check("抓取失败不写 24h 退避标记", "gap_at" not in mark, str(mark))
finally:
    for k, v in _orig.items():
        setattr(F, k, v)


print("=== 4. SQLite 不可用时从 raw 恢复长历史 ===")
_tmp = Path(tempfile.mkdtemp())
_raw_dir = F.RAW_DIR
_raw_file = _tmp / "cmgold.json"
_raw_file.write_text(json.dumps({"kline": {"nodes": [
    {"date": f"2026-11-{d:02d}", "open": 1, "last": 2, "high": 3, "low": 0.5, "volume": 1}
    for d in range(1, 21)]}}), encoding="utf-8")
try:
    F.RAW_DIR = _tmp
    F._sqlite = None
    short = [{"date": "2026-11-20", "open": 9, "last": 9, "high": 9, "low": 9, "volume": 9}]
    merged = F._merge_with_existing_kline("cmgold", short)
    check("SQLite 不可用时从 mcp_raw 恢复历史", len(merged) >= 20, str(len(merged)))
finally:
    F.RAW_DIR = _raw_dir
    F._sqlite = _orig_sqlite


print("=== 5. SQLite 存储层永不缩短 ===")
con = S.connect(":memory:")
_long = [{"date": f"2026-11-{d:02d}", "open": 1, "close": 2, "high": 3, "low": .5, "volume": 1}
         for d in range(1, 21)]
S.write_klines(con, {"hk00700": _long}, "t0")
S.write_klines(con, {"hk00700": _long[-2:]}, "t1")
after = S.read_kline(con, "hk00700")
check("write_klines 短数据不覆盖长历史", len(after) >= 20, str(len(after)))
con.close()


print("=== 6. 备源缓存按 limit 隔离 ===")
import backup_kline as B  # noqa: E402
_orig_cache_path, _orig_fetch = B.CACHE_PATH, B._fetch_provider
B.CACHE_PATH = _tmp / "backup_cache.json"
B._fetch_provider = lambda p, c, limit: [
    {"date": f"2026-11-{d:02d}", "open": 1, "last": 2, "high": 3, "low": .5, "volume": 1}
    for d in range(1, min(limit, 20) + 1)]
try:
    b12, _ = B.fetch_daily("cmgold", limit=12, force=True)
    b2000, _ = B.fetch_daily("cmgold", limit=2000)
    check("短缓存不污染完整拉取", len(b2000) > len(b12), f"12={len(b12)} 2000={len(b2000)}")
finally:
    B.CACHE_PATH, B._fetch_provider = _orig_cache_path, _orig_fetch


print("=== 7. 网络请求重试 ===")
_orig_urlopen = F.urllib.request.urlopen
_calls = []


class _Resp:
    def read(self):
        return b"ok"


def _flaky(req, timeout=None):
    _calls.append(1)
    if len(_calls) == 1:
        raise OSError("temporary EOF")
    return _Resp()


try:
    F.urllib.request.urlopen = _flaky
    result = F.http_get("https://example.com", decode="utf-8")
    check("http_get 临时失败后重试成功", result == "ok" and len(_calls) >= 2, str(len(_calls)))
finally:
    F.urllib.request.urlopen = _orig_urlopen


print("=== 8. 观测告警：全部轮次失败时仍可见 ===")
import alert  # noqa: E402
_now = F.datetime.now(F.timezone.utc)
_err_events = [{"ts": (_now - F.timedelta(minutes=i)).isoformat(),
                "event": "snapshot.error", "level": "error", "consecutive": i + 1}
               for i in range(5, 0, -1)]
_fired = alert.evaluate(_err_events, _now)
check("无 snapshot.round 时连续失败仍告警",
      any(x["rule"] == "round_failures" for x in _fired), str([x["rule"] for x in _fired]))


print("=== 9. effective_codes 缓存（避免每 15s 解码 11MB bridge）===")
_orig_bp_stat = F.HERE / "bridge.json"
# 用真实函数连调两次，第二次应命中缓存（通过替换 json.loads 计数验证）
_calls = []
_orig_jsonloads = F.json.loads


def _counting_loads(s, *a, **k):
    _calls.append(len(s))
    return _orig_jsonloads(s, *a, **k)


try:
    F.json.loads = _counting_loads
    c1 = F.effective_codes()
    n1 = len(_calls)
    c2 = F.effective_codes()
    check("effective_codes 二次调用命中缓存",
          c1 == c2 and len(_calls) == n1, f"loads={len(_calls)} first={n1}")
finally:
    F.json.loads = _orig_jsonloads


print("=== 10. 缺口失败后不永久卡死（退避只记成功）===")
check("缺口退避仅在成功时写入",
      "gap_at" in F.fill_missing.__code__.co_names
      and "gap_at" in F.fill_missing.__code__.co_consts.__str__()) if False else None
# 用源码级断言防止未来回归：gap_at 赋值必须位于 if nodes: 分支内
_src = Path(F.__file__).read_text(encoding="utf-8")
_seg = _src.split("def fill_missing(")[1].split("def ", 1)[0]
check("gap_at 写入被成功分支保护",
      _seg.index("if nodes:") < _seg.index('mark["gap_at"]')
      and 'mark["gap_at"]' in _seg)


print(f"\n结果: {P} PASS / {FA} FAIL")
sys.exit(0 if FA == 0 else 1)
