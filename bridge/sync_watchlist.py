#!/usr/bin/env python3
"""自选股全量同步的核心：计算「App 实际自选清单」与「bridge 数据」的差集。

用户方案：每次增减自选股 → 全部刷新所有自选行情 + 获取新股 K 线。
本脚本负责「算出该拉哪些」，输出结构化待补清单，供 Agent 用 MCP 精确拉取。

数据源（与 App BridgeStore 完全一致的合并规则）：
  - bridge.watchlist（基线）
  - UserDefaults addedWatchlist（用户新增）
  - UserDefaults removedCodes（用户删除）
  最终 = 基线 - 删除 + 新增（去重保序）

用法：
  python3 bridge/sync_watchlist.py            # 人类可读报告
  python3 bridge/sync_watchlist.py --json     # 给脚本消费
"""
import json
import os
import plistlib
import sys
import glob
from pathlib import Path

HERE = Path(__file__).resolve().parent
BRIDGE = HERE / "bridge.json"
PLIST_CANDIDATES = [Path(os.path.expanduser("~/Library/Preferences/com.frank.quoteterminal.plist"))]
PLIST_CANDIDATES += [Path(p) for p in glob.glob(
    os.path.expanduser("~/Library/Containers/*/Data/Library/Preferences/com.frank.quoteterminal.plist"))]
ADDED_KEY = "QuoteTerminal.addedWatchlist"
REMOVED_KEY = "QuoteTerminal.removedCodes"


def valid_code(code):
    """仅接受 ASCII 小写字母/数字的内部代码（hk00700 / usant / cmau9999）。

    中文名等非 ASCII 串若混入代码清单，构造行情 URL 时 urllib 会以 ascii 编码
    失败并中断整轮刷新（2026-11-27 行情停更事故根因）。此处作为最后一道防线。
    """
    if not isinstance(code, str) or not code:
        return False
    return all(("a" <= ch <= "z") or ("0" <= ch <= "9") for ch in code.lower())


def load_defaults():
    added, removed = [], []
    for p in PLIST_CANDIDATES:
        if not p.exists():
            continue
        try:
            d = plistlib.loads(p.read_bytes())
        except Exception:
            continue
        a = d.get(ADDED_KEY)
        if isinstance(a, bytes):
            try:
                added += json.loads(a)
            except Exception:
                pass
        r = d.get(REMOVED_KEY) or []
        removed += list(r)
    return added, removed


def effective_watchlist(bridge):
    base = bridge.get("watchlist", [])
    added, removed = load_defaults()
    rm = set(removed)
    result = [w for w in base if w.get("code") not in rm and valid_code(w.get("code"))]
    have = {w.get("code") for w in result}
    for w in added:
        c = w.get("code")
        if valid_code(c) and c not in have and c not in rm:
            result.append({"code": c, "name": w.get("name", c.upper()),
                           "market": w.get("market", "?")})
            have.add(c)
    return result


def main():
    bridge = json.loads(BRIDGE.read_text(encoding="utf-8"))
    wl = effective_watchlist(bridge)
    quotes = bridge.get("quotes", {})
    klines = bridge.get("klines", {})
    minutes = bridge.get("minutes", {})

    codes = [w["code"] for w in wl]
    need_quote = [c for c in codes if c not in quotes]
    need_kline = [c for c in codes if not klines.get(c)]
    need_minute = [c for c in codes if not minutes.get(c)]

    # 哪些 code 的 raw 文件已存在（Agent 不必重复拉）
    raw_codes = set()
    for f in (HERE / "mcp_raw").glob("*.json"):
        try:
            rec = json.loads(f.read_text(encoding="utf-8"))
            if rec.get("code"):
                raw_codes.add(rec["code"].lower())
            q = rec.get("quote") or {}
            if isinstance(q, dict):
                raw_codes.update(k.lower() for k in q.keys())
        except Exception:
            pass

    report = {
        "captured_at": bridge.get("captured_at"),
        "watchlist_codes": codes,
        "counts": {
            "total": len(codes),
            "quote_ok": len(codes) - len(need_quote),
            "kline_ok": len(codes) - len(need_kline),
            "minute_ok": len(codes) - len(need_minute),
        },
        "need_quote": need_quote,
        "need_kline": need_kline,
        "need_minute": need_minute,
        "raw_already_has": {c: (c in raw_codes) for c in
                            sorted(set(need_quote + need_kline + need_minute))},
    }

    if "--json" in sys.argv:
        print(json.dumps(report, ensure_ascii=False, indent=2))
        return

    print(f"自选清单 {len(codes)} 只 @ {report['captured_at']}")
    print(f"  行情快照 {report['counts']['quote_ok']}/{len(codes)} | "
          f"K线 {report['counts']['kline_ok']}/{len(codes)} | "
          f"分时 {report['counts']['minute_ok']}/{len(codes)}")
    for label, key, tool in [("缺行情", "need_quote", "data_quote(codes=...)"),
                             ("缺K线", "need_kline", "data_kline(code=...,period=day,fq=qfq,limit=60)"),
                             ("缺分时", "need_minute", "data_minute(code=...,days=1)")]:
        miss = report[key]
        if miss:
            print(f"\n{label} ({len(miss)}): {', '.join(miss)}")
            print(f"  拉取: {tool}")
        else:
            print(f"\n{label}: 无")
    if not (report["need_quote"] or report["need_kline"] or report["need_minute"]):
        print("\n✓ 所有自选股行情/K线/分时齐全，无需补数")


if __name__ == "__main__":
    main()
