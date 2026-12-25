# QuoteTerminal

A lightweight, native market terminal prototype for macOS, built with SwiftUI and Metal, with a small Python data bridge, an early C#/WPF port for Windows, and a browser companion under [`web/`](web/README.md).

QuoteTerminal is an engineering experiment, not a brokerage product. The goal is to verify that a low-memory, GPU-rendered watchlist can be driven entirely by public, no-login market endpoints — without a proprietary client, a private protocol, or a hosted backend.

**Current public release: v1.1 (2026-12-25).** See [`CHANGELOG.md`](CHANGELOG.md).

## Download (macOS)

Grab the prebuilt disk image from the [v1.1 release](https://github.com/idea-art/QuoteTerminal/releases/tag/v1.1):

**[QuoteTerminal-1.1.0-arm64.dmg](https://github.com/idea-art/QuoteTerminal/releases/download/v1.1/QuoteTerminal-1.1.0-arm64.dmg)** (19 MB, Apple Silicon, macOS 14+)

1. Open the DMG and drag **QuoteTerminal** into **Applications**.
2. First launch: right-click **QuoteTerminal** in Applications → **Open** → confirm **Open** again. The build is ad-hoc signed (not notarized), so Gatekeeper asks for this one-time confirmation; if macOS still blocks it, allow it under **System Settings → Privacy & Security → Open Anyway**, or run `xattr -dr com.apple.quarantine /Applications/QuoteTerminal.app`.
3. The refresh bridge needs Python 3 on the Mac (`/opt/anaconda3/bin/python3` or `/usr/local/bin/python3`, e.g. the python.org installer). All data bridge scripts are bundled inside the app; no separate checkout is required.

The DMG bundles a warm market baseline (quotes, K-lines, news caches) and contains no personal notes or local settings. Builds are reproducible from a compiled bundle with [`scripts/package_dmg.sh`](scripts/package_dmg.sh).

![App icon](assets/AppIcon.png)

## Highlights

- **Native macOS app** — SwiftUI interface, Metal-rendered candlestick and intraday charts, Combine-based live updates.
- **Three build products** — interactive GUI (`QuoteTermApp`), offline verifier (`QuoteTerminal`), and headless pipeline smoke test (`CoreSmoke`).
- **Browser companion** — the [`web/`](web/README.md) edition mirrors the watchlist, charts, heatmap, news, fundamentals, CLI workspace, and notes with a phone-friendly layout and a zero-dependency Python proxy server.
- **Public data bridge only** — Python standard library scripts fetch public quote, K-line, and minute data and write a local JSON snapshot. No user login, private API key, or MCP session is required.
- **Fast watchlist workflow** — fuzzy search across Chinese names, pinyin, and symbols; add/remove holdings locally; group by A-shares, Hong Kong, US, and commodities.
- **Per-symbol notes** — plain-text notes per symbol from the watchlist context menu or the notebook icon beside the chart title; closing the window saves automatically, and symbols with notes show a highlighted notebook icon in the watchlist.
- **XML watchlist backup** — **File → Export Watchlist…** (⇧⌘E) writes the full watchlist to a standard UTF-8 XML document (`QuoteTerminal version`, `exportedAt`, `<Watchlist count>` with `<Stock><Code>/<Name>/<Market>`); **File → Import Watchlist…** (⇧⌘I) reads it back with a choice of merge or replace, deduplicating by code and preserving canonical index casing.
- **Chinese / English bilingual UI** — both the native app and the browser edition follow the system / browser language by default and offer an in-app switch (**File → Language → Follow System / 简体中文 / English** on macOS; the `EN` / `中` top-bar button on the web). Menus, window labels, tooltips, CLI help, and fundamentals field labels switch immediately; market data and company names stay in their source language.
- **Adjustable K-lines** — switch globally between forward-adjusted (`qfq`), backward-adjusted (`hfq`), and unadjusted (`raw`) candles; US splits are adjusted automatically, and every bridge rebuild self-heals the active mode.
- **A+H fundamentals mirror** — fundamentals for dual-listed A+H companies (for example `hk09980`) fall back to the primary listing's StockAnalysis page when the secondary listing is not indexed.
- **Keyboard-first navigation** — global hotkeys, four-direction news grids, command history, and Tab completion from the hovered symbol.
- **CLI workspace** — quote, valuation, fundamentals, holders, news, and K-line commands with local caching and source annotations; accepts codes or Chinese names for symbols outside the watchlist too.
- **Windows port in progress** — a C#/WPF vertical slice reuses the Python bridge and mirrors the macOS interaction model.

## Requirements

| Platform | Requirement |
|---|---|
| macOS | macOS 14 or later, Apple Silicon or Intel, Swift 5.9+ toolchain, SQLite 3. Prebuilt DMG: Apple Silicon (arm64) |
| Data refresh | Python 3 (standard library only) |
| Windows (optional) | Windows 10/11, .NET 8 SDK, Python 3 |
| Web (optional) | Any modern browser, Python 3 |

No Homebrew, Conda, or third-party Python packages are required.

## Build and run

From the repository root:

```bash
# SwiftPM's manifest sandbox must be disabled in this environment
swift build --disable-sandbox

# 1. Offline verifier: seed data consistency + Metal PNG rendering + footprint probe
.build/debug/QuoteTerminal

# 2. Headless check of the live bridge -> geometry -> GPU pipeline
.build/debug/CoreSmoke

# 3. Interactive app (requires a desktop session)
open .build/debug/QuoteTermApp
# or run in the foreground:
# .build/debug/QuoteTermApp
```

If the app cannot be brought to the foreground from an automated session, rely on `CoreSmoke` for pipeline verification.

## Live data bridge

`bridge/fetch_live.py` calls public Tencent quote endpoints and writes raw responses into `bridge/mcp_raw/`. `ingest.py` normalizes them, and `build_bridge.py` produces `bridge/bridge.json`. The app watches that file and hot-reloads.

```bash
# Refresh all quotes once (~0.6 s in local tests)
python3 bridge/fetch_live.py --mode snapshot

# Refresh quotes plus missing K-line / minute data for newly added symbols
python3 bridge/fetch_live.py --mode full

# Run continuously: full backfill, then a quote snapshot every 15 seconds
python3 bridge/fetch_live.py --mode full --loop 15
```

The effective watchlist is computed by `bridge/sync_watchlist.py` using the same rule as the app (baseline minus removed codes plus added codes), so adding or removing a symbol never requires editing a script.

Generated data files (`bridge.json`, `live.json`, `mcp_raw/`, SQLite databases, logs, and caches) are intentionally **not** included in this repository, and neither are local notes (`bridge/notes/`), the active K-line adjustment mode (`bridge/.kline_mode`), or per-mode K-line caches (`bridge/kline_cache/`). See [`bridge/README.md`](bridge/README.md) for the bridge contract.

## CLI workspace

Press `T` (or click the CLI toolbar item) to switch to the command workspace. Commands are case-insensitive; arguments starting with `--` are options.

| Command | Purpose |
|---|---|
| `q SYM` | Latest quote: price, change, volume, turnover, PE, market cap |
| `val SYM` | Valuation: PE / PB / market cap / PS / EV |
| `fa SYM` | Fundamentals Summary: valuation, ROE / ROCE, margins, dividend, ratings |
| `ro SYM` | ROE, cache first, then free financial statements |
| `roce SYM` | ROCE, computed from free statements when the cache is empty |
| `mc SYM` | Market capitalization |
| `pe SYM [--ttm \| --static]` | P/E ratio |
| `hold SYM [--top]` | Shareholder structure; `--top` limits to top ten holders |
| `inst SYM` | Institutional holding changes |
| `news SYM` | Symbol-related news |
| `kline SYM [--period day --limit 120]` | Candlestick data |
| `ta SYM` | Technical indicators: MA / MACD / KDJ / RSI |
| `watch` | Watchlist overview |
| `help` / `clear` | Help / clear screen |
| `log` | Recent refresh errors and warnings |

`SYM` accepts codes such as `hk00700`, `sh600036`, `usAAPL`, or a Chinese/English name such as `腾讯`, `招行`, `苹果` — including symbols that are not in the watchlist (resolved through a public symbol-search lookup and then cached). Every result line ends with its data source and cache timestamp. In the CLI input, `Tab` inserts the most recently hovered watchlist symbol; empty input becomes `q CODE `.

## Per-symbol notes

Right-click any watchlist row and choose **Notes**, or click the notebook icon at the top-left of the chart title. The notes window is a plain-text editor; closing it (red close button, `Cmd+W`, or `Esc`) saves automatically, and reopening loads the saved text. Clearing the text removes the note. Rows without a note have an outline icon; rows with a note show a highlighted icon (accent color with a dot) after the symbol name.

Notes are plain UTF-8 files under `bridge/notes/<code>.txt` (inside the app bundle's `Contents/Resources/bridge/notes/` for the packaged app), so they can be read or backed up with any text editor. The Web edition stores notes per browser in `localStorage` instead.

## Keyboard and pointer shortcuts

| Input | Action |
|---|---|
| `T` | Toggle the CLI workspace |
| `Tab` (CLI) | Complete the hovered symbol into the input line |
| `Esc` | Close the CLI / current overlay or news window |
| `N` | Toggle market news |
| `M` | Toggle the market heatmap |
| `S` | Open fundamentals for the current symbol (falls back to the chart selection) |
| `R` | Refresh quotes (same effect as the toolbar refresh button) |
| `Space` | Open fundamentals for the highlighted watchlist row; does nothing without a highlight. In the CLI workspace it is always a normal space character |
| `[` / `]` | Focus the watchlist / chart region |
| `=` | Open the add-symbol sheet |
| `↑` / `↓` | Move through watchlist, news, or command history |
| `←` / `→` | Open / close the watchlist context menu |
| `Enter` | Activate the highlighted row or news item |
| Mouse wheel | Zoom the chart |
| Right click | Per-symbol menu: view quote, fundamentals, notes, open MSN / Xueqiu / StockAnalysis, copy code, remove |

Hovered symbols are promoted to a large overlay row; keyboard navigation anchors on the hovered row and suppresses hover effects once keyboard control starts.

## Project structure

```text
Package.swift                  SwiftPM manifest with three products
Sources/Core/                  Shared models, bridge decoding, geometry, Metal canvas, CLI engine,
                               K-line adjust modes, A+H mirror lookup, note storage
Sources/QuoteTerminal/         Headless offline verifier
Sources/CoreSmoke/             Headless live-pipeline smoke test
Sources/QuoteTerminalApp/      SwiftUI app, panels, windows, keyboard navigation, notes window
bridge/                        Python-only refresh and normalization scripts
web/                           Browser edition (static front end + Python proxy server)
windows/QuoteTerminal.Wpf/     C# / WPF vertical slice (Core.Port + bridge reader)
assets/                        App icon source and generated icon set
docs/                          Architecture notes
```

## Web edition

`web/` contains a browser companion that mirrors the desktop workflow: grouped watchlist, candlesticks with MA / RSI / MACD panes, intraday chart, heatmap, news reader, fundamentals window, CLI workspace, per-symbol notes, light/dark themes, and a responsive phone layout. It needs no build step:

```bash
cd web
PORT=3000 python3 server.py
# open http://localhost:3000
```

The Python server hosts the static files and proxies fundamentals requests under `/api/*`; quotes, K-lines, minute data, and news are fetched by the browser from the same public endpoints. See [`web/README.md`](web/README.md) for the API surface and storage details.

## Windows status

The WPF project is a **vertical slice**, not a complete port. It currently includes a custom title bar, grouped watchlist, context menu with Xueqiu links, a lightweight candlestick canvas, two-column symbol news, bridge file watching, and a managed Python refresh process. The add-symbol sheet, fundamentals window, CLI workspace, market news workspace, rankings, chart period switching, packaging, and signing are still missing.

Build on Windows:

```powershell
cd windows\QuoteTerminal.Wpf
dotnet build -c Release
dotnet run -c Release
```

Useful environment variables: `QT_DATA_DIR` for an alternate data directory, `QT_PYTHON` for a specific Python executable, and `QT_NO_REFRESH=1` to read existing data without starting the refresher. See [`windows/QuoteTerminal.Wpf/README.md`](windows/QuoteTerminal.Wpf/README.md) for the full verification checklist.

## Data sources and compliance

Quotes, K-lines, and minute data come from public Tencent web endpoints (`qt.gtimg.cn`, `web.ifzq.gtimg.cn`) and, for full-history adjusted K-lines and intraday fallbacks, Eastmoney public endpoints (`push2his.eastmoney.com` / `trends2`). News is read from public finance pages such as MSN; fundamentals fall back to public StockAnalysis, Eastmoney F10, and Nasdaq pages when the local cache is empty, and dual-listed A+H symbols fall back to the primary listing's StockAnalysis page. All links open in the system default browser.

This project does not reverse-engineer private client protocols, bypass paywalls, or require user credentials. A public MSN feed uses a front-end key that ships with its own web bundle; no private or user-specific key is involved. It deliberately avoids mini-program interfaces and WeChat authentication. Market data may be delayed; nothing here is investment advice.

## Known limitations

- Data is snapshot-based, not tick-by-tick; public endpoints may be delayed by roughly 15 seconds to one minute.
- The macOS app is a prototype: no code signing for distribution, no auto-update, and no volume/indicator subcharts on the native chart.
- Web notes are stored per browser (`localStorage`), so they do not sync across devices or browsers.
- The Windows WPF port is incomplete and must be compiled and visually verified on Windows.
- Some fundamentals fallbacks depend on third-party page layouts and may change without notice.

## Contributing

Bug reports and small, focused pull requests are welcome. Please run `swift build --disable-sandbox` and `.build/debug/CoreSmoke` before submitting a macOS change, and keep generated bridge data out of commits. See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

Released under the MIT License. See [`LICENSE`](LICENSE).
