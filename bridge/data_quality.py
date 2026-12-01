#!/usr/bin/env python3
"""data_quality.py — K线数据质量闸门 + 源站字段契约检测（v2.52，零依赖/Py3.9）。

为什么需要
----------
v2.51 之前，源站字段序一旦变化（例如新浪外汇从 开/低/高/收 改成 开/高/低/收），
解析出的 high/low 对调会**静默写进 SQLite**，K线图形状看起来还"像那么回事"，
只有拿收盘价和快照交叉验证才能发现。本模块把这类错误变成显式事件：

  1. 单根校验：日期格式 / 数值有限 / 价格为正 / high>=low / OHLC 几何自洽；
  2. 整批校验：坏根比例超阈值 → 判定字段契约破坏 → 整批拒收（由调用方降级到下一源）；
  3. 自愈尝试：按数值大小重排为 high=max、low=min，若修复后合法率达标则采用 + 告警；
  4. 异常波动：相邻交易日涨跌幅超阈值仅告警不拒收（期货换月/除权是正常现象）。

纯函数，可离线 `--selftest`。校验结果 report 供 obs.log 事件化。
"""
import json
import math
import re
import sys
from collections import Counter

REQUIRED = ("date", "open", "high", "low", "last")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")

# 默认阈值：坏根 > 20% 判定整批契约破坏；相邻涨跌 > 60% 标记异常（不拒收）。
DEFAULT_MAX_DROP_RATIO = 0.20
DEFAULT_MAX_MOVE = 0.60
REPAIR_MIN_RATIO = 0.90     # 自愈后合法率需 >= 90% 才采用
GEOM_EPS = 1e-9


def _num(v):
    try:
        f = float(v)
        return f if math.isfinite(f) else None
    except (TypeError, ValueError):
        return None


def check_bar(bar):
    """单根 K线校验 → (ok, reason)。reason 为稳定枚举，便于聚合。"""
    if not isinstance(bar, dict):
        return False, "not_object"
    for k in REQUIRED:
        if k not in bar:
            return False, "missing_" + k
    if not DATE_RE.match(str(bar["date"]).strip()):
        return False, "bad_date"
    o, h, l, c = (_num(bar[k]) for k in ("open", "high", "low", "last"))
    if None in (o, h, l, c):
        return False, "nonfinite"
    if min(o, h, l, c) <= 0:
        return False, "nonpositive"
    if h < l - GEOM_EPS:
        return False, "high_lt_low"
    # OHLC 几何：high 必须是四价最大值，low 必须是最小值（允许浮点误差）。
    if h < max(o, c) - GEOM_EPS or l > min(o, c) + GEOM_EPS:
        return False, "ohlc_geometry"
    vol = _num(bar.get("volume") or 0)
    if vol is not None and vol < 0:
        return False, "negative_volume"
    return True, ""


def _dedup_sort(bars):
    by_date = {}
    for b in bars:
        d = str(b.get("date", ""))[:10]
        if d:
            by_date[d] = b
    return [by_date[k] for k in sorted(by_date)]


def validate_bars(bars, code="", source="", max_drop_ratio=DEFAULT_MAX_DROP_RATIO,
                  max_move=DEFAULT_MAX_MOVE):
    """整批校验 → (clean_bars, report)。

    clean_bars 为空表示整批拒收（契约破坏），调用方应跳到下一数据源；
    个别坏根被过滤但合法率达标时返回过滤后的 clean_bars。
    report 字段：total/dropped/ratio/contract_ok/reasons/price_jumps/dates。
    """
    total = len(bars or [])
    report = {"code": code, "source": source, "total": total, "dropped": 0,
              "ratio": 0.0, "contract_ok": True, "reasons": {}, "price_jumps": []}
    if total == 0:
        return [], report

    good, reasons = [], Counter()
    for b in bars:
        ok, why = check_bar(b)
        if ok:
            good.append(b)
        else:
            reasons[why] += 1
    dropped = total - len(good)
    ratio = dropped / float(total)
    report.update(dropped=dropped, ratio=round(ratio, 4), reasons=dict(reasons),
                  contract_ok=ratio <= max_drop_ratio)

    clean = _dedup_sort(good)
    # 相邻涨跌幅异常：只告警不拒收。换月/除权会造成真实跳空，硬拒收会误伤。
    if clean:
        prev = None
        for b in clean:
            cur = _num(b.get("last"))
            if prev and cur is not None and prev > 0:
                move = abs(cur / prev - 1.0)
                if move > max_move:
                    report["price_jumps"].append({"date": b["date"], "move": round(move, 4)})
            prev = cur
    report["dates"] = (clean[0]["date"], clean[-1]["date"]) if clean else ()
    # 契约破坏时返回空，强制调用方降级；否则返回过滤+去重+排序后的干净数据。
    return (clean if report["contract_ok"] else []), report


