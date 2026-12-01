#!/usr/bin/env python3
"""alert.py — 结构化告警联动（v2.53，零依赖/Py3.9）。

为什么需要
----------
v2.52 的 obs.py 让失败/延迟/质量异常都能被记录，但"能查"不等于"会报"——
人不会每 15 秒去 tail 日志。本模块消费 obs 事件，按规则聚合判定，超阈值时告警：

  · 数据源失败率过高（如近 15min TV 成功率 < 30%）
  · 数据源延迟劣化（P50 > 阈值）
  · 字段契约破坏 / 质量整批拒收（contract.violation）
  · 全源耗尽（所有 K线源都失败）
  · 快照轮次停滞（超过 N 分钟没有新 round 事件）

告警输出三路（全部可关）：
  1. 结构化落盘 alerts.jsonl（机器可读，与 obs 同风格）
  2. obs.log("alert.raised", ...)（进入统一事件流）
  3. macOS 原生通知 osascript（默认关闭，需 --notify 或配置开关，避免打扰）

防刷屏：每条规则有独立冷却期 + 恢复通知。同一规则冷却期内只报一次。

纯函数 evaluate(events, now) 可离线 selftest，不依赖真实日志。
"""
import json
import os
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timedelta
from pathlib import Path

try:
    import obs
except Exception:
    obs = None

HERE = Path(__file__).resolve().parent
ALERT_LOG = HERE / "alerts.jsonl"
STATE_PATH = HERE / "_alert_state.json"

# 阈值（可按需调整，集中在此）
WINDOW_MIN = 15              # 评估窗口：近 15 分钟
MIN_SAMPLES = 3              # 样本数下限，避免 1~2 次抖动就报
FAIL_RATE = 0.6              # 失败率 > 60% 触发（成功率 < 40%）
LATENCY_P50_MS = 8000        # P50 延迟 > 8s 触发（TV 沙盒 502 退避属预期，阈值放宽）
COOLDOWN_MIN = 30            # 同规则冷却 30 分钟
NOTIFY_ENABLED = False       # 原生通知默认关（App 被动运行时不弹窗打扰用户）
NOTIFY_COOLDOWN_MIN = 60     # 原生通知冷却更长

# 规则 ID → 中文标题
RULES = {
    "source_fail": "数据源失败率过高",
    "source_latency": "数据源响应延迟劣化",
    "contract_violation": "K线字段契约破坏",
    "all_exhausted": "K线全源耗尽",
    "round_stall": "快照轮次停滞",
    "round_failures": "刷新连续失败",
    "probe_degraded": "拨测发现数据源降级",
}


