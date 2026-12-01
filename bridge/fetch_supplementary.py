#!/usr/bin/env python3
"""低频补充数据：① 每根日K的成交额(amount) ② 港股通个股持仓历史(holdings)。

数据源：
- 日K成交额：腾讯 newfqkline（与行情主源同源，稳定）：
  web.ifzq.gtimg.cn/appstock/app/newfqkline/get?param={code},day,,,{limit},qfq
  返回数组 index 8 = 成交额；港/A 单位为「万元」(×10000→元)，美股为「元」。
  已实测腾讯控股 2026-11-20 = 1408999.29 万 = 140.90 亿，与参考图一致。
  （原用东财 push2his，但该域名对本机 IP 会持续限流断连，故改用腾讯源。）
- 港股通持仓：datacenter-web.eastmoney.com/api/data/v1/get，
  reportName=RPT_MUTUAL_STOCK_HOLDRANKS，filter=(SECURITY_CODE="00700")(TRADE_DATE>='...')(RN=1)。
  字段：HOLD_SHARES(持股量,股) / HOLD_SHARES_RATIO(占流通股%) / HOLD_MARKET_CAP(持仓市值,元) / TRADE_DATE。
  已实测腾讯 2026-11-20：持股 10.95 亿股、占比 12.04%、市值 3766.83 亿，与参考图一致。
  接口有数据 ⟺ 该股属于港股通标的；A股/美股/非港股通港股返回空 → holdings 无该 key。

低频：这类数据按日更新，不必随 15s 快照刷新。用 TTL 缓存(默认 6 小时)，
仅在缓存过期或 --force 时请求，避免高频打接口。

写入 payload.json：
- klines[code][i]["amount"] = 当日成交额(元)
- holdings[code] = [{"date","ratio","shares","cap"}, ...]  按日期升序；仅港股通个股存在
"""

import argparse
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

from atomic_io import atomic_write_json

HERE = Path(__file__).resolve().parent
PAYLOAD = HERE / "payload.json"
CACHE = HERE / "_supplementary_cache.json"
TTL = 6 * 3600  # 6 小时

UA = {"User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
      "Referer": "https://quote.eastmoney.com/"}
NEWKLINE_TX = "https://web.ifzq.gtimg.cn/appstock/app/newfqkline/get?param={code},day,,,{limit},qfq"
HOLD_EM = "https://datacenter-web.eastmoney.com/api/data/v1/get"


def http_json(url, timeout=15, retries=3):
    """带重试的 JSON GET。东财对密集请求会瞬时断连（Remote end closed），
    退避 0.4/0.9/1.6s 重试即可恢复。"""
    last = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, headers=UA)
            return json.loads(urllib.request.urlopen(req, timeout=timeout).read().decode("utf-8", "ignore"))
        except Exception as e:
            last = e
            if attempt < retries - 1:
                time.sleep(0.4 + attempt * 0.6)
    raise last


def fetch_amounts(code, limit=2000):
    """用腾讯 newfqkline 抓每日成交额，返回 {date: amount元}。失败返回空 dict。

    字段 index 8 = 成交额；港/A 为万元，美股为元。用 code 前缀判定单位。
    """
    c = code.strip()
    is_us = c.lower().startswith("us")
    # 腾讯 newfqkline 对美股要求大写 ticker（usaapl → usAAPL），否则返回空
    req_code = ("us" + c[2:].upper()) if is_us else c
    try:
        obj = http_json(NEWKLINE_TX.format(code=req_code, limit=limit))
        data = obj.get("data") or {}
        d = (data.get(req_code) or data.get(c) or {})
        rows = d.get("qfqday") or d.get("day") or []
        factor = 1.0 if is_us else 10000.0   # 港/A 万元 → 元；美股已是元
        out = {}
        for r in rows:
            if len(r) < 9:
                continue
            try:
                amt = float(r[8])
                if amt > 0:
                    out[r[0]] = amt * factor
            except (ValueError, TypeError):
                continue
        return out
    except Exception as e:
        print(f"  [warn] 成交额抓取失败 {code}: {e}", file=sys.stderr)
        return {}