def repair_field_order(bars):
    """字段序自愈：按数值大小重排为 high=max、low=min，中间两价尽量保持 open/last 原语义。

    仅用于整批契约破坏时的一次尝试；是否采用由 validate_bars 的合法率决定。
    """
    out = []
    for b in bars:
        if not isinstance(b, dict):
            continue
        vals = [_num(b.get(k)) for k in ("open", "high", "low", "last")]
        if None in vals:
            continue
        order = sorted(range(4), key=lambda i: vals[i])
        lo_i, _, _, hi_i = order
        mids = [i for i in (0, 1, 2, 3) if i not in (lo_i, hi_i)]
        # 原语义 open=索引0、last=索引3；若其中之一恰是极值，则退而取中间值。
        oi = 0 if 0 in mids else mids[0]
        ci = 3 if 3 in mids else mids[-1]
        rec = dict(b)
        rec.update(open=vals[oi], high=vals[hi_i], low=vals[lo_i], last=vals[ci])
        out.append(rec)
    return out


def guard_bars(bars, code="", source=""):
    """一站式闸门：校验 → 必要时自愈 → 返回 (clean, report, action)。

    action: "ok" | "filtered" | "repaired" | "rejected"。
    """
    clean, rep = validate_bars(bars, code=code, source=source)
    if clean:
        return clean, rep, ("filtered" if rep["dropped"] else "ok")
    if rep["total"] < 2:
        return [], rep, "rejected"
    fixed = repair_field_order(bars)
    clean2, rep2 = validate_bars(fixed, code=code, source=source)
    # 双重门槛：修复后合法率 >= 90%，且至少救回原始根数的 80%。
    # 否则字段序"修复"只是碰巧让一两根看起来合理，应整批拒收。
    keep_min = max(2, int(rep["total"] * 0.8))
    if len(clean2) >= keep_min and rep2["ratio"] <= (1 - REPAIR_MIN_RATIO):
        rep2["repaired_from"] = rep["reasons"]
        rep2["action"] = "repaired"
        return clean2, rep2, "repaired"
    rep["repaired_ratio"] = rep2["ratio"]
    rep["repaired_kept"] = len(clean2)
    return [], rep, "rejected"


def selftest():
    def bar(d, o, h, l, c, v=1):
        return {"date": d, "open": o, "high": h, "low": l, "last": c, "volume": v}

    good = [bar("2026-11-18", 10, 11, 9.5, 10.5), bar("2026-11-19", 10.5, 12, 10, 11.8)]
    clean, rep = validate_bars(good, code="cmwti", source="sina")
    assert len(clean) == 2 and rep["contract_ok"] and not rep["price_jumps"], (clean, rep)

    # 个别坏根（占比 < 20%）过滤后保留好根
    many = [bar("2026-11-%02d" % (1 + i), 10 + i, 11 + i, 9 + i, 10.5 + i) for i in range(9)]
    bad = many + [bar("2026-11-20", 12, 9, 13, 11)]
    clean, rep = validate_bars(bad)
    assert len(clean) == 9 and rep["reasons"].get("high_lt_low") == 1 and rep["contract_ok"], rep

    # 坏根占比超阈值 → 整批拒收（契约破坏，交给调用方降级）
    clean, rep = validate_bars(good + [bar("2026-11-20", 12, 9, 13, 11)])
    assert not clean and not rep["contract_ok"], rep

    # 整批字段序对调（high/low 互换）→ 契约破坏 → 自愈修复
    swapped = [bar("2026-11-18", 10, 9.5, 11, 10.5), bar("2026-11-19", 10.5, 10, 12, 11.8),
               bar("2026-11-20", 11.8, 11, 13, 12.5)]
    clean, rep, action = guard_bars(swapped, code="cmusdcny", source="sina")
    assert action == "repaired" and len(clean) == 3, (action, rep)
    assert clean[0]["high"] == 11 and clean[0]["low"] == 9.5, clean[0]

    # 完全乱序、不可修复的数据 → 整批拒收
    junk = [{"date": "2026-11-18", "open": 10, "high": 1, "low": 100, "last": 0.0001},
            {"date": "x", "open": "a", "high": None, "low": 0, "last": -1}]
    clean, rep, action = guard_bars(junk)
    assert action == "rejected" and not clean and not rep["contract_ok"], (action, rep)

    # 异常波动：告警但不拒收（换月跳空是真实存在的）
    jump = [bar("2026-11-18", 10, 11, 9, 10), bar("2026-11-19", 19, 20, 18, 19.5)]
    clean, rep = validate_bars(jump, max_move=0.6)
    assert len(clean) == 2 and len(rep["price_jumps"]) == 1, rep

    # 重复日期去重、按日期排序
    dup = [bar("2026-11-19", 10.5, 12, 10, 11.8), good[0]]
    clean, rep = validate_bars(dup)
    assert len(clean) == 2 and clean[0]["date"] == "2026-11-18", clean

    print("[data_quality selftest] PASS — 单根/整批/自愈/拒收/跳空/去重全部通过")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    else:
        print(__doc__)
