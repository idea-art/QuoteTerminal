# Changelog

This file summarizes user-visible milestones. The full development log remains in the local working notes and is intentionally not published.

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