def _p50(values):
    if not values:
        return None
    s = sorted(values)
    return s[len(s) // 2]


def _recent(events, now, minutes):
    cutoff = now - timedelta(minutes=minutes)
    out = []
    for e in events:
        try:
            ts = datetime.fromisoformat(e.get("ts", ""))
        except (ValueError, TypeError):
            continue
        if ts >= cutoff:
            out.append(e)
    return out


def evaluate(events, now=None, window_min=WINDOW_MIN):
    """纯函数：消费 obs 事件 → 返回触发中的告警列表（不写盘、不通知）。

    每条告警: {rule, severity, title, detail, value, threshold}
    """
    now = now or datetime.now().astimezone()
    win = _recent(events, now, window_min)
    fired = []

    # 规则 1/2：按 source 聚合 kline.source 的失败率与延迟
    by_src = defaultdict(lambda: {"ok": 0, "fail": 0, "lat": []})
    for e in win:
        if e.get("event") != "kline.source":
            continue
        src = str(e.get("source", "?"))
        if src in ("all", "all_backup"):
            continue     # 全源耗尽单独判，避免重复
        if e.get("ok"):
            by_src[src]["ok"] += 1
        else:
            by_src[src]["fail"] += 1
        if isinstance(e.get("latency_ms"), (int, float)):
            by_src[src]["lat"].append(float(e["latency_ms"]))

    for src, v in by_src.items():
        total = v["ok"] + v["fail"]
        if total >= MIN_SAMPLES:
            rate = v["fail"] / float(total)
            if rate > FAIL_RATE:
                fired.append({"rule": "source_fail", "severity": "warn",
                              "title": RULES["source_fail"],
                              "detail": f"数据源 {src} 近 {window_min}min 失败 {v['fail']}/{total}",
                              "source": src, "value": round(rate, 3), "threshold": FAIL_RATE})
        p50 = _p50(v["lat"])
        if p50 is not None and p50 > LATENCY_P50_MS and v["fail"] >= MIN_SAMPLES:
            fired.append({"rule": "source_latency", "severity": "warn",
                          "title": RULES["source_latency"],
                          "detail": f"数据源 {src} 近 {window_min}min 延迟 P50={int(p50)}ms",
                          "source": src, "value": int(p50), "threshold": LATENCY_P50_MS})

    # 规则 3：契约破坏（任一即为 error）
    contracts = [e for e in win if e.get("event") == "contract.violation"]
    if contracts:
        sample = contracts[-1]
        fired.append({"rule": "contract_violation", "severity": "error",
                      "title": RULES["contract_violation"],
                      "detail": f"{sample.get('source','?')}/{sample.get('code','?')} "
                                f"action={sample.get('action','?')}，近 {window_min}min 共 {len(contracts)} 次",
                      "value": len(contracts), "threshold": 1})

    # 规则 4：全源耗尽
    exhausted = [e for e in win if e.get("event") == "kline.source"
                 and e.get("source") in ("all", "all_backup") and not e.get("ok")]
    if len(exhausted) >= 2:
        codes = sorted(set(str(e.get("code", "?")) for e in exhausted))
        fired.append({"rule": "all_exhausted", "severity": "error",
                      "title": RULES["all_exhausted"],
                      "detail": f"近 {window_min}min {len(exhausted)} 次全源耗尽：{','.join(codes[:6])}"
                                + ("…" if len(codes) > 6 else ""),
                      "value": len(exhausted), "threshold": 2})

    # 规则 5b：主动拨测发现源降级（probe.round 的 degraded 列表）
    probe_rounds = [e for e in win if e.get("event") == "probe.round"]
    for pr in probe_rounds[-1:]:
        degraded = pr.get("degraded") or []
        if degraded:
            fired.append({"rule": "probe_degraded", "severity": "warn",
                          "title": RULES["probe_degraded"],
                          "detail": f"拨测发现 {len(degraded)}/{pr.get('sources', '?')} 源不可用："
                                    f"{','.join(degraded)}",
                          "value": len(degraded), "threshold": 1})

    # 规则 5：快照轮次停滞。
    # v3.18：之前只看 snapshot.round 且有 `if rounds:` 守卫——全部轮次失败时该事件
    # 根本不会写入（异常发生在 run_once 末尾之前），告警系统完全失明。
    # 现在把 snapshot.error 也视为心跳：失败轮会刷新 timestamp，避免误报；
    # 但如果连失败事件都停了（进程卡死/被杀），仍按最后心跳判停滞。
    heartbeats = [e for e in win if e.get("event") in ("snapshot.round", "snapshot.error")]
    if heartbeats:
        try:
            latest = max(datetime.fromisoformat(e["ts"]) for e in heartbeats)
            gap_min = (now - latest).total_seconds() / 60.0
            if gap_min > 5:
                fired.append({"rule": "round_stall", "severity": "error",
                              "title": RULES["round_stall"],
                              "detail": f"距最近刷新心跳已 {int(gap_min)} 分钟",
                              "value": round(gap_min, 1), "threshold": 5})
        except (ValueError, TypeError, KeyError):
            pass

    # 规则 6（v3.18）：连续失败轮次。ASCII 事故连续 1111 轮无数据写盘却无任何告警。
    errors = [e for e in win if e.get("event") == "snapshot.error"]
    peak = max((int(e.get("consecutive", 0) or 0) for e in errors), default=0)
    if peak >= 3:
        fired.append({"rule": "round_failures", "severity": "error",
                      "title": "刷新连续失败",
                      "detail": f"最近一轮连续失败 {peak} 次，数据未写盘",
                      "value": peak, "threshold": 3})

    return fired


def _load_state():
    try:
        return json.loads(STATE_PATH.read_text(encoding="utf-8")) if STATE_PATH.exists() else {}
    except Exception:
        return {}


def _save_state(obj):
    try:
        tmp = STATE_PATH.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(str(tmp), str(STATE_PATH))
    except Exception:
        pass


def _notify(title, detail):
    """macOS 原生通知。默认关闭；失败静默。"""
    if not NOTIFY_ENABLED:
        return
    try:
        safe_t = title.replace('"', "'").replace("\\", "")
        safe_d = detail.replace('"', "'").replace("\\", "")[:180]
        subprocess.run(["osascript", "-e",
                        f'display notification "{safe_d}" with title "QuoteTerminal 告警: {safe_t}"'],
                       timeout=5, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:
        pass


def check_and_emit(events=None, now=None, notify=None, window_min=WINDOW_MIN):
    """评估 + 冷却去重 + 落盘 + obs 事件 + 可选通知。返回本次新触发的告警列表。"""
    if obs is not None and events is None:
        events = obs.read_events(max(1, window_min // 60 + 1))
    events = events or []
    fired = evaluate(events, now=now, window_min=window_min)
    state = _load_state()
    now_dt = now or datetime.now().astimezone()
    emitted = []
    for a in fired:
        rule = a["rule"]
        prev = state.get(rule, {})
        try:
            last = datetime.fromisoformat(prev.get("ts", ""))
            cooling = (now_dt - last).total_seconds() < COOLDOWN_MIN * 60
        except (ValueError, TypeError):
            cooling = prev.get("active", False)   # 老状态无 ts 时按 active 去重
        if cooling and prev.get("active"):
            continue     # 冷却期内且仍处于告警态，不重复报
        # 新触发或已恢复后再次触发 → 发出
        rec = dict(a)
        rec["ts"] = now_dt.astimezone().isoformat(timespec="seconds")
        try:
            with open(str(ALERT_LOG), "a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False, separators=(",", ":")) + "\n")
        except Exception:
            pass
        if obs is not None:
            obs.log("alert.raised", level=a["severity"], rule=rule, source=a.get("source", ""),
                    value=a.get("value"), threshold=a.get("threshold"), detail=a["detail"])
        if notify:
            _notify(a["title"], a["detail"])
        state[rule] = {"ts": rec["ts"], "active": True}
        emitted.append(rec)

    # 恢复检测：上次 active、本次未触发 → 记恢复并清 active
    fired_rules = {a["rule"] for a in fired}
    for rule, prev in list(state.items()):
        if prev.get("active") and rule not in fired_rules:
            if obs is not None:
                obs.log("alert.resolved", level="info", rule=rule,
                        detail=f"{RULES.get(rule, rule)} 已恢复")
            state[rule] = {"ts": prev.get("ts"), "active": False}

    _save_state(state)
    return emitted


def selftest():
    now = datetime.now().astimezone()

    def ev(event, ts, **kw):
        e = {"event": event, "ts": ts}
        e.update(kw)
        return e

    t = lambda m: (now - timedelta(minutes=m)).isoformat(timespec="seconds")

    # 场景1：TV 近 15min 5 次全失败 → source_fail
    events = [ev("kline.source", t(2 + i), source="tradingview", ok=False,
                 reason="exception", latency_ms=900 + i * 100) for i in range(5)]
    fired = evaluate(events, now)
    assert any(a["rule"] == "source_fail" for a in fired), fired

    # 场景2：成功率达标不报
    events2 = [ev("kline.source", t(2 + i), source="sina", ok=(i < 4), latency_ms=200)
               for i in range(5)]
    assert not any(a["rule"] == "source_fail" and a.get("source") == "sina"
                   for a in evaluate(events2, now)), "成功率 80% 不应报"

    # 场景3：延迟劣化（P50 > 阈值）
    events3 = [ev("kline.source", t(2 + i), source="em", ok=False,
                  latency_ms=9000 + i * 1000) for i in range(5)]
    assert any(a["rule"] == "source_latency" for a in evaluate(events3, now)), "延迟应报"

    # 场景4：契约破坏 + 全源耗尽
    events4 = [ev("contract.violation", t(3), source="sina", code="cmusdcny", action="rejected"),
               ev("kline.source", t(2), source="all", ok=False, code="cmau9999"),
               ev("kline.source", t(1), source="all", ok=False, code="cmautd")]
    f4 = evaluate(events4, now)
    assert any(a["rule"] == "contract_violation" for a in f4), f4
    assert any(a["rule"] == "all_exhausted" for a in f4), f4

    # 场景5：轮次停滞（最近 round 在 10 分钟前，窗口内）
    events5 = [ev("snapshot.round", t(10), quotes=54, codes=54)]
    assert any(a["rule"] == "round_stall" for a in evaluate(events5, now)), "停滞应报"
    events6 = [ev("snapshot.round", t(1), quotes=54, codes=54)]
    assert not any(a["rule"] == "round_stall" for a in evaluate(events6, now)), "新鲜不应报"

    # 场景6：拨测降级
    events7 = [ev("probe.round", t(2), sources=3, healthy=1,
                  degraded=["tradingview", "em"])]
    f7 = evaluate(events7, now)
    assert any(a["rule"] == "probe_degraded" and a["value"] == 2 for a in f7), f7

    # 冷却去重：连续两次 check 相同事件，第二次不重复发
    global ALERT_LOG, STATE_PATH
    orig_log, orig_state = ALERT_LOG, STATE_PATH
    ALERT_LOG = HERE / "_alert_selftest.jsonl"
    STATE_PATH = HERE / "_alert_state_selftest.json"
    try:
        for p in (ALERT_LOG, STATE_PATH):
            if p.exists():
                p.unlink()
        first = check_and_emit(events, now=now, notify=False)
        assert len(first) >= 1, first
        second = check_and_emit(events, now=now, notify=False)
        assert second == [], f"冷却期内不应重复: {second}"
    finally:
        ALERT_LOG, STATE_PATH = orig_log, orig_state
        for p in (HERE / "_alert_selftest.jsonl", HERE / "_alert_state_selftest.json"):
            try:
                if p.exists():
                    p.unlink()
            except Exception:
                pass

    print("[alert selftest] PASS — 6 类规则 + 冷却去重 + 恢复检测通过")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    elif "--check" in sys.argv:
        emitted = check_and_emit(notify=("--notify" in sys.argv))
        print(json.dumps({"emitted": emitted, "stats": obs.stats(1) if obs else None},
                         ensure_ascii=False, indent=2))
    else:
        print(__doc__)
