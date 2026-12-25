# Changelog

This file summarizes user-visible milestones. The full development log remains in the local working notes and is intentionally not published.

## v1.1 — 2026-12-25

Public release 1.1 (internal builds v3.41–v3.50) plus the optional browser edition.

### macOS download (DMG)

- Published `QuoteTerminal-1.1.0-arm64.dmg` on the v1.1 GitHub release: a drag-to-Applications disk image built from the compiled app bundle, containing the warm market baseline, bundled bridge scripts, an Applications shortcut, and Chinese install notes. Personal notes, logs, and SQLite runtime state are excluded.
- Added `scripts/package_dmg.sh` and a release-assets workflow so future builds can regenerate and attach the DMG automatically.
- `fetch_live.py` now bootstraps a minimal `bridge.json` / `live.json` / `payload.json` from the bundled `seed.json` when a clean install has no runtime data, so the refresh bridge starts even without a prewarmed baseline.

### Browser edition (`web/`)

- Added a static browser app backed by a zero-dependency Python server: grouped watchlist with hover and focus overlays, candlestick chart with MA / RSI(14) / MACD(12,26,9) panes, intraday average-price chart, market heatmap, news reader, fundamentals window, CLI workspace, per-symbol notes, light/dark themes, and responsive phone layouts.
- The server hosts the static files and proxies fundamentals under `/api/*` with a 12-hour cache, a bundled fallback cache, and a Tencent quote fallback for symbols that cannot be fetched directly; an A+H mirror resolves dual-listed symbols to the page that exists.
- Notes open from the watchlist context menu or the notebook icon beside the chart title, save when the window closes, and show a highlighted icon after the symbol name. The editor has padding on all sides and soft-wraps long text.
- Live status badge reports `实时` / `直连` / `延时` / `离线`, the quote poll runs every 5 seconds, and a refresh button forces an immediate reload.

### macOS app

