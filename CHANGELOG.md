# Changelog

All notable changes to Kawi are documented in this file.

## [1.6.0] - 2026-12-31

### Added
- **Live On-Device Voice Preview:** Audition installed Piper voices and Kokoro speaker styles directly from the Voice Manager and Settings → Audio tab using Kawi's live local synthesis pipeline (zero bundled audio assets, doubling as a hardware self-test), with single-isolate serialization, warm Kokoro `OrtSession` reuse across speakers, non-destructive auditioning that preserves persisted voice settings, safe book pause/resume at sentence boundaries, instant cancellation, and honest Kokoro error reporting.
- **Per-Voice Storage Clarity:** Added asynchronous on-disk byte accounting per installed Piper voice (`.onnx`, `.onnx.json`, and sidecars) and for the shared Kokoro bundle (`Kokoro-82M-ONNX/` + `espeak-ng-data/`), with unambiguous installed engine/voice summaries and automatic post-download/delete refreshes in the Voice Manager.
- **Active TTS Status in About & Diagnostics:** Added a compact read-only **TTS Status** card in **Settings → About** (active engine/voice, acceleration mode, resolved execution provider + fallback status, blacklisted EPs, and installed voice storage) backed by `TtsDiagnosticStatus` and `DiagnosticLogCoordinator.buildDebugInfo(...)` so UI previews, clipboard Markdown, and exported `.txt` logs stay in lockstep.
- **Android TTS Hardware Acceleration Controls:** Added **Auto**, **CPU Only**, and **Experimental** acceleration modes with 4-layer automatic fallback, scoped per-runtime EP blacklisting (`TtsAccelerationGuard`), rolling median RTF telemetry, and Helio G99 hardware benchmarks (`docs/TTS_HW_ACCEL_BENCHMARKS.md`).
- **Release Verification Scripts:** Added `scripts/verify_android_r8_mapping.sh`, `scripts/verify_android_apk_abis.sh`, and `scripts/verify_linux_bundle.sh` wired into `.github/workflows/release.yml` with automated unit-test coverage.

### Changed & Performance
- **Android ARM64 APK Size Reduction (-72.4 MB / -38.4%):** Reduced the Android `arm64-v8a` release APK from `188.8 MB` to `116.3 MB` by overriding Flutter Gradle Plugin's default `ndk.abiFilters` to `arm64-v8a` (stripping leaked `armeabi-v7a` and `x86_64` binaries) and dropping unused `-DANDROID_STL=c++_shared` from pure-C `flutter_kokoro_tts`.
- **Audio Tab Deduplication:** Consolidated Kokoro into a single `Kokoro Neural` top dropdown entry in Settings → Audio with a conditional `Speaker Style:` dropdown and `last_kokoro_voice_id` persistence across Piper/Kokoro switches.
- **Android 15/16 Edge-to-Edge & HyperOS 3 Compatibility:** Adopted `WindowCompat.setDecorFitsSystemWindows`, `SystemUiMode.edgeToEdge`, theme-matched `SystemUiOverlayStyle`, predictive back support, and safe-area/cutout/keyboard inset handling across Library, Reader, and Modals.
- **AGP 9 Built-in Kotlin Migration:** Enabled `android.builtInKotlin=true`, pinned KGP `2.4.20`, and vendored FFI-only `plugins/flutter_kokoro_tts` with 16 KB page-size alignment (`-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON`).
- **Linux Portable Bundle Hygiene:** Standardized `$ORIGIN` `RUNPATH` entries, removed unused `libdartjni.so` from Linux builds, and aligned Wayland `app_id` with `id.web.marcelio.kawi.desktop`.
- **UI & Codebase Quality:** Completed the `material_ui` migration, burned down static analysis findings from `160` to `0` under `flutter analyze --fatal-infos`, and expanded the automated test suite to `729` passing tests.

### Fixed
- **Android Release-Only R8 JNI Crash:** Fixed Kokoro `OrtSession.run` crashes in minified Android release builds by adding `ai.onnxruntime.**` and `FlutterOnnxruntimePlugin` keep rules in both app ProGuard rules and `flutter_onnxruntime` consumer rules, guarded by `scripts/verify_android_r8_mapping.sh`.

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
