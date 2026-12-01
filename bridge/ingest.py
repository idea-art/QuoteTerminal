#!/usr/bin/env python3
"""通用行情摄入器：把 mcp_raw/*.json 里的自选股 MCP 原始响应合并进 payload.json。

设计目标：修复"每加一只新股就要改脚本常量"的结构性缺陷。
工作流（Agent 侧）：
  1. 用 westock-mcp 的 data_quote / data_kline / data_minute 拉取目标代码
  2. 在 bridge/mcp_raw/ 下写 <code>.json，结构见 mcp_raw/hk00668.json：
       { "code": "...",
         "quote":  <data_quote 的 data 字段>,
         "kline":  <data_kline 的 data 字段（含 nodes）>,
         "minute": <data_minute 的 data 字段> }
     任一字段可缺省（`{}`），脚本按存在与否增量合并。
  3. python3 bridge/ingest.py          # 合并进 payload.json
  4. python3 bridge/build_bridge.py    # 重建 bridge.json，App 自动热更新

字段归一化：
  - kline nodes 的 `last` → payload/bridge 的 `close`
  - quote 的 `total_market_cap` → `market_cap`
"""
import json
import sys
from datetime import datetime
from pathlib import Path

from atomic_io import atomic_write_json, read_json
from market_status import compute as compute_market_status

HERE = Path(__file__).parent
RAW_DIR = HERE / "mcp_raw"
# 增量指纹：记录每个 raw 文件的 (mtime_ns, size)。只重新解析变化的文件的 raw，
# 未变化的数据已累积在 payload.json 中，跳过即可，避免每轮重读全部 20 个 raw（5MB）。
INGEST_STATE = HERE / "_ingest_state.json"


def file_fingerprint(path):
    st = path.stat()
    return f"{st.st_mtime_ns}-{st.st_size}"


def kline_nodes_to_bars(nodes):
    bars = []
    for n in nodes:
        bars.append({
            "date": n.get("date", ""),
            "open": float(n.get("open", 0)),
            "close": float(n.get("last", n.get("close", 0))),
            "high": float(n.get("high", 0)),
            "low": float(n.get("low", 0)),
            # Bar.volume 是 Int；指数类 K 线可能返回小数成交量，必须归一化，
            # 否则 JSONDecoder 解码失败会让 App 启动即崩。
            "volume": int(round(float(n.get("volume", 0)))),
        })
    return bars


def normalize_quote(q):
    out = dict(q)
    if "market_cap" not in out and "total_market_cap" in out:
        out["market_cap"] = out["total_market_cap"]
    return out


def _is_batch_file(path):
    try:
        return json.loads(path.read_text(encoding="utf-8")).get("_type") == "quotes"
    except Exception:
        return False


def _merge_one(f, raw, quotes_data, minutes, klines, stats):
    """把单个 raw 文件合并进 payload 的三个分区，返回 (captured, source)。"""
    rec = json.loads(f.read_text(encoding="utf-8"))
    code = rec.get("code") or f.stem
    is_batch_quotes = rec.get("_type") == "quotes"
    captured = rec.get("captured_at")
    source = rec.get("source")

    q = rec.get("quote") or {}
    # 批量快照 {_type:quotes, quote:{code:...}} 与单码 data_quote.data 同形，
    # 统一按 {code: snapshot} 逐条覆盖。
    if q:
        entries = q if (code in q or is_batch_quotes or len(q) > 1) else {code: q}
        for c, snapshot in entries.items():
            quotes_data[c] = normalize_quote(snapshot)
            stats["quotes"] += 1

    if is_batch_quotes:
        return captured, source  # 批量快照文件只含 quote

    m = rec.get("minute") or {}
    if m:
        # data_minute.data 形如 {code: {"data": {"data": [...]}}}；
        # 也兼容直接给单个 {"data": {...}}
        mentry = m[code] if code in m else m
        minutes[code] = mentry
        stats["minutes"] += 1

    k = rec.get("kline") or {}
    nodes = k.get("nodes") if isinstance(k, dict) else None
    if nodes:
        bars = kline_nodes_to_bars(nodes)
        klines[code] = bars
        stats["klines"] += 1
        stats["bars"] += len(bars)
    return captured, source


def main():
    force = "--force" in sys.argv
    payload_path = HERE / "payload.json"
    raw = json.loads(payload_path.read_text(encoding="utf-8"))
    quotes_data = raw.setdefault("quotes", {}).setdefault("data", {})
    minutes = raw.setdefault("minutes", {})
    klines = raw.setdefault("klines", {})

    stats = {"quotes": 0, "minutes": 0, "klines": 0, "bars": 0}
    captured = None
    # 批量快照（_type=quotes）优先级最高，最后处理以覆盖单码文件里的旧价；
    # 文件名以下划线开头默认排前，这里显式把批量文件挪到队尾。
    files = sorted(
        RAW_DIR.glob("*.json"),
        key=lambda p: (1 if _is_batch_file(p) else 0, p.name),
    )

    # ---- 增量筛选：只重新解析指纹变化的文件 ----
    state = read_json(INGEST_STATE, default={}) or {}
    changed = [f for f in files if force or state.get(f.name) != file_fingerprint(f)]
    for f in changed:
        c, s = _merge_one(f, raw, quotes_data, minutes, klines, stats)
        if c:
            captured = c
        if s:
            raw["source"] = s
        state[f.name] = file_fingerprint(f)
    # 清掉已删除 raw 的指纹；保留仍存在文件的记录
    names = {f.name for f in files}
    state = {k: v for k, v in state.items() if k in names}

    # 全局刷新时间：本轮无快照文件变化时沿用 payload 里的旧值（轻量轮不重建 payload）。
    if captured is None:
        captured = raw.get("captured_at") or datetime.now().astimezone().isoformat(timespec="seconds")
    raw["captured_at"] = captured
    raw["market_status"] = compute_market_status()
    atomic_write_json(payload_path, raw)
    atomic_write_json(INGEST_STATE, state)
    print(f"payload updated: +{stats['quotes']} quotes, "
          f"+{stats['minutes']} minute-series, "
          f"+{stats['klines']} kline-series ({stats['bars']} bars) "
          f"from {len(changed)}/{len(files)} changed raw files"
          + (" [FORCE]" if force else ""))


if __name__ == "__main__":
    main()