- **v3.41** — Capped the minute-data retry backoff at 5 minutes (down from 30), so symbols throttled by Eastmoney recover quickly instead of staying on stale intraday data.
- **v3.42** — Added US split adjustment: Eastmoney `push2his` with `fqt=1` becomes the primary source for full-history forward-adjusted K-lines, Tencent stays as fallback, and split markers normalize any series that still shows a split gap (for example NVDA's 10:1 split in June 2024).
- **v3.43–v3.44** — Added a global K-line adjustment mode (`qfq` forward, `hfq` backward, `raw` unadjusted) driven by `bridge/kline_mode_tool.py` and `KlineAdjustMode`, with per-mode K-line caching. CLI symbol arguments now resolve Chinese names and aliases for symbols outside the watchlist through public search, then re-bind the resolved code to existing commands. Heatmap clicks always open an MSN Finance page with bounded retries and a disk cache instead of falling back to Tencent pages.
- **v3.45** — Made adjustment switching effective across every layer: bridge rebuilds align raw K-lines to the active mode (self-healing), the adjustment tool covers all symbols and SQLite, and the app invalidates derived K-line caches when the mode changes. Added US heatmap deduplication so multiple share classes of one company (Alphabet, Berkshire, etc.) collapse into a single tile at the company's market cap instead of being counted several times.
- **v3.46** — Fixed corrupted NetEase quotes caused by recording an opening-auction virtual price with zero OHLC; snapshots with zero open/high/low and a price away from the previous close now fall back to the previous close. K-line gap detection now inspects SQLite, raw, and bridge data together so intraday synthesis cannot hide a stale source.
- **v3.47** — Added the `R` shortcut to refresh quotes, equivalent to the toolbar refresh button; `r` stays a normal character in text inputs and `Cmd+R` is left alone.
- **v3.48** — Fixed stale quotes for Hong Kong letter indices such as `hkHSCEI` (Hang Seng China Enterprises Index): Tencent treats these codes case-sensitively, so canonical casing is restored and quote results are keyed back to the app's original case.
- **A+H fundamentals mirror** — Fundamentals for dual-listed A+H companies (for example `hk09980`) now fall back to the primary listing's StockAnalysis statistics page by reading the Chinese name from Tencent quotes and matching the same company across listings. Snapshots keep the original code and record the primary code; the fundamentals window and "view page" links open the page that actually exists.
- **v3.49–v3.50** — Added per-symbol plain-text notes: open from the watchlist context menu (**Notes**) or the notebook icon at the top-left of the chart title, auto-save on window close, reload on reopen, and delete when emptied. The editor wraps long text with padding on all sides. Watchlist rows with a note show a highlighted notebook icon after the name, including in the hover overlay.
- Updated `CoreSmoke` and `test_data_resilience.py` assertions for the new menu items, adjustment modes, gap detection, auction filter, and index casing.
- **File menu XML watchlist backup** — Added **导出自选股…** (⇧⌘E) and **导入自选股…** (⇧⌘I) to the macOS File menu. Export writes the entire watchlist as a standard UTF-8 XML 1.0 document with proper entity escaping; import parses via `XMLParser` (no external entities), accepts both element and attribute variants, and offers merge/replace with code deduplication and canonical baseline casing (e.g. `hkHSCEI`). `BridgeStore.importWatchlist` applies changes in one batch and emits a single refresh signal.
- **Chinese / English bilingual support (macOS + Web)** — Added `Core/Localization.swift` with `zh-Hans.lproj` / `en.lproj` string tables (270 entries), `CFBundleLocalizations` in `Info.plist`, localized app display name, and **File → Language** (Follow System / 简体中文 / English) with immediate live refresh of menus, titles, toolbar, help, dialogs, and CLI text; preference persisted as `QuoteTerminal.appLanguage`. The web edition gained `web/i18n.js` with a matching dictionary (~400 entries including fundamentals field labels), browser-language detection, a top-bar `EN` / `中` toggle stored in `localStorage` (`qt.web.lang`), English number compact units (T/B/M/K), and a dynamic DOM observer so cached fundamentals labels also switch. Market quotes and company names stay in their source language. Rebuilt the v1.1.0 DMG with this build.

## v3.40 — 2026-12-02

- Fixed the intraday (time-sharing) chart showing stale, partial data and a time axis that did not match the current session.
- Data layer: the Tencent intraday endpoint started returning HTTP 501 from its own WAF, leaving series frozen at the first ~10 minutes of trading. The bridge now falls back to East Money's `trends2` endpoint, rotating across three hosts when one is throttled, and converts its per-minute volume/amount into the same cumulative format used by the primary source. A-share, Hong Kong and US symbols all recover full same-day series.
- Chart layer: volume units differ by market — A-share cumulative volume is in lots (100 shares) while Hong Kong/US is in shares. The old average-price calculation omitted this factor, inflating A-share averages 100x and flattening the price line. All average-price paths now use a per-market `volumeUnit`.
- The X axis now maps points to real trading time (A-share 240 minutes, Hong Kong 330, US overnight 390) with fixed time labels, instead of spreading however many points happen to exist across the full width. Lunch breaks are no longer compressed, partial sessions leave correct right-side whitespace, and the crosshair looks up the nearest point by time.
- Verified with a new CoreSmoke assertion covering time mapping, tick marks, and both market volume units; end-to-end screenshot confirms Hong Kong labels `09:30 / 11:30 / 12:00|13:00 / 14:00 / 16:00` and a price line ending at the current time with correct whitespace.

## v3.39 — 2026-12-01

- Fixed an issue where a symbol added through CLI lookup and then explicitly added to the watchlist stayed invisible in the sidebar. Such codes were registered in the CLI hidden-cache set, and `addWatch` only cleared the removal set, so the watchlist filter kept excluding them.
- Explicitly adding a symbol now also removes it from the hidden-cache set and backfills its display name, so it appears immediately in the correct market group. This was not a watchlist size limit.

## v3.38 — 2026-12-01

- Removed the persistent accent background on the chart-selected watchlist row. On launch the selected symbol no longer appears highlighted; only mouse hover or keyboard focus produces a highlight, so a single row is highlighted at a time.
- The selected symbol still drives the chart and keeps its emphasized row name.

## v3.37 — 2026-12-01

- Fixed doubled title text in the title bar. A redundant custom-drawn title label was layered on top of the native toolbar title; it has been removed, leaving the native `NSToolbarTitleView` as the single title source.

## v3.36 — 2026-12-01

- Replaced the `F10` shortcut for the watchlist context-menu **Fundamentals** action with `Space`, resolving a key conflict.
- In the CLI workspace, `Space` is always passed through as an ordinary character and never opens the fundamentals window. Other text inputs (for example the add-symbol search field) also keep normal space input; when no row is highlighted, `Space` is passed through as well.
- The context-menu item now displays `(Space)`, and the in-app help sheet documents the CLI exception.

## v3.35 — 2026-12-01

- Added `F10` as a shortcut for the watchlist context-menu **Fundamentals** action. It uses only the currently highlighted row (keyboard focus or hover overlay) and does nothing when no row is highlighted; unlike `S`, it does not fall back to the chart selection.
- The context-menu item now displays `(F10)`, and the in-app help sheet lists the shortcut.
- `CoreSmoke` checks that the Fundamentals menu item advertises the shortcut.

## v3.34 — 2026-11-30

- Fixed toolbar icons disappearing after switching between chart, CLI, and news workspaces. The title bar fill is now pinned below toolbar views with `layer.zPosition` and reasserted after AppKit reorders subviews.
- Confirmed icon visibility across repeated workspace switches with pixel-level checks.

## v3.33 — 2026-11-30

- Replaced semantic toolbar icon colors with explicit high-contrast colors for the custom dark title bar.
- Added the CLI `Tab` completion shortcut to the in-app help sheet.

## v3.32 — 2026-11-30

- Hovering a watchlist row stages a CLI-valid symbol.
- `Tab` in the CLI input completes the hovered symbol, replacing an existing symbol argument while preserving options such as `--limit`.

## v3.31 — 2026-11-27

- Added **Open Xueqiu in browser** to the watchlist context menu, with URL mapping for A-shares, Hong Kong, US symbols, ETFs, and indices.

## v3.14–v3.30 — 2026-11-26/27

- Matched symbol-news keyboard and pointer interaction to market news, including four-direction grid navigation and input-mode exclusion.
- Fixed stale quote refreshes caused by Chinese display names entering the symbol channel.
- Repaired daily K-line gaps with missing-bar detection and short-history merging.
- Hardened the data layer with TTLs, cache-pollution guards, failure fingerprints, generation locks, and bounded refresher restarts.
- Reworked the icon pack and refreshed Spotlight/Dock icon caches.
- Rebuilt the watchlist header to macOS HIG with a yellow Add button, tooltip, and pixel-aligned layout.
- Restored the title text, simplified the header to two lines, and adjusted news background materials.

## v2.x — 2026-11-19 to 2026-11-25

- Switched from an authenticated MCP feed to public Tencent quote endpoints; enabled unattended refresh.
- Completed watchlist fuzzy search, K-line period aggregation, theme adaptation, and cross-source validation.
- Added market news, rankings, heatmap, fundamentals windows, external sanitized WebView readers, and a broad keyboard shortcut map.
- Added command history, log diagnostics, and local fundamentals caching.
