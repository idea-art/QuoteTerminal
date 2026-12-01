#!/usr/bin/env python3
"""会话内按需刷新：把 Agent 从自选股 MCP 拉到的快照落地并重建 bridge。

用法（两步）：
  1) 把 data_quote 返回的 `data` 对象（{code: {...}}）存成任意 JSON 文件，
     或直接把本脚本当模块调用 apply(snapshot_dict)。
  2) 命令行：python3 bridge/refresh_quotes.py <snapshot.json> [captured_at_iso]

脚本会：
  - 校验快照结构（每个 code 必须有 price）
  - 以真实拉取时刻（参数或当前 GMT+8）写 `_latest_quotes.json`（_type=quotes）
  - 调用 ingest.py + build_bridge.py 重建 bridge.json
  - App 的 DispatchSource 监视 bridge.json，自动热更新（无需重启）
"""
import json
import subprocess
import sys
from datetime import datetime, timezone, timedelta
from pathlib import Path

from atomic_io import atomic_write_json

HERE = Path(__file__).resolve().parent
RAW = HERE / "mcp_raw" / "_latest_quotes.json"
FIELDS = ("code", "name", "price", "prev_close", "open", "high", "low", "volume",
          "amount", "change", "change_percent", "turnover_rate", "pe_ratio",
          "pb_ratio", "market_cap", "time")


def now_iso():
    return datetime.now(timezone(timedelta(hours=8))).isoformat(timespec="seconds")


def apply(snapshot: dict, captured_at: str | None = None) -> dict:
    if not isinstance(snapshot, dict) or not snapshot:
        raise ValueError("快照为空或不是 dict")
    clean = {}
    for code, q in snapshot.items():
        if not isinstance(q, dict) or "price" not in q:
            raise ValueError(f"{code} 缺少 price")
        row = {k: q[k] for k in FIELDS if k in q}
        row.setdefault("code", code)
        row.setdefault("name", code)
        clean[code] = row
    rec = {"_type": "quotes", "captured_at": captured_at or now_iso(), "quote": clean}
    atomic_write_json(RAW, rec)
    subprocess.run([sys.executable, str(HERE / "ingest.py")], check=True)
    subprocess.run([sys.executable, str(HERE / "build_bridge.py")], check=True)
    return rec


def main():
    if len(sys.argv) < 2:
        print("用法: python3 bridge/refresh_quotes.py <snapshot.json> [captured_at_iso]")
        sys.exit(2)
    snap = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    if "data" in snap and isinstance(snap["data"], dict):
        snap = snap["data"]  # 兼容 data_quote 的完整返回
    captured = sys.argv[2] if len(sys.argv) > 2 else None
    rec = apply(snap, captured)
    print(f"已刷新 {len(rec['quote'])} 只行情 @ {rec['captured_at']}")
    print("bridge.json 已重建，App 自动热更新")


if __name__ == "__main__":
    main()
