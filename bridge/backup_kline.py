#!/usr/bin/env python3
"""backup_kline.py — TradingView 之外的两个知名公开备用日K源（v2.51）。

背景
----
v2.48 用 TradingView 公开 WebSocket 补期货/外汇/贵金属日K，但它是单点：
一旦 TradingView 不可达（地区封锁/代理/CDN 故障），大宗 K线区就空。
本模块逆向并落地两个**中国大陆可直连、免鉴权**的知名行情源作为备份：

  备源 A — 新浪财经（finance.sina.com.cn），覆盖：
    · 外盘期货/贵金属：GlobalFuturesService.getGlobalFuturesDailyKLine
      symbol = CL/OIL/NG/HG/CAD/NID/ZSD/GC/SI/XAU/XAG/CHA50CFD ...
      实测 1996~至今完整日K（JSONP: [{date,open,high,low,close,volume...}]）
    · 外汇：NewForexService.getDayKLine?symbol=fx_susdcny
      实测 1994~至今（管道分隔: "日期,O,H,L,C,|日期,O,H,L,C,|..."）

  备源 B — 东方财富（eastmoney.com），push2his kline/get，覆盖：
    · 指数   secid=1.000300 / 100.UDI（美元指数）等
    · 外盘期货 secid=102.CL00Y（NYMEX原油）等
    · JSON: data.klines = ["日期,O,C,H,L,成交量,...", ...]（注意第3列是收盘）

设计约束
--------
- 零第三方依赖（只用标准库 urllib/json），Python 3.9（App 刷新进程解释器）兼容。
- 每个 provider 独立熔断（连续失败暂停），避免某源整体不可达时每轮耗时。
- 共享磁盘缓存（6h TTL），与 tv_kline 同样的低频思路。
- 纯函数（JSONP 解析、CSV 行解析、归一化）可离线自测：`--selftest`。
- 不抛异常到调用方；失败返回 ([], "")，由 fetch_live 优雅降级。

不覆盖的标的（仍由 tv_kline / 腾讯标准接口负责）：
  · 上金所现货 gds_AU9999/AUTD（新浪 gds 接口另有格式，暂不重复实现）
"""
import json
import os
import re
import sys
import time
import urllib.request
from pathlib import Path

# v2.52：结构化日志 + 数据质量闸门。均为旁路增强，导入失败时原链路零损失。
try:
    from obs import log as _obs_log
except Exception:
    def _obs_log(*args, **kwargs):
        pass
try:
    from data_quality import guard_bars as _guard_bars
except Exception:
    _guard_bars = None

HERE = Path(__file__).resolve().parent
UA = {"User-Agent": ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                     "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"),
      "Referer": "https://finance.sina.com.cn"}

SINA_FUTURES = ("https://stock2.finance.sina.com.cn/futures/api/jsonp.php/"
                "var%20_{sym}=/GlobalFuturesService.getGlobalFuturesDailyKLine?symbol={sym}")
SINA_FX = ("https://vip.stock.finance.sina.com.cn/forex/api/jsonp.php/"
           "var%20_{sym}=/NewForexService.getDayKLine?symbol={sym}")
EM_KLINE = ("https://push2his.eastmoney.com/api/qt/stock/kline/get"
            "?secid={secid}&klt=101&fqt=0&lmt={limit}&end=20500101"
            "&fields1=f1,f2,f3,f4,f5,f6&fields2=f51,f52,f53,f54,f55,f56"
            "&ut=f057cbcbce2a86e2866ab8877db1d059")

CACHE_PATH = HERE / "_backup_kline_cache.json"
CACHE_TTL = 6 * 3600
TIMEOUT = 12
FAIL_BASE = 300
FAIL_MAX = 3600

