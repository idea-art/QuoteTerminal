#!/usr/bin/env python3
"""Build bridge.json from payloads captured via 腾讯自选股 MCP (westock-mcp).

Usage: WorkBuddy agent calls MCP tools (data_quote / data_minute / data_kline),
writes the raw responses into bridge/payload.json, then runs this script.
The SwiftUI App watches bridge.json and reloads on change → near-real-time feed.
This keeps the data source inside the user's authorized 自选股 channel.
"""
import json
from datetime import datetime
from pathlib import Path

from atomic_io import atomic_write_json, read_json

HERE = Path(__file__).parent

raw = json.loads((HERE / "payload.json").read_text(encoding="utf-8"))

quotes_in = raw["quotes"]["data"]
minutes_in = raw["minutes"]

# ---- quotes: pick the fields the app needs ----
quotes = {}
for code, q in quotes_in.items():
    quotes[code] = {
        "name": q.get("name", ""),
        "price": q.get("price", 0),
        "prev_close": q.get("prev_close", 0),
        "open": q.get("open", 0),
        "high": q.get("high", 0),
        "low": q.get("low", 0),
        "volume": q.get("volume", 0),
        "amount": q.get("amount", 0),
        "change": q.get("change", 0),
        "change_percent": q.get("change_percent", 0),
        "turnover_rate": q.get("turnover_rate", 0),
        "pe_ratio": q.get("pe_ratio", 0),
        "pb_ratio": q.get("pb_ratio", 0),
        "market_cap": q.get("market_cap", 0),
        "time": q.get("time", ""),
    }

# ---- minutes: "HHMM price cumVol cumAmt" -> structured ----
minutes = {}
for code, payload in minutes_in.items():
    rows = payload.get("data", {}).get("data", [])
    pts = []
    for line in rows:
        parts = line.split()
        if len(parts) < 4:
            continue
        pts.append({
            "t": parts[0],
            "p": float(parts[1]),
            "cv": float(parts[2]),
            "ca": float(parts[3]),
        })
    minutes[code] = pts

# ---- klines: prefer payload (injected via ingest_live.py for added stocks), ----
# ---- then fall back to offline seed for codes without fresh history.        ----
# seed.json 解析优先级：
#   1) bridge/seed.json —— 自包含部署版（脚本随 App bundle 一起打包，无项目源码树）
#   2) <root>/Sources/Core/Resources/seed.json —— 开发态（脚本在项目 bridge/ 下）
# 这样打包后的独立 App 不依赖任何项目源码目录即可重建 bridge。
_seed_local = HERE / "seed.json"
_seed_src = HERE.parent / "Sources/Core/Resources/seed.json"
_seed_path = _seed_local if _seed_local.exists() else _seed_src
seed = json.loads(_seed_path.read_text(encoding="utf-8"))
klines = dict(seed["klines"])                 # baseline history
klines.update(raw.get("klines", {}))          # live/injected history overrides

# Make sure every self-selected code has at least one data slot so the App can
# render something even before a fresh quote arrives; missing ones are simply
# absent and the App's synthetic-quote fallback handles them.
missing = [w["code"] for w in seed["watchlist"] if w["code"] not in klines]
if missing:
    print(f"note: {len(missing)} codes have no K-line yet: {', '.join(missing)}")

# ---- news: 复用 fetch_live.py 的 TTL 缓存（5 分钟），并入同一次写出 ----
# 缓存结构 {"ts": ..., "news": {code: [...]}}；缺失/损坏时退化为空，保持旧 bridge 兼容。
cache = read_json(HERE / "_news_cache.json", default={}) or {}
all_news = cache.get("news") or {}
# 只保留当前有快照的标的：与被删除的旧 inject_news 行为一致，bridge 更精简。
news = {c: all_news[c] for c in quotes if c in all_news}

bridge = {
    "schema": 1,
    "source": raw.get("source", "腾讯自选股 MCP (westock-mcp)"),
    "captured_at": raw.get("captured_at", datetime.now().isoformat(timespec="seconds")),
    "market_status": raw.get("market_status", "unknown"),
    "watchlist": seed["watchlist"],
    "quotes": quotes,
    "minutes": minutes,
    "klines": klines,
    "news": news,
    "holdings": raw.get("holdings", {}),   # 港股通(南向)个股持仓历史，仅港股通标的有值
}

out = HERE / "bridge.json"
# 紧凑 JSON + 原子替换：体积约降 44%，且 App 永不读到半写文件。
atomic_write_json(out, bridge, compact=True)
print(
    f"wrote {out} ({out.stat().st_size} bytes): "
    f"{len(quotes)} quotes, {len(minutes)} minute-series "
    f"({sum(len(v) for v in minutes.values())} points), {len(klines)} kline-series, "
    f"{len(news)} news-feeds ({sum(len(v) for v in news.values())} items)"
)

# ---- 轻量补丁基线 ----
# 双通道设计：App 每 15s 读取 live.json（约 130KB）做增量 patch，不清 K线缓存；
# bridge.json（含 2.77MB klines）只在结构变化时才全量重建。
# full 轮在此同步写出一致的基线，后续 live 轮由 fetch_live.py 的 write_live_patch 增量更新。
live = {
    "captured_at": bridge["captured_at"],
    "source": bridge["source"],
    "market_status": bridge["market_status"],
    "quotes": quotes,
    "minutes": minutes,
    "news": news,
}
live_out = HERE / "live.json"
atomic_write_json(live_out, live, compact=True)
print(f"wrote {live_out} ({live_out.stat().st_size} bytes): live-patch baseline")
