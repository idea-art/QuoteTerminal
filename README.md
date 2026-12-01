# QuoteTerminal

A lightweight, native market terminal prototype for macOS, built with SwiftUI and Metal, with a small Python data bridge and an early C#/WPF port for Windows.

QuoteTerminal is an engineering experiment, not a brokerage product. The goal is to verify that a low-memory, GPU-rendered watchlist can be driven entirely by public, no-login market endpoints — without a proprietary client, a private protocol, or a hosted backend.

![App icon](assets/AppIcon.png)

## Highlights

- **Native macOS app** — SwiftUI interface, Metal-rendered candlestick and intraday charts, Combine-based live updates.
- **Three build products** — interactive GUI (`QuoteTermApp`), offline verifier (`QuoteTerminal`), and headless pipeline smoke test (`CoreSmoke`).
- **Public data bridge only** — Python standard library scripts fetch public quote, K-line, and minute data and write a local JSON snapshot. No user login, private API key, or MCP session is required.
- **Fast watchlist workflow** — fuzzy search across Chinese names, pinyin, and symbols; add/remove holdings locally; group by A-shares, Hong Kong, US, and commodities.
- **Keyboard-first navigation** — global hotkeys, four-direction news grids, command history, and Tab completion from the hovered symbol.
- **CLI workspace** — quote, valuation, fundamentals, holders, news, and K-line commands with local caching and source annotations.
- **Windows port in progress** — a C#/WPF vertical slice reuses the Python bridge and mirrors the macOS interaction model.

## Requirements

| Platform | Requirement |
|---|---|
| macOS | macOS 14 or later, Apple Silicon or Intel, Swift 5.9+ toolchain, SQLite 3 |
| Data refresh | Python 3 (standard library only) |
| Windows (optional) | Windows 10/11, .NET 8 SDK, Python 3 |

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

Generated data files (`bridge.json`, `live.json`, `mcp_raw/`, SQLite databases, logs, and caches) are intentionally **not** included in this repository. See [`bridge/README.md`](bridge/README.md) for the bridge contract.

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

`SYM` accepts codes such as `hk00700`, `sh600036`, `usAAPL`, or a Chinese/English name such as `腾讯`, `招行`, `苹果`. Every result line ends with its data source and cache timestamp. In the CLI input, `Tab` inserts the most recently hovered watchlist symbol; empty input becomes `q CODE `.

## Keyboard and pointer shortcuts

| Input | Action |
|---|---|
| `T` | Toggle the CLI workspace |
| `Tab` (CLI) | Complete the hovered symbol into the input line |
| `Esc` | Close the CLI / current overlay or news window |
| `N` | Toggle market news |
| `M` | Toggle the market heatmap |
| `S` | Open fundamentals for the current symbol (falls back to the chart selection) |
| `Space` | Open fundamentals for the highlighted watchlist row; does nothing without a highlight. In the CLI workspace it is always a normal space character |
| `[` / `]` | Focus the watchlist / chart region |
| `=` | Open the add-symbol sheet |
| `↑` / `↓` | Move through watchlist, news, or command history |
| `←` / `→` | Open / close the watchlist context menu |
| `Enter` | Activate the highlighted row or news item |
| Mouse wheel | Zoom the chart |
| Right click | Per-symbol menu, including "Open Xueqiu in browser" |

Hovered symbols are promoted to a large overlay row; keyboard navigation anchors on the hovered row and suppresses hover effects once keyboard control starts.

## Project structure

```text
Package.swift                  SwiftPM manifest with three products
Sources/Core/                  Shared models, bridge decoding, geometry, Metal canvas, CLI engine
Sources/QuoteTerminal/         Headless offline verifier
Sources/CoreSmoke/             Headless live-pipeline smoke test
Sources/QuoteTerminalApp/      SwiftUI app, panels, windows, keyboard navigation
bridge/                        Python-only refresh and normalization scripts
windows/QuoteTerminal.Wpf/     C# / WPF vertical slice (Core.Port + bridge reader)
assets/                        App icon source and generated icon set
docs/                          Architecture notes
```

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

Quotes, K-lines, and minute data come from public Tencent web endpoints (`qt.gtimg.cn`, `web.ifzq.gtimg.cn`). News is read from public finance pages such as MSN; fundamentals fall back to public StockAnalysis, Eastmoney F10, and Nasdaq pages when the local cache is empty. All links open in the system default browser.

This project does not reverse-engineer private client protocols, bypass paywalls, or require user credentials. A public MSN feed uses a front-end key that ships with its own web bundle; no private or user-specific key is involved. It deliberately avoids mini-program interfaces and WeChat authentication. Market data may be delayed; nothing here is investment advice.

## Known limitations

- Data is snapshot-based, not tick-by-tick; public endpoints may be delayed by roughly 15 seconds to one minute.
- The app is a prototype: no code signing for distribution, no auto-update, and no volume/indicator subcharts.
- The Windows WPF port is incomplete and must be compiled and visually verified on Windows.
- Some fundamentals fallbacks depend on third-party page layouts and may change without notice.

## Contributing

Bug reports and small, focused pull requests are welcome. Please run `swift build --disable-sandbox` and `.build/debug/CoreSmoke` before submitting a macOS change, and keep generated bridge data out of commits. See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

Released under the MIT License. See [`LICENSE`](LICENSE).
