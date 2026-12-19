# Changelog

All notable changes to Kawi are documented in this file.

## [1.0.1] - 2026-12-20

### Fixed
- **Windows TTS Playback Stability:** Fixed Windows TTS playback EOF loop and jumpy sentence transitions (150ms silence tail, serialized player ops, unique temp WAV filenames, completion watchdog).

### Added
- **PDF Text Sanitization for TTS:** Added Unicode-safe PDF text sanitization and corrupted font-encoding detection for TTS.
- **Character-Weighted Reading Progress:** Added character-weighted reading progress tracking for reflowable books (EPUB, FB2, Markdown, TXT) across paginated and continuous scroll modes.
- **TTS Loading Indicator:** Added an orbiting border loading spinner to the floating TTS control bar with a 150ms anti-flicker delay.

## [1.0.0] - 2026-12-16

### Added
- **Desktop Keyboard Shortcuts Cheat Sheet:** Added a desktop-only Keyboard Shortcuts dialog (`?` or **Settings → About**) listing all audited navigation, search, TTS, PDF zoom, and library shortcuts, alongside hardened Continuous mode navigation.
- **Manual Update Checker:** Added an offline-first **Check for Updates** button in **Settings → About** to check GitHub Releases on demand.
- **TTS Engine Resource Hints:** Added per-engine resource and performance guidance for offline Kokoro and Piper neural voices in the Voice Manager.
- **PDF Original Layout Selection & Highlighting:** Added dual-platform text selection and highlighting in PDF Original Layout alongside zoom, annotations, bookmarks, and local library management.

### Changed & Improved
- **Finalized EPUB & PDF Reading Experience:** Added sub-chapter EPUB reading position persistence across continuous and paginated modes, streamlined PDF reading to Original Layout, and optimized reader rebuilds, cover caching, startup I/O, and TTS isolate/ONNX lifecycle.
- **Android Release Signing & Backup Compatibility:** Configured dedicated Android release keystore signing and verified `v0.9.4` → `v1.0.0` JSON backup compatibility.
- **Linux Packaging:** Fixed `.desktop` `Exec` path handling and updated Linux tarball/AppImage release packaging.

### Upgrade Note (Android `v0.9.x` → `v1.0.0`)
Because `v1.0.0` switches from debug signing to a dedicated release keystore, Android `v0.9.x` users must migrate via backup: **export JSON backup → uninstall `v0.9.4` → install `v1.0.0` → import JSON backup**.

## [0.9.4] - 2026-12-11

### Fixed
- **PDF White Paper Rendering:** Fixed solid-black background rendering on PDFs that omit an explicit white page fill across both reader pages and library cover thumbnails, and added automatic regeneration for legacy transparent/black cached BMP cover thumbnails.
- **PDF Original Layout Scroll & Zoom:** Separated plain vertical scrolling from `Ctrl` + scroll wheel / pinch-to-zoom gestures, scaling the full rendered page sheet into viewport margins with centered two-axis panning while keeping TTS, search highlights, and hyperlink overlays aligned.

### Added
- **Library Multi-Select & Batch Actions:** Added multi-select mode (via long-press on mobile/desktop and `Ctrl/Cmd + Click` on desktop, exited with `Escape` or `Cancel`) with batch `Add to Collection`, `Mark Complete` / `Mark Incomplete`, and `Delete` actions.

### Changed
- **Library Sidebar Cleanup:** Removed the redundant `Currently Reading` navigation item from the Library sidebar, leaving `All Documents`, `Completed`, and custom collections.
- **Author Attribution:** Standardized author and copyright attribution to Marcelio D. Adivio across the About view, Windows resource metadata, documentation, and README.
