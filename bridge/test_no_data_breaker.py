#!/usr/bin/env python3
"""标的级无数据退避边界单测（v2.64）。纯逻辑 + monkeypatch，不依赖网络。"""
import sys, time
from datetime import datetime, timedelta, timezone
from pathlib import Path

BRIDGE = str(Path(__file__).resolve().parent)
sys.path.insert(0, BRIDGE)
import fetch_live as F

# 用运行时交易日，避免测试跨日后固定 TODAY 与生产跨日重置逻辑冲突。
_NOW_HKT = datetime.now(timezone(timedelta(hours=8)))

P = FA = 0
def check(name, cond, extra=""):
    global P, FA
    if cond:
        P += 1; print(f"[PASS] {name} {extra}")
    else:
        FA += 1; print(f"[FAIL] {name} {extra}")

TODAY = _NOW_HKT.strftime("%Y%m%d")
YESTERDAY = (_NOW_HKT - timedelta(days=1)).strftime("%Y%m%d")
NOW = 1_000_000.0
REAL_NOW = time.time()

print("--- 退避判定 ---")
check("无标记允许", F._no_data_backoff_ok("cmautd", {}, NOW, TODAY))
for f in (1, 2):
    m = {"cmautd": {"day": TODAY, "fails": f, "at": NOW}}
    check(f"fails={f} 不设防(容忍抖动)", F._no_data_backoff_ok("cmautd", m, NOW, TODAY))

for fails, delay in [(3, 300), (4, 900), (5, 3600), (6, 21600), (10, 21600)]:
    m = {"cmautd": {"day": TODAY, "fails": fails, "at": NOW}}
    inside = F._no_data_backoff_ok("cmautd", m, NOW + delay - 1, TODAY)
    outside = F._no_data_backoff_ok("cmautd", m, NOW + delay, TODAY)
    check(f"fails={fails} 退避{delay}s后放行", (not inside) and outside)

m = {"cmautd": {"day": YESTERDAY, "fails": 10, "at": NOW}}
check("跨日重置给一次机会", F._no_data_backoff_ok("cmautd", m, NOW, TODAY))

print("--- 标记更新 ---")
m = {"cmautd": {"day": TODAY, "fails": 5, "at": NOW}}
m2, ch = F._update_no_data_mark("cmautd", m, True, NOW, TODAY)
check("成功即清零", "cmautd" not in m2 and ch)

m = {"cmautd": {"day": TODAY, "fails": 2, "at": NOW}}
m2, ch = F._update_no_data_mark("cmautd", m, False, NOW + 5, TODAY)
check("失败fails+1并刷新at", m2["cmautd"]["fails"] == 3 and m2["cmautd"]["at"] == NOW + 5 and ch)

m = {"cmautd": {"day": YESTERDAY, "fails": 10, "at": NOW}}
m2, ch = F._update_no_data_mark("cmautd", m, False, NOW, TODAY)
check("跨日失败重置到临界点(给一次机会)",
      m2["cmautd"]["fails"] == F.NO_DATA_FAIL_LIMIT - 1 and m2["cmautd"]["day"] == TODAY)

print("--- fetch_kline 闸门（monkeypatch，零网络）---")
orig_impl, orig_load, orig_write = F._fetch_kline_impl, F._load_no_data_marks, F.atomic_write_json
calls = []
def fake_impl(c, l):
    calls.append(c)
    return []
F._fetch_kline_impl = fake_impl
F.atomic_write_json = lambda p, o, **kw: None
try:
    F._load_no_data_marks = lambda p: {"cmautd": {"day": TODAY, "fails": 6, "at": REAL_NOW}}
    r = F.fetch_kline("cmautd")
    check("退避窗口内零请求直接跳过", r == [] and not calls, f"calls={calls}")

    calls.clear()
    F._fetch_kline_impl = lambda c, l: calls.append(c) or [
        {"date": "x", "open": 1.0, "last": 1.0, "high": 1.0, "low": 1.0, "volume": 1.0}]
    r = F.fetch_kline("cmautd", force=True)
    check("force=True 绕过退避强制试一次", len(calls) == 1 and len(r) == 1, f"calls={calls}")

    calls.clear()
    F._fetch_kline_impl = fake_impl
    F._load_no_data_marks = lambda p: {}
    F.fetch_kline("cmautd")
    check("无标记正常请求且失败记账", len(calls) == 1, f"calls={calls}")
