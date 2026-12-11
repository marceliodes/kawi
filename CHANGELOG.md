# Changelog

All notable changes to Kawi are documented in this file.

## [0.9.4] - 2026-12-11

### Fixed
- **PDF White Paper Rendering:** Fixed solid-black background rendering on PDFs that omit an explicit white page fill across both reader pages and library cover thumbnails, and added automatic regeneration for legacy transparent/black cached BMP cover thumbnails.
- **PDF Original Layout Scroll & Zoom:** Separated plain vertical scrolling from `Ctrl` + scroll wheel / pinch-to-zoom gestures, scaling the full rendered page sheet into viewport margins with centered two-axis panning while keeping TTS, search highlights, and hyperlink overlays aligned.

### Added
- **Library Multi-Select & Batch Actions:** Added multi-select mode (via long-press on mobile/desktop and `Ctrl/Cmd + Click` on desktop, exited with `Escape` or `Cancel`) with batch `Add to Collection`, `Mark Complete` / `Mark Incomplete`, and `Delete` actions.

### Changed
- **Library Sidebar Cleanup:** Removed the redundant `Currently Reading` navigation item from the Library sidebar, leaving `All Documents`, `Completed`, and custom collections.
- **Author Attribution:** Standardized author and copyright attribution to Marcelio D. Adivio across the About view, Windows resource metadata, documentation, and README.