# ---- 标的 → 各源 symbol 映射（依据 bulk_catalog 的 source/symbol 派生，集中在此便于维护）----
# 新浪外盘期货 symbol = 腾讯 hf_ 后缀（已实测 CL/OIL/NG/HG/CAD/GC/XAU 全部有效）
SINA_FUTURES_SYMBOLS = {
    "cmoil": "OIL", "cmwti": "CL", "cmng": "NG", "cmcopper": "HG",
    "cmlmecopper": "CAD", "cmlmenickel": "NID", "cmlmezinc": "ZSD",
    "cmnygold": "GC", "cmnysilver": "SI", "cmgold": "XAU", "cmsilver": "XAG",
    "cma50": "CHA50CFD",
    # 数字商品：新浪 GlobalFuturesService 对 BTC 有完整日K（2017 至今，已实测）
    "cmbtc": "BTC",
}
# 新浪外汇 symbol = 源站 fx_ 代码（已实测 fx_susdcny 有效）
SINA_FX_SYMBOLS = {
    "cmusdcny": "fx_susdcny", "cmusdcnh": "fx_susdcnh", "cmusdjpy": "fx_susdjpy",
    "cmusdeur": "fx_susdeur", "cmgbpusd": "fx_sgbpusd", "cmnzdcny": "fx_snzdcny",
    "cmjpycny": "fx_sjpycny", "cmhkcny": "fx_shkdcny", "cmaudusd": "fx_saudusd",
    "cmeurusd": "fx_seurusd", "cmgbpcny": "fx_sgbpcny", "cmaudcny": "fx_saudcny",
}
# 东财 secid（已实测 100.UDI / 1.000300 / 102.CL00Y 有效）
EM_SECID = {
    "cmdxy": "100.UDI", "cmwti": "102.CL00Y",
    "cmcsi300": "1.000300", "cmcsi500": "1.000905", "cmcsi902": "1.000902",
    "cmcsi985": "1.000985", "cmsse50": "1.000016",
}


# ---------------------------------------------------------------------------
# 纯函数：解析各源响应（离线可测）
# ---------------------------------------------------------------------------
def parse_sina_futures(text):
    """解析新浪外盘期货 JSONP → [{date,open,high,low,last,volume}]。"""
    if not text:
        return []
    try:
        m = re.search(r"=\s*\(?\s*(\[.*\])\s*\)?\s*;?\s*$", text.strip(), re.S)
        payload = m.group(1) if m else text[text.find("["):text.rfind("]") + 1]
        rows = json.loads(payload)
    except (ValueError, TypeError, AttributeError):
        return []
    out = []
    for r in rows:
        try:
            d = str(r["date"])[:10]
            if not re.match(r"^\d{4}-\d{2}-\d{2}$", d):
                continue
            out.append({"date": d, "open": float(r["open"]), "high": float(r["high"]),
                        "low": float(r["low"]), "last": float(r["close"]),
                        "volume": float(r.get("volume") or 0)})
        except (KeyError, TypeError, ValueError):
            continue
    return out


def parse_sina_fx(text):
    """解析新浪外汇日K（管道分隔 "日期,O,H,L,C,|..."）→ 统一节点。"""
    if not text:
        return []
    out = []
    for seg in text.split("|"):
        seg = seg.strip().strip(",").strip()
        if not seg:
            continue
        parts = seg.split(",")
        if len(parts) < 5 or not re.match(r"^\d{4}-\d{2}-\d{2}$", parts[0].strip()):
            continue
        try:
            # 新浪外汇顺序: 日期,开盘,最低,最高,收盘（实测 2026-11-20:
            # 6.6800/6.6674/6.6800/6.6714 → 开/低/高/收，与 App 快照收盘 6.6714 一致）
            out.append({"date": parts[0].strip(), "open": float(parts[1]),
                        "low": float(parts[2]), "high": float(parts[3]),
                        "last": float(parts[4]), "volume": 0.0})
        except (ValueError, IndexError):
            continue
    return out


def parse_em(text):
    """解析东财 push2his klines → 统一节点。注意字段序: 日期,开,收,高,低,量。"""
    if not text:
        return []
    try:
        obj = json.loads(text)
        klines = ((obj.get("data") or {}).get("klines") or [])
    except (ValueError, TypeError, AttributeError):
        return []
    out = []
    for line in klines:
        p = str(line).split(",")
        if len(p) < 5 or not re.match(r"^\d{4}-\d{2}-\d{2}$", p[0]):
            continue
        try:
            # 东财: 日期,开盘,收盘,最高,最低,成交量
            out.append({"date": p[0], "open": float(p[1]), "last": float(p[2]),
                        "high": float(p[3]), "low": float(p[4]),
                        "volume": float(p[5]) if len(p) > 5 else 0.0})
        except (ValueError, IndexError):
            continue
    return out


def normalize_candles(candles, limit):
    by_date = {}
    for c in candles:
        if c.get("date"):
            by_date[c["date"]] = c
    rows = [by_date[k] for k in sorted(by_date)]
    return rows[-limit:] if limit and len(rows) > limit else rows


