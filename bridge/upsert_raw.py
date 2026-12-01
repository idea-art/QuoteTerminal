#!/usr/bin/env python3
"""把 data_kline/data_minute 的 MCP 返回直接落盘成 mcp_raw/<code>.json。

配合「增减自选全量刷新」流程：Agent 拉到数据后调用本脚本，自动合并进对应
code 的 raw 文件（保留已有的 quote/kline/minute 其它字段），再由 ingest+build 重建。

用法：
  python3 bridge/upsert_raw.py <code> kline '<data_kline 的 data JSON>'
  python3 bridge/upsert_raw.py <code> minute '<data_minute 的 data JSON>'
  python3 bridge/upsert_raw.py <code> quote  '<data_quote 的 data JSON>'
也可从 stdin 读：把 JSON 通过管道传入，第三个参数写 '-'。
"""
import json
import sys
from pathlib import Path

from atomic_io import atomic_write_json

HERE = Path(__file__).resolve().parent
RAW_DIR = HERE / "mcp_raw"


def main():
    if len(sys.argv) < 4:
        print("用法: upsert_raw.py <code> <quote|kline|minute> '<json|->'")
        sys.exit(2)
    code, field = sys.argv[1].lower(), sys.argv[2].lower()
    if field not in ("quote", "kline", "minute"):
        raise SystemExit(f"未知字段: {field}")
    src = sys.argv[3]
    payload = json.loads(sys.stdin.read() if src == "-" else src)

    path = RAW_DIR / f"{code}.json"
    rec = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {"code": code}
    rec.setdefault("code", code)

    if field == "kline":
        # payload = {"nodes": [...]}
        rec["kline"] = payload
    elif field == "minute":
        # payload = {code: {"data": {"data": [...], "date": "..."}}, ...}
        rec["minute"] = payload
    elif field == "quote":
        # payload = {code: {...}} 或单个快照
        q = payload if code in payload else {code: payload}
        existing = rec.get("quote") or {}
        if isinstance(existing, dict) and any("price" in v for v in existing.values() if isinstance(v, dict)):
            existing.update(q)  # 已经是 {code: snapshot}
            rec["quote"] = existing
        else:
            rec["quote"] = q

    atomic_write_json(path, rec)
    print(f"upsert {code}.{field} → {path.name}")


if __name__ == "__main__":
    main()
