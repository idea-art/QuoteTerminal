# Bridge contract

The bridge is a local file-based pipeline between public market endpoints and the app. It uses only the Python standard library.

```text
fetch_live.py
  -> mcp_raw/*.json (raw responses; historical directory name)
  -> ingest.py      (normalize fields, validate volumes)
  -> build_bridge.py
  -> bridge.json    (app watches this file and hot-reloads)
  -> live.json      (incremental patch, used by the Windows port)
```

`sync_watchlist.py` computes the effective symbol list from the bridge baseline, locally removed codes, and locally added codes. `fetch_live.py` calls it internally, so the watchlist can be edited in the app without touching scripts.

## Generated files

All runtime data is local and ignored by Git: `bridge.json`, `live.json`, `payload.json`, `mcp_raw/`, `*.sqlite3`, `_*.json`, logs, caches, and PID files. The repository ships only the scripts, `sqlite_schema.json`, and `bulk_catalog.json`.

## Common commands

```bash
python3 bridge/fetch_live.py --mode snapshot          # quotes only
python3 bridge/fetch_live.py --mode full              # quotes + missing K-line/minute data
python3 bridge/fetch_live.py --mode full --loop 15    # daemon-style refresh
python3 bridge/sync_watchlist.py                     # report missing data
python3 bridge/data_quality.py                       # inspect bridge consistency
```

## K-line adjustment modes

`kline_mode_tool.py` switches the global adjustment mode stored in `bridge/.kline_mode`:

```bash
python3 bridge/kline_mode_tool.py --mode hfq --codes usnvda
python3 bridge/kline_mode_tool.py --mode qfq --offline-only
```

Modes map to Eastmoney `fqt` values: `qfq` → 1, `hfq` → 2, `raw` → 0. Per-mode K-line caches live under `bridge/kline_cache/<mode>/`. Every bridge rebuild calls `align_kline_mode_to_raw()` to keep raw K-lines consistent with the active mode, so a concurrent refresh cannot mix modes across layers. `bridge/notes/` holds user notes and `bridge/.kline_mode` holds the active mode; both are local runtime state and ignored by Git.

## Reliability notes

- Raw writes are atomic to avoid readers seeing a partially written file.
- Failures are kept as fingerprints so repeated upstream errors do not create unbounded logs.
- `generation` plus a lock protects the app's snapshot readers from a refresh in progress.
- The refresher is a child process of the app with a bounded restart backoff; `QT_PYTHON` can override the interpreter.