def apply_quality(nodes, code, provider):
    """v2.52 质量闸门：返回 (clean, action, report)，并把异常事件化。"""
    if _guard_bars is None:
        return nodes, "ok", {}
    clean, rep, action = _guard_bars(nodes, code=code, source=provider)
    if action == "repaired":
        _obs_log("contract.violation", level="error", code=code, source=provider,
                 action="repaired", reasons=rep.get("reasons"), kept=len(clean))
    elif action == "rejected":
        _obs_log("contract.violation", level="error", code=code, source=provider,
                 action="rejected", reasons=rep.get("reasons"),
                 repaired_ratio=rep.get("repaired_ratio"), repaired_kept=rep.get("repaired_kept"))
    elif action == "filtered":
        _obs_log("quality.filtered", level="warn", code=code, source=provider,
                 dropped=rep.get("dropped"), reasons=rep.get("reasons"))
    jumps = rep.get("price_jumps") or []
    if jumps:
        _obs_log("quality.price_jump", level="warn", code=code, source=provider,
                 count=len(jumps), sample=jumps[:5])
    return clean, action, rep


# ---------------------------------------------------------------------------
# 网络请求（带熔断）
# ---------------------------------------------------------------------------
def _http(url):
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        return resp.read().decode("utf-8", "ignore")


# 每个 provider 的进程内熔断状态：{provider: until_ts}
_BREAKER = {}
BREAKER_COOLDOWN = 600


def _down(p):
    return time.time() < _BREAKER.get(p, 0)


def _trip(p):
    _BREAKER[p] = time.time() + BREAKER_COOLDOWN


def _clear(p):
    _BREAKER.pop(p, None)


def _load_cache():
    try:
        return json.loads(CACHE_PATH.read_text(encoding="utf-8")) if CACHE_PATH.exists() else {}
    except Exception:
        return {}


def _save_cache(obj):
    try:
        tmp = CACHE_PATH.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(str(tmp), str(CACHE_PATH))
    except Exception:
        pass


PROVIDERS = ("sina", "em")


def fetch_daily(code, limit=2000, force=False, providers=None):
    """App 侧统一入口：按 providers 顺序尝试备用源，返回 (nodes, provider_name)。

    providers 缺省按标的类别自动选路：
      外汇 → 新浪外汇；外盘期货/贵金属 → 新浪期货；指数/美元指数 → 东财。
    成功写缓存并返回 (nodes, "sina"|"em")；全失败返回 ([], "")。
    """
    code = str(code).lower()
    if providers is None:
        providers = _default_providers(code)
    if not providers:
        return [], ""

    now = time.time()
    cache = _load_cache()
    # v3.18：缓存键含 limit。盘中尾根同步用 limit=12 曾污染完整 2000 根拉取的缓存，
    # 6h TTL 内所有全量重拉都只拿到 12 根，成为短历史覆盖事故的真实机制。
    cache_key = f"{code}#{int(limit)}"
    if not force:
        hit = cache.get(cache_key)
        if hit and (now - float(hit.get("ts", 0))) < CACHE_TTL and hit.get("nodes"):
            _obs_log("kline.cache", code=code, source=hit.get("provider", ""), hit=True,
                     age_s=int(now - float(hit.get("ts", 0))), bars=len(hit["nodes"]))
            return hit["nodes"], hit.get("provider", "")

    for p in providers:
        if _down(p):
            _obs_log("kline.breaker", level="warn", code=code, source=p, skipped=True)
            continue
        t0 = time.time()
        try:
            nodes = _fetch_provider(p, code, limit)
        except Exception as e:
            lat = int((time.time() - t0) * 1000)
            print(f"  ! backup {p} {code}: {e}", file=sys.stderr)
            _obs_log("kline.source", level="warn", code=code, source=p, ok=False,
                     reason="exception", error=str(e)[:200], latency_ms=lat)
            _trip(p)
            continue
        lat = int((time.time() - t0) * 1000)
        if len(nodes) < 5:
            _obs_log("kline.source", level="warn", code=code, source=p, ok=False,
                     reason="too_few", bars=len(nodes), latency_ms=lat)
            continue
        # v2.52：字段契约破坏 / 坏根超限 → 整批拒收，继续尝试下一源。
        nodes, action, rep = apply_quality(nodes, code, p)
        if len(nodes) < 5:
            _obs_log("kline.source", level="error", code=code, source=p, ok=False,
                     reason="quality_rejected", action=action, latency_ms=lat,
                     total=(rep or {}).get("total"), ratio=(rep or {}).get("ratio"))
            continue
        _obs_log("kline.source", code=code, source=p, ok=True, bars=len(nodes),
                 latency_ms=lat, quality_action=action)
        nodes = normalize_candles(nodes, limit)
        _clear(p)
        cache[cache_key] = {"ts": now, "provider": p, "nodes": nodes}
        _save_cache(cache)
        return nodes, p

    _obs_log("kline.source", level="error", code=code, source="all_backup", ok=False,
             reason="exhausted")
    return [], ""


