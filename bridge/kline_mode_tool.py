#!/usr/bin/env python3
"""K 线复权档位切换工具（v3.43）。

由 App 右键菜单 / 档位标签调用：
  python3 kline_mode_tool.py --mode hfq --from-mode qfq --codes usaapl,usnvda

职责：
  1. 写全局档位到 .kline_mode（full 轮重建不会覆盖它);
  2. 每个标的按新档取数，优先级：新档缓存 > 东财 fqt > 旧档数据本地换算；
  3. 用新档 nodes **整体覆盖** mcp_raw/{code}.json 的 kline.nodes（不合并旧档，
     否则前复权/除权口径会混在一起）;
  4. 重建 bridge.json + 同步 SQLite。Swift 按 bridge.json 指纹自动 reload。

东财 IP 限流时第 ② 步自动降级到本地换算（基于已知拆股事件表，零网络），
保证切档始终可用——只是精度略逊（不含现金分红，差异通常 <1%）。
幂等：缓存命中时零网络请求。
"""
import argparse
import json
import sys
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import fetch_live as F  # noqa: E402


def _target_codes(argv_codes):
    if argv_codes:
        return [c.strip() for c in argv_codes.split(",") if c.strip()]
    try:
        return sorted(F._bridge_meta()[0].keys())
    except Exception:
        return []


def _rebuild_fast():
    """切档只需重放 ingest + build_bridge；跳过 fetch_supplementary（联网、最长 90s），
    且 payload.json 里已有的成交额/港股通持仓不会丢失。"""
    for script in ("ingest.py", "build_bridge.py"):
        F._run_script(F.HERE / script)


def _write_sqlite_direct(nodes_map, now):
    """防御性直写 SQLite：App 的 K线主读取路径。

    即便并发 full 轮在此之后用旧快照覆盖了 bridge.json，DB 里也已是目标档；
    下一次 full 轮会由 align_kline_mode_to_raw() 自动自愈。
    """
    if F._sqlite is None:
        return False
    try:
        con = F._sqlite.connect()
        try:
            bars = {c: F._nodes_to_bars(n) for c, n in nodes_map.items()}
            F._sqlite.write_klines(con, bars, now)
            con.commit()
        finally:
            con.close()
        return True
    except Exception as e:
        print(f"  ! sqlite 直写失败: {e}", file=sys.stderr)
        return False


def _nodes_from_raw(code):
    """读取当前 mcp_raw 的 kline.nodes（切档前的旧档数据），作为本地换算基准。"""
    try:
        p = F.RAW_DIR / (code + ".json")
        raw = json.loads(p.read_text(encoding="utf-8"))
        return (raw.get("kline") or {}).get("nodes") or []
    except Exception:
        return []


def _resolve_mode(mode, from_mode, code, limit, offline_only=False):
    """取目标档 nodes：缓存 > 东财（仅在线模式） > 本地换算。返回 (nodes, source)。

    offline_only=True 用于 App 主动切档：全局档位会影响全部标的，若逐只联网
    会立刻触发东财 IP 限流；此时只用已有三档缓存与本地拆股换算，未覆盖的标的
    保持原样（passthrough），不写回、不发请求。
    """
    hit = F.load_kline_cache(mode, code)
    if hit is not None:
        return (hit[-limit:] if limit and len(hit) > limit else hit), "cache"

    if not offline_only:
        # 东财按目标档抓取（fetch_kline 内部会写缓存；force 绕过退避）。
        try:
            nodes = F.fetch_kline(code, limit=limit, force=True, mode=mode)
        except Exception as e:
            print(f"  ! 东财抓取 {code}/{mode}: {e}", file=sys.stderr)
            nodes = []
        if nodes and len(nodes) >= 5:
            return nodes, "eastmoney"

    base = _nodes_from_raw(code)
    if not base or len(base) < 5:
        # 该标的本来就没有 K线（如部分 OTC 代码），不是切档失败。
        return [], "no_data"

    # 重复点选当前档位（App 的归一化入口）：数据本来就是该档，直接打标即可。
    if from_mode == mode:
        return base, "passthrough"

    # 兜底：从旧档数据本地换算到目标档，并写入缓存供后续复用。
    converted, changed = F.convert_kline_mode(base, code, from_mode, mode)
    if converted and len(converted) >= 5:
        if not changed:
            return converted, "passthrough"
        F.save_kline_cache(mode, code, converted, source="local_convert")
        return converted, "local_convert"
    return [], "failed"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=list(F.KLINE_MODES))
    ap.add_argument("--from-mode", default=F.get_kline_mode(), choices=list(F.KLINE_MODES))
    ap.add_argument("--codes", default="", help="逗号分隔；缺省=全部有K线标的")
    ap.add_argument("--limit", type=int, default=F.KLINE_LIMIT)
    ap.add_argument("--offline-only", action="store_true",
                    help="只用缓存/本地换算，不联网；全局切档时避免东财限流")
    args = ap.parse_args()

    # from_mode 从文件再读一次兜底（Swift 可能已提前写入新档，此时用显式参数）。
    target = F.set_kline_mode(args.mode)
    codes = _target_codes(args.codes)
    if not codes:
        print("kline_mode: 无目标标的", file=sys.stderr)
        print(json.dumps({"ok": False, "mode": target, "reason": "no_codes"}))
        return 0

    nodes_map, sources, failed = {}, {}, []
    skipped = []      # 本地模型下三档数值一致，只打档位标记
    no_data = []      # 本来就没有 K线，跳过且不打标
    for code in codes:
        nodes, src = _resolve_mode(target, args.from_mode, code, args.limit,
                                   offline_only=args.offline_only)
        if src == "no_data":
            # 无 K线数据的标的：既不失败也不打标，等数据到位后自然对齐。
            no_data.append(code)
            continue
        if src == "passthrough":
            # 无拆股事件且无目标档缓存：本地模型下三档数值一致，只打档位标记。
            skipped.append(code)
            continue
        if nodes and len(nodes) >= 5:
            nodes_map[code] = nodes
            sources[code] = src
            print(f"  · {code} ← {target} ({len(nodes)} 根, {src})")
        else:
            failed.append(code)

    now = datetime.now().astimezone().isoformat(timespec="seconds")
    for code, nodes in nodes_map.items():
        # 整体覆盖 kline.nodes：切档必须替换而非合并，避免不同复权口径混合。
        # kline_mode 标记供 align_kline_mode_to_raw() 判定是否已对齐。
        F.write_raw(code, {"kline": {"nodes": nodes}, "kline_mode": target})
    for code in skipped:
        F.write_raw(code, {"kline_mode": target})
    if nodes_map:
        _rebuild_fast()
        F._sqlite_sync_full()
        db_ok = _write_sqlite_direct(nodes_map, now)
    else:
        db_ok = False

    summary = {"ok": bool(nodes_map), "mode": target,
               "applied": sorted(nodes_map.keys()), "sources": sources,
               "skipped": len(skipped), "no_data": len(no_data),
               "sqlite_direct": db_ok, "failed": failed}
    print("KLINE_MODE_RESULT " + json.dumps(summary, ensure_ascii=False))
    return 0 if nodes_map else 1


if __name__ == "__main__":
    sys.exit(main())
