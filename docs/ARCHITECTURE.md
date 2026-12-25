# Architecture

QuoteTerminal separates rendering, pure logic, and I/O so each layer can be tested without a desktop session.

## macOS

```text
QuoteTerminalApp (SwiftUI)
  -> Core (models, geometry, CLI engine, link mapping, navigation)
       -> SQLiteStore / FundamentalsCache
       -> DataStore (bridge.json hot reload)
       -> MetalCanvas (offscreen + MTKView backends)
```

`Sources/Core` contains no SwiftUI imports. This lets `CoreSmoke` exercise decoding, aggregation, geometry, and rendering in a headless process. The app layer owns windows, toolbars, events, and keyboard state machines.

Two AppKit details matter:

1. The custom title bar uses `TitlebarFillView`. Its layer is pinned with `layer.zPosition = -1` and reasserted after workspace changes; otherwise AppKit subview reordering can cover the toolbar icons.
2. Semantic colors such as `Color.primary` are unreliable inside the custom `NSToolbar` fill. Explicit high-contrast icon colors are used instead.

## Data flow

Public endpoints are fetched by `bridge/fetch_live.py` into raw JSON. `ingest.py` normalizes fields (for example `last` to `close`, integer volumes), then `build_bridge.py` writes the snapshot consumed by the app. The app never authenticates and never keeps a long-lived network session.

CLI fundamentals prefer the local StockAnalysis cache populated by the fundamentals window; when missing, they fall back to public Eastmoney or Nasdaq pages. Each result records its source and cache time. Dual-listed A+H symbols whose secondary listing is not indexed by StockAnalysis use `AHMirror`: the Chinese name comes from Tencent quotes, a public symbol search finds the same company on the other listing, and the snapshot keeps the original code while recording `primary` for the page that actually loaded.

K-line adjustment is global state in `bridge/.kline_mode` (`qfq` / `hfq` / `raw`). `kline_mode_tool.py` rebuilds raw K-lines for the chosen mode, `align_kline_mode_to_raw()` in `fetch_live.py` keeps raw files aligned on every rebuild, and `DataStore.invalidateKlineCachesAndNotify()` drops derived caches in the app. US splits are additionally normalized by `apply_split_adjustment` so a split gap cannot survive a source that ignores adjustment.

Notes are plain UTF-8 files in `bridge/notes/<code>.txt` (inside the bundle's `bridge/notes/` for the packaged app), read and written by `StockNotes`. The notes window is a plain `NSTextView` with soft wrapping and padding; closing the window persists the text and posts a notification that refreshes both the chart-title icon and watchlist row icons.

## Web edition

`web/` is a standalone browser client that shares the same interaction model. `app.js` owns the watchlist, chart, and context menu; `extra.js` implements the simulated desktop windows (CLI, fundamentals, news, heatmap, help, notes); `server.py` serves the static files and proxies fundamentals under `/api/*` with a disk cache so the browser never calls third-party pages directly. Notes live in `localStorage` per browser instead of `bridge/notes/`.

## Keyboard model

A local `NSEvent` monitor in `SidebarKeyNav` dispatches keys according to the active context (CLI, market news, rankings, heatmap, or watchlist) and whether an `NSText` field owns focus. Global hotkeys are handled before the pointer-in-sidebar guard; menu arrow keys are handled after it. This avoids stealing characters from the CLI input while still allowing `T`, `N`, and `Esc` to work globally.

## Windows port

`windows/QuoteTerminal.Wpf/Core` ports the pure Swift logic (symbol links, menu command table, grouping, navigation) to C#. `BridgeStore` reads the same `bridge.json` / `live.json` files and watches for changes. `RefreshProcessHost` starts `fetch_live.py --mode full --loop 15` as a child process with bounded restart backoff. The WPF layer is intentionally a thin shell so behavior can be compared against the macOS implementation.
