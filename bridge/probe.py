#!/usr/bin/env python3
"""probe.py — 三源端到端主动拨测（v2.53，零依赖/Py3.9）。

为什么需要
----------
v2.52/2.53 的日志与告警都是"被动"的——只有真实请求失败才知道源挂了。
本模块主动、低频地探测 TradingView / 新浪 / 东财三个源的可用性：
  · 不依赖真实自选标的，不写业务缓存（不污染 klines/quotes）；
  · 轻量：TV 用 TCP 连通探测（不做完整订阅），新浪/东财用单条小请求；
  · 结果写入 obs 事件 probe.source，供 alert 规则消费与 --status 查询；
  · 内置 30 分钟节流，刷新循环可放心高频调用（maybe_probe）。

探针可注入（probe_source(name, fetcher)），selftest 完全离线。
"""
import json
import os
import socket
import sys
import time
import urllib.request
from datetime import datetime
from pathlib import Path

try:
    import obs
except Exception:
    obs = None

HERE = Path(__file__).resolve().parent
STATE_PATH = HERE / "_probe_state.json"
PROBE_INTERVAL_MIN = 30          # 节流：30 分钟内只真实拨测一次
TIMEOUT = 8
UA = {"User-Agent": ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                     "AppleWebKit/537.36 Chrome/124.0 Safari/537.36"),
      "Referer": "https://finance.sina.com.cn"}

SINA_FX_URL = ("https://vip.stock.finance.sina.com.cn/forex/api/jsonp.php/"
               "var%20_p=/NewForexService.getDayKLine?symbol=fx_susdcny")
EM_URL = ("https://push2his.eastmoney.com/api/qt/stock/kline/get"
          "?secid=100.UDI&klt=101&fqt=0&lmt=10&end=20500101"
          "&fields1=f1,f2,f3&fields2=f51,f52,f53,f54,f55,f56"
          "&ut=f057cbcbce2a86e2866ab8877db1d059")
TV_HOST, TV_PORT = "data.tradingview.com", 443


# ---- 探针实现（每个返回 (ok, detail, latency_ms)，不抛异常）----
def probe_tv():
    t0 = time.time()
    try:
        with socket.create_connection((TV_HOST, TV_PORT), timeout=TIMEOUT):
            pass
        return True, f"TCP {TV_HOST}:{TV_PORT} 可达", int((time.time() - t0) * 1000)
    except Exception as e:
        return False, f"TCP 不可达: {str(e)[:120]}", int((time.time() - t0) * 1000)


def _http_text(url):
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        return resp.read().decode("utf-8", "ignore")


def probe_sina():
    t0 = time.time()
    try:
        text = _http_text(SINA_FX_URL)
        # 轻量结构校验：管道分隔的日K片段至少 3 段即视为健康
        segs = [s for s in text.split("|") if s.strip()]
        ok = len(segs) >= 3
        return ok, f"新浪外汇返回 {len(segs)} 段", int((time.time() - t0) * 1000)
    except Exception as e:
        return False, f"新浪请求失败: {str(e)[:120]}", int((time.time() - t0) * 1000)


def probe_em():
    t0 = time.time()
    try:
        obj = json.loads(_http_text(EM_URL))
        klines = ((obj.get("data") or {}).get("klines") or [])
        ok = len(klines) >= 3
        return ok, f"东财美元指数返回 {len(klines)} 根", int((time.time() - t0) * 1000)
    except Exception as e:
        return False, f"东财请求失败: {str(e)[:120]}", int((time.time() - t0) * 1000)


PROBES = {"tradingview": probe_tv, "sina": probe_sina, "em": probe_em}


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


def probe_source(name, fetcher=None):
    """对单个源拨测并写 obs 事件。fetcher 可注入（selftest）。返回事件 dict。"""
    fn = fetcher or PROBES.get(name)
    if fn is None:
        return None
    try:
        ok, detail, lat = fn()
    except Exception as e:
        ok, detail, lat = False, f"探针异常: {str(e)[:120]}", 0
    rec = {"source": name, "ok": bool(ok), "detail": detail, "latency_ms": lat}
    if obs is not None:
        obs.log("probe.source", level=("info" if ok else "warn"), **rec)
    return rec


def probe_all(fetchers=None, emit=True):
    """拨测全部三源。fetchers={name: fn} 可注入。返回 {name: rec}。"""
    fetchers = fetchers or {}
    results = {}
    for name in PROBES:
        results[name] = probe_source(name, fetchers.get(name))
    if emit and obs is not None:
        healthy = [n for n, r in results.items() if r and r["ok"]]
        obs.log("probe.round", sources=len(results), healthy=len(healthy),
                degraded=[n for n, r in results.items() if r and not r["ok"]])
    return results


def maybe_probe(force=False, now=None, fetchers=None):
    """节流入口：距上次拨测未到间隔则跳过，返回 None；到点则真实拨测并更新状态。"""
    now = now or datetime.now().astimezone()
    state = _load_state()
    if not force:
        try:
            last = datetime.fromisoformat(state.get("last_ts", ""))
            if (now - last).total_seconds() < PROBE_INTERVAL_MIN * 60:
                return None
        except (ValueError, TypeError):
            pass
    results = probe_all(fetchers=fetchers)
    state["last_ts"] = now.isoformat(timespec="seconds")
    state["last_result"] = {k: v["ok"] for k, v in results.items() if v}
    _save_state(state)
    return results


def status():
    state = _load_state()
    return {"last_ts": state.get("last_ts"), "last_result": state.get("last_result", {}),
            "interval_min": PROBE_INTERVAL_MIN}


def selftest():
    global STATE_PATH
    orig = STATE_PATH
    STATE_PATH = HERE / "_probe_state_selftest.json"
    try:
        if STATE_PATH.exists():
            STATE_PATH.unlink()

        # 注入式 fetcher：全健康 / 一源失效
        calls = {"n": 0}
        def ok_fn():
            calls["n"] += 1
            return True, "mock ok", 10
        def bad_fn():
            calls["n"] += 1
            return False, "mock down: TIMEOUT", 9000

        fetchers = {"tradingview": ok_fn, "sina": bad_fn, "em": ok_fn}
        now = datetime.now().astimezone()
        r = maybe_probe(force=True, now=now, fetchers=fetchers)
        assert set(r) == {"tradingview", "sina", "em"}, r
        assert r["sina"]["ok"] is False and r["sina"]["latency_ms"] == 9000, r
        assert calls["n"] == 3, calls

        # 节流：紧接着再调不触发
        before = calls["n"]
        assert maybe_probe(now=now, fetchers=fetchers) is None, "节流期内应跳过"
        assert calls["n"] == before, "节流期内不应调用探针"

        # 强制可再拨测
        maybe_probe(force=True, now=now, fetchers=fetchers)
        assert calls["n"] == before + 3, calls

        st = status()
        assert st["last_result"]["sina"] is False and st["interval_min"] == 30, st
    finally:
        STATE_PATH = orig
        try:
            if (HERE / "_probe_state_selftest.json").exists():
                (HERE / "_probe_state_selftest.json").unlink()
        except Exception:
            pass

    print("[probe selftest] PASS — 三源拨测/注入/节流/强制/状态通过")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    elif "--run" in sys.argv:
        print(json.dumps(probe_all(), ensure_ascii=False, indent=2))
    elif "--status" in sys.argv:
        print(json.dumps(status(), ensure_ascii=False, indent=2))
    else:
        print(__doc__)