def _default_providers(code):
    if code in SINA_FX_SYMBOLS:
        return ["sina"]
    if code in SINA_FUTURES_SYMBOLS:
        return ["sina", "em"] if code in EM_SECID else ["sina"]
    if code in EM_SECID:
        return ["em"]
    return ["sina", "em"]


def _fetch_provider(p, code, limit):
    if p == "sina":
        sym = SINA_FX_SYMBOLS.get(code)
        if sym:
            return parse_sina_fx(_http(SINA_FX.format(sym=sym)))
        sym = SINA_FUTURES_SYMBOLS.get(code)
        if sym:
            return parse_sina_futures(_http(SINA_FUTURES.format(sym=sym)))
        return []
    if p == "em":
        secid = EM_SECID.get(code)
        if not secid:
            return []
        return parse_em(_http(EM_KLINE.format(secid=secid, limit=min(limit, 5000))))
    return []


# ---------------------------------------------------------------------------
# 离线自测
# ---------------------------------------------------------------------------
def selftest():
    # 字段序: 日期,开,低,高,收（11-20 实测 6.6800/6.6674/6.6800/6.6714）
    fx = "1994-08-30,8.5616,8.5500,8.5700,8.5616,|1994-08-31,8.5591,8.5500,8.5700,8.5620,|"
    r = parse_sina_fx(fx)
    assert len(r) == 2 and r[0]["date"] == "1994-08-30" and r[1]["last"] == 8.5620, r
    assert r[1]["low"] == 8.5500 and r[1]["high"] == 8.5700, r  # 防止字段序再次颠倒

    fut = ('/*x*/var _CL=([{"date":"2026-11-20","open":83.1,"high":84.0,'
           '"low":80.7,"close":83.6,"volume":275335}]);')
    r = parse_sina_futures(fut)
    assert len(r) == 1 and r[0]["last"] == 83.6 and r[0]["high"] == 84.0, r

    em = json.dumps({"data": {"klines": ["2026-11-20,103.95,103.84,103.96,103.58,0"]}})
    r = parse_em(em)
    # 东财: 开103.95 收103.84 高103.96 低103.58
    assert len(r) == 1 and r[0]["open"] == 103.95 and r[0]["last"] == 103.84 \
        and r[0]["high"] == 103.96 and r[0]["low"] == 103.58, r

    n = normalize_candles(r + r, 1)
    assert len(n) == 1 and n[0]["date"] == "2026-11-20", n

    assert _default_providers("cmusdcny") == ["sina"]
    assert _default_providers("cmcsi300") == ["em"]
    assert "sina" in _default_providers("cmwti")
    assert len(SINA_FX_SYMBOLS) == 12 and len(SINA_FUTURES_SYMBOLS) == 12

    # v2.52：质量闸门接线 —— 字段序颠倒的整批数据自愈后采用，且事件不污染生产日志
    import obs
    _orig_log = obs.LOG_PATH
    _tmp_log = HERE / "_backup_obs_selftest.jsonl"
    obs.LOG_PATH = _tmp_log
    try:
        swapped = [
            {"date": "2026-11-18", "open": 6.68, "high": 6.66, "low": 6.69, "last": 6.67},
            {"date": "2026-11-19", "open": 6.67, "high": 6.66, "low": 6.69, "last": 6.68},
            {"date": "2026-11-20", "open": 6.68, "high": 6.67, "low": 6.70, "last": 6.69},
        ]
        clean, action, rep = apply_quality(swapped, "cmusdcny", "sina")
        assert action == "repaired" and len(clean) == 3, (action, rep)
        assert clean[0]["high"] >= clean[0]["low"] and clean[0]["high"] >= clean[0]["last"]
        ev = obs.read_events(1)
        assert any(e.get("event") == "contract.violation" for e in ev), ev
    finally:
        obs.LOG_PATH = _orig_log
        try:
            if _tmp_log.exists():
                _tmp_log.unlink()
        except Exception:
            pass

    print(f"[backup_kline selftest] PASS — {os.path.basename(__file__)} 解析/路由/归一化/质量闸门自测通过")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    elif "--code" in sys.argv:
        c = sys.argv[sys.argv.index("--code") + 1]
        limit = int(sys.argv[sys.argv.index("--limit") + 1]) if "--limit" in sys.argv else 20
        rows, used = fetch_daily(c, limit=limit, force=True)
        print(f"code={c} provider={used} rows={len(rows)}")
        for x in rows[-3:]:
            print(x)
    else:
        print(__doc__)
