# Changelog

All notable changes to Kawi are documented in this file.

## [1.5.0] - 2026-12-26

### Added
- **Frosted-Glass Reader UI:** Added a reusable `FrostedSurface` across desktop/mobile top bars, the mobile bottom toolbar, the floating TTS audio island, and the Settings modal, with GPU-safe blur unmounting when hidden and automatic opaque fallback for High Contrast themes or Reduce Transparency.
- **Dyslexia & Reading Comfort:** Bundled SIL OFL 1.1 **Lexend** and **OpenDyslexic** typefaces (plus explicit bold weights across all 5 reader font families), added persisted **Letter Spacing** (`0.0–2.0 px`) and **Word Spacing** (`0.0–6.0 px`) sliders, and added chapter-scoped **Reading Focus Mode** to softly dim surrounding text during TTS playback.
- **Colorblind & High Contrast Support:** Added WCAG AAA (`>= 7:1`) **High Contrast Light** and **High Contrast Dark** themes, an Okabe-Ito-inspired **Colorblind-Safe Palette** toggle for highlights and TTS without mutating saved data, and **Fill**, **Underline**, and **Fill + Underline** TTS highlight styles across both reflowable books and PDFs.
- **Low-Vision & Screen-Reader Improvements:** Added a **Bold Body Text** toggle, raised max reader font size to `48 pt` with hardened pagination, added a **Reduce Transparency** toggle, and added comprehensive Flutter `Semantics` labels across reader chrome, the TTS island, Settings, the navigation drawer, and library cards.
- **TTS Stress-Soak Benchmark Mode:** Added `BENCH_STRESS_SOAK=true` in `tool/tts_benchmark.dart` for long-sentence and multi-utterance RSS validation.

### Changed & Performance
- **ONNX Runtime 1.32.0 Upgrade:** Upgraded ONNX Runtime to `1.32.0` across Android, Linux, and Windows (including Android 16 KB page-size alignment), achieving sub-realtime Kokoro-82M synthesis on mobile (`~0.71x–0.74x` RTF) and ~2x faster Linux CPU synthesis.
- **Android 4 GB Kokoro Memory Hardening:** Disabled ONNX memory pattern arena on Android Kokoro (`enableMemPattern: false`), added 220-phoneme-token clause splitting with seamless PCM crossfade stitching, capped Android lookahead depth to `1`, and serialized native ORT operations.
- **Automatic Native ORT Session Unloading:** Unloads native ORT sessions on explicit Stop, after 3 minutes paused/idle, on exiting the reader while not playing, and on OS `didHaveMemoryPressure()` signals while preserving active playback.
- **Settings Display Organization:** Grouped the Settings modal Display tab into **Appearance**, **Typography**, and **Accessibility** sections.

### Fixed
- **Headphone & Bluetooth Disconnect Handling:** Fixed audio focus / becoming-noisy race conditions so disconnecting Bluetooth earbuds or wired headphones pauses immediately—even during initial synthesis—with zero speaker bleed.
- **TTS Pause, Lock-Screen & Teardown Stability:** Guarded synchronous `pause()` against stale in-flight isolate events, preserved `paused` state on lock-screen Next/Previous controls, reported buffering state on post-unload resume, and ensured clean ORT teardown on notification swipe-dismiss or paused task removal.
- **Reading Position & Sentence Persistence:** Fixed exact sentence-position and reading-anchor persistence across chapter starts, async title resolution, app backgrounding, reader exit, and reopening books (including paginated EPUBs and fixed-layout PDFs).
- **Large System Text Scaling (`1.8x–2.0x`):** Fixed `RenderFlex` layout overflows across the library grid, toolbars, TTS island, Settings modal, and About tab.
- **Windows Release Packaging:** Broadened Windows VC++ Redistributable CRT DLL lookup in `.github/workflows/release.yml` so `msvcp140.dll`, `vcruntime140.dll`, and `vcruntime140_1.dll` are reliably bundled in the portable Windows `.zip`.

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
