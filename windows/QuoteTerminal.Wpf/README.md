# QuoteTerminal for Windows (C# / WPF, vertical slice v0.1)

This project replaces the earlier PySide6 demo. The target is a 1:1 visual and interaction port of the macOS SwiftUI app. The current code is the first vertical slice: it contains the main window shell and the real data pipeline, not the complete Windows product.

## Implemented

- Custom title bar with a uniform `#38323D` fill, centered title, right-side tool slots, and window buttons.
- 56 pt watchlist header with a `#5D5960` glass-like fill, a yellow **Add Symbol** button, and market status. No refresh timestamp is shown.
- Grouped watchlist: China A-shares, Hong Kong, US, commodities, then others. Each row shows name, symbol, price, and change (red up / green down).
- Context menu shared with the Swift Core command table, including **Open Xueqiu in browser** through the system default browser.
- Keyboard navigation: arrow keys move the watchlist focus and show a large overlay; left/right opens and closes the menu; news supports four-direction navigation and Enter.
- Symbol news in a two-column grid; the whole hint bar toggles collapse/expand with a `#413F43` background.
- Lightweight candlestick canvas rendered with red-up / green-down colors from `bridge.json`.
- Bridge reader for `bridge.json` plus `live.json` patches, with file watching. The Python `fetch_live.py` refresher runs as a managed child process with exponential backoff.

## Technical boundary

- UI: C# / WPF / .NET 8, target `net8.0-windows`.
- `Core/`: pure logic ported from Swift Core (link mapping, menu commands, grouping, navigation).
- Data: the Python refresh bridge is reused, not rewritten. C# only reads `bridge.json` and `live.json`.
- External links: `Process.Start` with `UseShellExecute = true`, always opening the default browser.

## Build and run on Windows

Prerequisites: Windows 10/11, .NET 8 SDK, Python 3 (standard library only).

```powershell
cd windows\QuoteTerminal.Wpf
dotnet build -c Release
dotnet run -c Release
```

Default data directory: `%LOCALAPPDATA%\QuoteTerminal\bridge`. On first run the app copies `bridge.json`, `live.json`, `fetch_live.py`, and `bulk_catalog.json` from the output directory. Overrides:

- `QT_DATA_DIR` — alternate data root.
- `QT_PYTHON` — explicit Python executable, for example an Anaconda `python.exe`.
- `QT_NO_REFRESH=1` — read existing data without starting the Python refresher.

## Verification checklist

1. Title bar and header have no visual step; colors are `#38323D` and `#5D5960`.
2. Watchlist background is `#27212B`; up is `#E05C5C`, down is `#4CAF7D`.
3. Right-clicking `hk00700` shows, in order: MSN, Xueqiu, stockanalysis.com, Copy Symbol, Remove from Watchlist.
4. The Xueqiu action opens `https://xueqiu.com/S/00700` in the default browser.
5. Double-clicking a row opens the main quote page; arrow keys move focus and show the large overlay.
6. Symbol news shows two columns; arrows move focus, Enter opens, and the hint bar toggles collapse.
7. `%LOCALAPPDATA%\QuoteTerminal\logs\refresher.log` records refresher activity, and no child process remains after exit.
8. `%LOCALAPPDATA%\QuoteTerminal\logs\selftest.log` is empty on startup (no Core mapping failures).

## Not ported yet

- Add-symbol search sheet and watchlist add/remove persistence.
- Fundamentals window and `fundamentals.sqlite3`.
- CLI workspace, market news workspace, rankings window, and help sheet.
- Chart period switching, intraday mode, volume/position/indicator subcharts, and keyboard focus on the chart.
- Full four-direction market-news navigation with input-mode exclusion.
- Single-file packaging, icon, signing, and auto-update.

> This project was authored on macOS. XAML/csproj XML parsing, C# brace balance, XAML binding names, and Core URL expectations were checked statically. Final compilation, screenshot comparison, and interaction testing must be performed on Windows.
