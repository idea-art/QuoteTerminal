# Changelog

This file summarizes user-visible milestones. The full development log remains in the local working notes and is intentionally not published.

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