finally:
    F._fetch_kline_impl, F._load_no_data_marks, F.atomic_write_json = orig_impl, orig_load, orig_write

print("--- v3.15 非 ASCII 假代码防线（行情停更事故）---")
for bad in ("小鹏", "赛力斯", "新秀丽", "腾讯控股 A", "hk00700 ", ""):
    check(f"拒绝非法代码 {bad!r}", not F.valid_code(bad))
for good in ("hk00700", "usant", "cmau9999", "sh600519", "cmbtc"):
    check(f"接受合法代码 {good!r}", F.valid_code(good))
import sync_watchlist as SW
bad_watchlist = [
    {"code": "hk00700", "name": "腾讯控股", "market": "HK"},
    {"code": "小鹏", "name": "小鹏", "market": "?"},
    {"code": "赛力斯", "name": "赛力斯", "market": "?"},
]
filtered = SW.effective_watchlist({"watchlist": bad_watchlist})
filtered_codes = [w["code"] for w in filtered]
check("effective_watchlist 过滤中文假代码",
      "hk00700" in filtered_codes
      and not any(c in filtered_codes for c in ("小鹏", "赛力斯", "新秀丽")),
      f"含{len(filtered_codes)}只(基线+UserDefaults)，无中文码={all(str(c).isascii() for c in filtered_codes)}")

print("--- v3.16 日K日期缺口检测（整周跳空事故）---")
check("市场分组 hk/us/cm/cn",
      F._market_group("hk00700") == "hk" and F._market_group("usaapl") == "us"
      and F._market_group("cmbtc") == "cm" and F._market_group("sh600519") == "cn")

# 构造最近 10 个工作日：一只标的缺中间 5 天，其余三只完整。
_d = F.datetime.now(F.timezone(F.timedelta(hours=8))).date()
_days = []
while len(_days) < 10:
    _d -= F.timedelta(days=1)
    if _d.weekday() < 5:
        _days.append(_d.isoformat())
_days.reverse()
_gapped = _days[:4] + _days[-1:]
_kline_data = {"hk00700": _gapped, "hk01810": _days, "hk03690": _days, "hk09988": _days}


class _FakeCon:
    def close(self):
        pass


class _FakeSQLite:
    def connect(self):
        return _FakeCon()

    def read_kline(self, con, code):
        return [{"date": d} for d in _kline_data.get(code, [])]


_orig_sqlite = F._sqlite
try:
    F._sqlite = _FakeSQLite()
    hit = F._gap_stale_codes(list(_kline_data), {}, force=True)
    check("识别整周跳空标的", "hk00700" in hit and "hk01810" not in hit, str(hit))
    check("24h 退避避免重复重拉",
          "hk00700" not in F._gap_stale_codes(list(_kline_data),
                                              {"hk00700": {"gap_at": F.time.time()}}, force=False))
finally:
    F._sqlite = _orig_sqlite

print("--- v3.16 备源短历史合并保护 ---")
_long_bars = [{"date": f"2026-11-{d:02d}", "open": 1.0, "close": 2.0,
               "high": 3.0, "low": 0.5, "volume": 100} for d in range(1, 21)]
_short_nodes = [{"date": "2026-11-18", "open": 9.0, "last": 9.5,
                 "high": 9.8, "low": 9.0, "volume": 7}]


class _MergeSQLite:
    def connect(self):
        return _FakeCon()

    def read_kline(self, con, code):
        return _long_bars


_orig_sqlite = F._sqlite
try:
    F._sqlite = _MergeSQLite()
    merged = F._merge_with_existing_kline("cmgold", _short_nodes)
    check("短历史合并保留原有根数", len(merged) == 20, str(len(merged)))
    check("同日期以新数据为准",
          next(b for b in merged if b["date"] == "2026-11-18")["last"] == 9.5)
    check("完整历史直接返回不合并",
          F._merge_with_existing_kline("cmgold", [dict(x) for x in _long_bars]) is not None)
finally:
    F._sqlite = _orig_sqlite

print(f"\n结果: {P} PASS / {FA} FAIL")
sys.exit(0 if FA == 0 else 1)
