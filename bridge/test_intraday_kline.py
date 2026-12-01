#!/usr/bin/env python3
"""盘中 K线尾根合成单测（v2.65）。纯函数，不发网络、不写磁盘。"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fetch_live as F

P = FA = 0


def check(name, cond, extra=""):
    global P, FA
    if cond:
        P += 1
        print(f"[PASS] {name} {extra}")
    else:
        FA += 1
        print(f"[FAIL] {name} {extra}")


Q = {
    "time": "2026/11/23 10:43:37", "open": 335.0, "price": 333.2,
    "high": 341.4, "low": 333.0, "volume": 13528946,
}

print("--- 报价 → 当日 bar ---")
check("时间戳解析", F.quote_bar_date(Q) == "2026-11-23", F.quote_bar_date(Q))
check("美股旧日期保留原交易日", F.quote_bar_date({"time": "2026/11/20 16:00:00"}) == "2026-11-20")
check("A股横杠日期", F.quote_bar_date({"time": "2026-11-23 11:12:20"}) == "2026-11-23")
check("无时间不合成", F.quote_bar_date({}) == "")
bar = F.quote_to_bar(Q, "2026-11-23")
check("字段口径与日K一致", bar == {
    "date": "2026-11-23", "open": 335.0, "close": 333.2,
    "high": 341.4, "low": 333.0, "volume": 13528946,
}, str(bar))
check("成交量小数取整", F.quote_to_bar(dict(Q, volume=15057204.6), "2026-11-23")["volume"] == 15057205)

print("--- 尾根合并 ---")
old = [{"date": "2026-11-20", "open": 344.0, "close": 344.0,
        "high": 350.0, "low": 340.0, "volume": 100}]
check("历史为空不动", F.merge_intraday_bar([], bar) is None)
appended = F.merge_intraday_bar(old, bar)
check("新交易日追加", appended is not None and len(appended) == 2 and appended[-1]["close"] == 333.2)
check("重复同值不写盘", F.merge_intraday_bar(old + [bar], bar) is None)
changed = F.merge_intraday_bar(old + [dict(bar, close=334.8)], bar)
check("同日价格变化替换尾根", changed is not None and len(changed) == 2 and changed[-1]["close"] == 333.2)
check("旧日期回放忽略", F.merge_intraday_bar(old + [bar], dict(bar, date="2026-11-22")) is None)

print("--- 大宗/FX 源兜底选择 ---")
targets = F.commodity_sync_targets(
    ["cmgold", "cmgold2", "cmoil", "hk00700", "usaapl"],
    {"cmgold": {"price": 3605.0, "time": "11:14:00"},
     "cmgold2": {"price": None, "time": "11:14:00"},
     "cmoil": {"price": 92.3, "time": "2026-11-23 11:14:00"},
     "hk00700": {"price": 334.0, "time": "2026/11/23 10:57:23"},
     "usaapl": {"price": 342.0, "time": "2026-11-20 16:00:04"}})
check("仅选有时分无日期且有价的大宗", targets == ["cmgold"], str(targets))

print(f"--- {P} PASS / {FA} FAIL ---")
sys.exit(1 if FA else 0)
