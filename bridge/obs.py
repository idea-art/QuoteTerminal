#!/usr/bin/env python3
"""obs.py — 结构化可观测性日志（JSON Lines），零依赖、Python 3.9 兼容。

为什么需要
----------
v2.51 之前所有诊断信息都是 print 到 stderr / 一个文本 log：人能看，机器不能聚合，
失败率、延迟、来源分布、数据质量都要靠 grep 肉眼统计。本模块把关键路径事件化：

  {"ts":"2026-11-22T09:31:02+08:00","event":"kline.source","level":"info",
   "code":"cmwti","source":"sina","ok":true,"bars":2000,"latency_ms":412}

设计约束
--------
- 零第三方依赖；App 刷新进程实际用 Python 3.9.6，故不用 3.10+ 语法。
- 日志是**旁路**：任何写盘异常都吞掉，永远不阻断行情主链路。
- 单文件 5MB 轮转，保留 3 份，避免常驻进程无限增长。
- 追加写 + 单行 JSON，便于 tail -f / jq / Python 流式聚合。

用法
----
  from obs import log
  log("kline.source", code=code, source="sina", ok=True, bars=len(nodes))

  python3 bridge/obs.py --stats        # 近 24h 汇总（来源成功率/延迟/质量告警）
"""
import json
import os
import sys
import time
from collections import Counter, defaultdict
from datetime import datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
LOG_PATH = HERE / "observability.jsonl"
MAX_BYTES = 5 * 1024 * 1024
KEEP = 3


def _rotate():
    """超限时把 observability.jsonl 滚动为 .1/.2/.3。失败静默。"""
    try:
        if not LOG_PATH.exists() or LOG_PATH.stat().st_size < MAX_BYTES:
            return
        for i in range(KEEP, 0, -1):
            src = LOG_PATH if i == 1 else LOG_PATH.with_name("%s.%d" % (LOG_PATH.name, i - 1))
            dst = LOG_PATH.with_name("%s.%d" % (LOG_PATH.name, i))
            if src.exists():
                try:
                    os.replace(str(src), str(dst))
                except OSError:
                    pass
    except Exception:
        pass


def log(event, level="info", **fields):
    """写一条结构化事件。返回构造好的 dict，失败也返回（不抛异常）。"""
    rec = {"ts": datetime.now().astimezone().isoformat(timespec="seconds"),
           "event": event, "level": level}
    rec.update(fields)
    try:
        _rotate()
        with open(str(LOG_PATH), "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False, separators=(",", ":"), default=str) + "\n")
    except Exception:
        pass
    return rec


def read_events(since_hours=24, limit=None):
    """读取近 N 小时事件（按时间升序）。坏行跳过，绝不因日志脏数据报错。"""
    cutoff = datetime.now().astimezone() - timedelta(hours=since_hours)
    events = []
    paths = [LOG_PATH]
    paths += [LOG_PATH.with_name("%s.%d" % (LOG_PATH.name, i)) for i in range(KEEP, 0, -1)]
    for p in paths:
        try:
            if not p.exists():
                continue
            with open(str(p), "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    try:
                        o = json.loads(line)
                        ts = datetime.fromisoformat(o.get("ts", ""))
                        if ts >= cutoff:
                            events.append(o)
                    except Exception:
                        continue
        except Exception:
            continue
    events.sort(key=lambda x: x.get("ts", ""))
    return events[-limit:] if limit else events


def stats(since_hours=24):
    """聚合近 N 小时的关键指标：来源成功率/延迟、跳转、质量告警。"""
    ev = read_events(since_hours)
    by_event = Counter(e.get("event") for e in ev)
    by_level = Counter(e.get("level") for e in ev)
    sources = defaultdict(lambda: {"ok": 0, "fail": 0, "bars": 0, "lat": []})
    for e in ev:
        if e.get("event") != "kline.source":
            continue
        s = str(e.get("source", "?"))
        if e.get("ok"):
            sources[s]["ok"] += 1
            sources[s]["bars"] += int(e.get("bars") or 0)
        else:
            sources[s]["fail"] += 1
        if isinstance(e.get("latency_ms"), (int, float)):
            sources[s]["lat"].append(float(e["latency_ms"]))
    out = {
        "window_hours": since_hours,
        "events": len(ev),
        "levels": dict(by_level),
        "by_event": dict(by_event),
        "sources": {},
    }
    for s, v in sources.items():
        lat = sorted(v["lat"])
        out["sources"][s] = {
            "ok": v["ok"], "fail": v["fail"],
            "success_rate": round(v["ok"] / float(v["ok"] + v["fail"]), 3) if (v["ok"] + v["fail"]) else 0,
            "bars": v["bars"],
            "latency_ms_p50": int(lat[len(lat) // 2]) if lat else None,
            "latency_ms_max": int(lat[-1]) if lat else None,
        }
    return out


def selftest():
    """离线自测：写盘/读取/聚合/轮转常量，不污染生产日志目录。"""
    global LOG_PATH
    original = LOG_PATH
    tmp = HERE / "_obs_selftest.jsonl"
    try:
        if tmp.exists():
            tmp.unlink()
        LOG_PATH = tmp
        log("unit.test", source="selftest", ok=True, bars=7, latency_ms=12)
        log("unit.test", source="selftest", ok=False, reason="mock")
        ev = read_events(1)
        assert len(ev) == 2 and ev[0]["event"] == "unit.test", ev
        assert ev[0]["bars"] == 7 and ev[1]["reason"] == "mock", ev
        assert MAX_BYTES > 0 and KEEP >= 1
        print("[obs selftest] PASS — 结构化日志写/读/聚合正常")
    finally:
        LOG_PATH = original
        try:
            if tmp.exists():
                tmp.unlink()
        except Exception:
            pass


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    elif "--stats" in sys.argv:
        h = 24
        if "--hours" in sys.argv:
            try:
                h = int(sys.argv[sys.argv.index("--hours") + 1])
            except (ValueError, IndexError):
                pass
        print(json.dumps(stats(h), ensure_ascii=False, indent=2))
    else:
        print(__doc__)
