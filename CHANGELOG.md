# Changelog

## 1.1.0 — 2026-12-27

Sharper close-ups on the 3D globe, and a thorough performance, memory and battery pass across the app and DNS helper.

### Sharper 3D globe
- The globe stays sharp when zoomed: the map in view is drawn again at the scale it shows at, with more cities, borders and roads the closer it gets.
- The globe zooms in about four times closer, to a country across the window.
- Labels are no longer cut where two pieces of the map meet.

### Performance, memory and battery
- Pauses map flow animations and main-window UI updates when the window is hidden, minimized or covered behind other apps.
- Eliminates idle wakeups in the optional DNS helper by watching interface changes via `NWPathMonitor` instead of polling on a timer.
- Optimizes the 3D globe Metal shader (tight bounding quad, hoisted view basis) and decouples globe redraws from comet flow ticks.
- Reduces peak RAM and GPU memory: composes globe texture tiles sequentially, uses downsampled textures for shareable recap images, prunes expired connections from memory and bounds internal caches.
- Speeds up per-second traffic ingestion, `nettop` parsing, inspector histograms and map marker sprites.
- Caches number, byte and date formatters, pre-folds the ⌘K search index, scopes menu bar updates and moves journal and ledger saves off the main thread.

## 1.0.0 — 2026-11-26

First public release.

- Live map of every connection, on a 3D globe with day and night or on flat maps (standard, muted, satellite, hybrid).
- Traffic per app, process, domain, place and country, with rates, volumes, ports, protocols and latency.
- Real domain names from DNS answers, through an optional helper.
- Trackers from DuckDuckGo's lists and clear-text connections flagged, with a warning on open Wi-Fi.
- Weekly recap, journal of first times, day replay and network diagnosis.
- ⌘K search, menu bar item, desktop widget, mobile data tracking, CSV and JSON export, Shortcuts actions.
- English and French.
