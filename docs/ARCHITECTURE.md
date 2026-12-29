# Kawi Architecture Overview

This page is a quick map of Kawi's codebase for contributors. Kawi is a local-first Flutter application using **Riverpod** for state management, **Drift (SQLite)** for persistence, **MuPDF (C FFI)** for PDF rendering, and **ONNX Runtime** for offline neural Text-to-Speech (Piper and Kokoro).

## Directory layout

```text
kawi/
├── lib/
│   ├── main.dart                  # App entrypoint, ProviderScope, ReaderTheme, KawiShell
│   ├── core/
│   │   ├── database/              # Drift SQLite schema, tables, migrations, DB provider
│   │   ├── ffi/                   # MuPDF C FFI bindings & cross-platform dynamic loader
│   │   ├── services/              # Platform window helpers (Linux desktop integration)
│   │   ├── theme/                 # ReaderTheme tokens, 6 presets, spacing, typography
│   │   └── utils/                 # App info, manual update checker, logging, URL/WAV/BMP helpers
│   ├── features/
│   │   ├── library/               # KawiShell, LibraryScreen, shelves, ingestion, JSON backup
│   │   ├── reader/                # ReaderScreen, ReaderCanvas, EPUB/PDF/FB2/MD/TXT services, search, annotations
│   │   └── tts/                   # TtsEngineBridge (Piper/Kokoro), isolate worker, audio playback, voice manager
│   └── shared/
│       └── widgets/               # SettingsModal, AboutTab, DataBackupTab, KeyboardShortcutsDialog
├── plugins/
│   ├── flutter_onnxruntime/       # Local fork of ONNX Runtime FFI plugin (pinned to ORT 1.32.0)
│   ├── piper_tts/                 # Vendored Piper VITS + espeak-ng native FFI plugin
│   └── windows_file_picker/       # Native Windows file picker plugin
├── native/                        # Native MuPDF wrapper sources, headers, and prebuilt outputs
├── scripts/ & tools/              # Platform MuPDF build scripts (Linux, Windows, Android)
└── test/                          # Unit and widget tests mirroring lib/
```

## Core subsystems

### 1. Local SQLite database (`lib/core/database/`)
- `AppDatabase` (`app_database.dart`) uses **Drift** over SQLite (`documents`, `shelves`, `document_shelves`, `reading_progress`, `bookmarks`, `highlights`, `app_settings`).
- `database_provider.dart` exposes a single Riverpod `Provider<AppDatabase>` consumed by library, reader, and backup services.
- Library backup/restore (`lib/features/library/services/library_backup_service.dart`) serializes metadata, reading progress, bookmarks, highlights, shelves, and settings to portable JSON.

### 2. Document rendering (`lib/features/reader/` & `lib/core/ffi/`)
- **Reflowable formats (EPUB, FB2, Markdown, Plain Text):** Parsed into structured `DocumentNode` trees (`epub_parser.dart`, `epub_service.dart`, `fb2_document_service.dart`, `markdown_document_service.dart`, `plain_text_document_service.dart`). In Paginated mode, `chapter_paginator.dart` slices chapter nodes into viewport-sized `PageChunk`s; reading positions persist at sub-chapter granularity via `ReadingAnchor`.
- **PDF Original Layout:** `lib/core/ffi/native_loader.dart` loads `libmupdf.so` (Linux/Android) or `mupdf.dll` (Windows) and exposes `MuPdfBindings`. `mupdf_document_service.dart` extracts page text/words, while `pdf_page_raster_cache.dart` and `pdf_page_word_cache.dart` cache rasterized bitmaps and word bounding boxes for `original_layout_pdf_page.dart` and `pdf_page_overlay_painter.dart` (search highlights, user highlights, TTS active sentence, and links).

### 3. Offline neural TTS (`lib/features/tts/`)
- `voice_manager_service.dart` & `kokoro_model_storage.dart` manage downloaded Piper and Kokoro voice models locally.
- `tts_engine_bridge.dart` abstracts `PiperEngineBridge` (via `plugins/piper_tts`) and `KokoroEngineBridge` (via `plugins/flutter_onnxruntime`, with automatic fallback to Piper if ONNX initialization fails).
- **Android release R8 keep rules:** Because `libonnxruntime4j_jni.so` resolves `ai.onnxruntime.*` classes via JNI (`FindClass`/`GetMethodID`) and `onnxruntime-android:1.32.0`'s bundled `proguard.txt` omits them, `-keep class ai.onnxruntime.** { *; }` and `-keep class com.masicai.flutteronnxruntime.FlutterOnnxruntimePlugin { *; }` are enforced in both `plugins/flutter_onnxruntime/android/consumer-rules.pro` and `android/app/proguard-rules.pro` (using `proguard-android-optimize.txt` under AGP 9+). Verify release outputs with `bash ./scripts/verify_android_r8_mapping.sh` (run automatically in `.github/workflows/release.yml`).
- `tts_isolate_worker.dart` runs neural synthesis off the UI thread, streaming synthesized PCM/WAV audio to `audio_playback_service.dart` (`audioplayers`). On Android, `media_session_bridge.dart` wires lock-screen and notification media controls.
- `tts_session_provider.dart` decouples playback from visual reading so users can browse pages or switch tabs without interrupting speech.

## Where to look first

| Task | Start here |
| :--- | :--- |
| Add or change a theme / setting | `lib/core/theme/reader_theme_tokens.dart`, `lib/shared/widgets/settings_modal.dart`, `lib/features/reader/providers/reader_settings_provider.dart` |
| Change library grid, shelves, or backup | `lib/features/library/screens/library_screen.dart`, `lib/features/library/providers/library_provider.dart`, `lib/features/library/services/library_backup_service.dart` |
| Edit desktop keyboard shortcuts | `lib/shared/widgets/keyboard_shortcuts_dialog.dart`, `lib/features/reader/screens/reader_screen.dart`, `lib/features/reader/widgets/reader_canvas.dart` |
| Debug PDF rendering or selection | `lib/features/reader/widgets/original_layout_pdf_page.dart`, `lib/features/reader/services/pdf_highlight_mapper.dart`, `lib/core/ffi/mupdf_bindings.dart` |
| Debug TTS voices or audio playback | `lib/features/tts/services/tts_engine_bridge.dart`, `lib/features/tts/services/audio_playback_service.dart`, `lib/features/tts/providers/tts_provider.dart` |

> **Heads-up on the two largest files:**
> - `lib/features/reader/screens/reader_screen.dart` (~2.6k lines) coordinates the reader scaffold, chrome/toolbar visibility, progress persistence, TTS session hooks, search HUD, navigation drawer, and top-level `Shortcuts`/`Actions` (near the bottom around `build`).
> - `lib/features/reader/widgets/reader_canvas.dart` (~4.7k lines) owns the viewport for both EPUB (continuous & paginated) and PDF Original Layout—including page turns (`goToNextPage` / `goToPreviousPage` / `goToFirstPage` / `goToLastPage`), zoom/pan gesture handling, keyboard `onKeyEvent`, text selection, and TTS auto-scroll. Search by method name rather than reading top to bottom.