def fetch_holding(code):
    """返回该港股标的的港股通持仓序列；非港股通返回空 list。"""
    digits = "".join(ch for ch in code[2:] if ch.isdigit()) if code.lower().startswith("hk") else ""
    if not digits:
        return []
    symbol = digits.zfill(5)
    since = (datetime.now(timezone.utc) - timedelta(days=400)).strftime("%Y-%m-%d")
    filt = f'(SECURITY_CODE="{symbol}")(TRADE_DATE>=\'{since}\')(RN=1)'
    params = {"reportName": "RPT_MUTUAL_STOCK_HOLDRANKS", "columns": "ALL",
              "source": "WEB", "client": "WEB", "filter": filt,
              "pageNumber": 1, "pageSize": 500, "sortColumns": "TRADE_DATE", "sortTypes": "-1"}
    try:
        obj = http_json(HOLD_EM + "?" + urllib.parse.urlencode(params))
        if not obj.get("success"):
            return []
        rows = ((obj.get("result") or {}).get("data") or [])
        out = []
        for r in rows:
            try:
                date = str(r.get("TRADE_DATE", ""))[:10]
                if not date:
                    continue
                out.append({
                    "date": date,
                    "ratio": float(r.get("HOLD_SHARES_RATIO") or 0),   # 占流通股%
                    "shares": float(r.get("HOLD_SHARES") or 0),        # 持股量(股)
                    "cap": float(r.get("HOLD_MARKET_CAP") or 0),       # 持仓市值(元)
                })
            except (ValueError, TypeError):
                continue
        out.sort(key=lambda x: x["date"])
        return out
    except Exception as e:
        print(f"  [warn] 港股通持仓抓取失败 {code}: {e}", file=sys.stderr)
        return []


def main():
    ap = argparse.ArgumentParser(description="抓取成交额与港股通持仓，注入 payload.json")
    ap.add_argument("--force", action="store_true", help="忽略 TTL 缓存强制重抓")
    ap.add_argument("--codes", help="逗号分隔自定义代码（默认取 payload.watchlist）")
    args = ap.parse_args()

    p = json.loads(PAYLOAD.read_text(encoding="utf-8"))
    # payload 无 watchlist 字段，klines 的 keys 即全部标的代码（更可靠）
    codes = ([c.strip() for c in args.codes.split(",")] if args.codes
             else list(p.get("klines", {}).keys()))

    # TTL：缓存里记录 ts 与覆盖的 codes；未过期且 codes 一致则跳过
    cache = {}
    if CACHE.exists():
        try:
            cache = json.loads(CACHE.read_text(encoding="utf-8"))
        except Exception:
            cache = {}
    fresh = (not args.force and cache.get("ts", 0) > time.time() - TTL
             and set(cache.get("codes", [])) == set(codes))

    if fresh:
        # 即使跳过网络，也把缓存里的数据重新应用到 payload（应对 payload 被重建的情况）
        amounts = cache.get("amounts", {})
        holdings = cache.get("holdings", {})
        print(f"补充数据缓存未过期（{int(time.time()-cache['ts'])}s），直接复用")
    else:
        print(f"抓取补充数据：{len(codes)} 标的（成交额 + 港股持仓）...")
        amounts, holdings = {}, {}
        for code in codes:
            time.sleep(0.25)  # 轻微节流，避免东财瞬时断连
            amap = fetch_amounts(code)
            if amap:
                amounts[code] = amap
                print(f"  {code}: 成交额 {len(amap)} 日")
            if code.lower().startswith("hk"):
                h = fetch_holding(code)
                if h:
                    holdings[code] = h
                    last = h[-1]
                    print(f"  {code}: 港股通持仓 {len(h)} 日, 最新 {last['date']} 占比 {last['ratio']}%"
                          f" 持股 {last['shares']/1e8:.2f}亿")
        cache = {"ts": time.time(), "codes": codes, "amounts": amounts, "holdings": holdings}
        atomic_write_json(CACHE, cache, compact=True)

    # 应用到 payload：把 amount merge 进每根 bar（按 date 对齐）
    changed = 0
    for code, bars in p.get("klines", {}).items():
        amap = amounts.get(code, {})
        is_us = code.lower().startswith("us")
        for bar in bars:
            a = amap.get(bar.get("date", ""))
            # 美股 newfqkline 历史不足，用 volume×均价 估算（仅在该 bar 尚无额时），
            # 保证成交额柱仍可读，且不覆盖已写入的精确值。
            if a is None and "amount" not in bar and is_us and bar.get("volume"):
                mid = (float(bar.get("high", 0)) + float(bar.get("low", 0))) / 2
                a = float(bar["volume"]) * mid
            if a is not None and bar.get("amount") != a:
                bar["amount"] = a
                changed += 1
    # holdings 写入 payload（无数据的港股也写空 list，便于 UI 判定"非港股通"）
    p["holdings"] = holdings

    atomic_write_json(PAYLOAD, p)
    print(f"payload 更新：{changed} 根K线补成交额，{len(holdings)} 只港股通持仓写入，"
          f"holdings keys={list(holdings.keys())}")


if __name__ == "__main__":
    main()
