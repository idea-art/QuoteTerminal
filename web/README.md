# QuoteTerminal Web

A browser companion to the macOS app. It mirrors the desktop workflow — watchlist, candlestick and intraday charts, market heatmap, symbol news, fundamentals, the CLI workspace, and per-symbol notes — and adds responsive phone layouts. It needs no build step and no third-party packages: static files plus one Python standard-library server that proxies fundamentals pages.

## Run

```bash
cd web
PORT=3000 python3 server.py
# open http://localhost:3000
```

`PORT` defaults to `3000`. The server binds `0.0.0.0`, serves the static files, and exposes a same-origin `/api/*` proxy so the browser never hits third-party fundamentals pages directly:

| Endpoint | Purpose |
|---|---|
| `GET /api/health` | Service status, capability flags, and server time |
| `GET /api/quotes?codes=hk00700,sh600036` | Real-time quotes |
| `GET /api/kline?code=hk00700` | Daily / weekly / monthly bars |
| `GET /api/minute?code=hk00700` | Intraday series |
| `GET /api/news?code=hk00700` | Symbol-related news |
| `GET /api/search?q=格力` | Fuzzy symbol search |
| `GET /api/fundamentals?code=hk00700` | Fundamentals with TSV cache and quote-based fallback |

To put it behind a reverse proxy or a share link, forward `/` and `/api/*` to the same process; the app appends an optional `sharecode` query parameter when the page URL contains one.

## Features

- **Watchlist** — A-shares, Hong Kong, US, and commodities grouped in one sidebar; add any symbol by code or Chinese/English name; right-click (or `→`) for the context menu: view quote, fundamentals, notes, open MSN / Xueqiu / StockAnalysis, copy code, remove.
- **Charts** — candlesticks with MA / RSI(14) / MACD(12,26,9) sub-panes, intraday average-price line, crosshair, wheel zoom and drag pan, plus period and indicator toggles.
- **Keyboard first** — `T` CLI, `M` heatmap, `N` news, `S` fundamentals, `R` refresh, `?` help, `[` / `]` focus watchlist / chart, `↑ ↓` navigation, `Enter` open, `Esc` close; `Space` opens fundamentals for the highlighted watchlist row.
- **Heatmap** — market-cap treemap by market; clicking a tile only inspects the symbol instead of modifying the watchlist.
- **CLI workspace** — the same command set as the macOS app (`q`, `val`, `fa`, `ro`, `roce`, `mc`, `pe`, `hold`, `inst`, `news`, `kline`, `ta`, `watch`, `help`, `log`), accepting codes or Chinese names for symbols outside the watchlist too.
- **Fundamentals** — proxied StockAnalysis statistics page with Chinese field labels, a bundled cache for recently visited symbols, a Tencent-quote fallback for offline symbols, and an A+H mirror fallback for dual-listed companies (e.g. `hk09980` → `sh605499`).
- **Notes** — plain-text notes per symbol, opened from the watchlist context menu or the notebook icon at the top-left of the chart header. Clicking the red close button or pressing `Esc` saves automatically; reopening loads the saved text. Symbols with notes show a highlighted notebook icon after their name in the watchlist. Notes live in this browser's `localStorage` (`qt.web.notes`).
- **Live status** — top-bar badge shows `实时` / `直连` / `延时` / `离线` based on feed freshness and failed polls, with a manual refresh button and a 5-second quote poll.
- **Themes & mobile** — light/dark themes and a compact layout below phone widths; hover overlays are disabled on touch devices.
- **Bilingual UI (中文 / English)** — follows the browser language by default; the top-bar `EN` / `中` button switches menus, labels, help, CLI output, heatmap text, and fundamentals field labels, persisting the choice in `localStorage` (`qt.web.lang`).

## Data and caching

Quotes, K-lines, and minute data come from public Tencent endpoints; fundamentals and news come from public StockAnalysis / Tencent pages. Responses are cached in `.fund_cache/` (ignored by Git) for 12 hours. This is a prototype, not investment advice; quotes may be delayed.

## Files

```text
index.html          Markup and window templates
style.css           Themes, layout, window chrome, mobile rules
seed.js             Baseline watchlist and quotes snapshot
fundamentals.js     Bundled fundamentals fallback cache
links.js            External link mapping (MSN, Xueqiu, StockAnalysis)
app.js              Watchlist, charts, search, context menu, rendering
extra.js            Simulated OS windows, CLI, fundamentals, news, heatmap, notes
mobile.js           Mobile detection helpers
server.py           Static server + /api proxy (Python standard library)
zh_vocab.json       Chinese field-name vocabulary
```
