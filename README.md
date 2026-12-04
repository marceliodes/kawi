<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/branding/kawi-wordmark-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/branding/kawi-wordmark-light.svg">
    <img alt="Kawi" src="assets/branding/kawi-wordmark-light.svg" width="280">
  </picture>

  <p><strong>Fast, local-first EPUB and PDF reader with offline neural Text-to-Speech.</strong></p>

  <p>
    <a href="https://kawi.marcelio.web.id">Website</a> •
    <a href="#features">Features</a> •
    <a href="#platform-support">Platform Support</a> •
    <a href="#building-from-source-linux">Build from Source</a> •
    <a href="LICENSE">GNU AGPLv3</a>
  </p>
</div>

---

Kawi is a distraction-free, cross-platform document reader built with Flutter and native C/C++ engines. Everything runs locally on your machine—zero cloud accounts, zero telemetry, and decoupled reading/audio states so you can read, highlight, or browse your library without interrupting speech playback.

## Features

- **Native Document Engines**
  - **Reflowable EPUB:** Pure-Dart semantic AST engine (`epubx` + `package:html`) with lazy background-isolate chapter parsing, chapter drop caps, and dedicated standalone image pages.
  - **Fixed-Layout PDF:** Native C FFI integration with `libmupdf` (1.24.10) for metadata, cover rendering, table of contents, and text extraction.
- **Dual Reading Modes**
  - **Paginated Mode:** Instant viewport slicing via `TextPainter`, keyboard/gesture page turns, and chapter-scoped progress.
  - **Continuous Scroll Mode:** Smooth vertical flow with seamless multi-chapter chaining and skeleton shimmer placeholders.
  - **Anchor Stability:** Switching fonts, margins, column width, or reading modes preserves your exact position via canonical `ReadingAnchor` coordinates.
- **Offline Neural Text-to-Speech (TTS)**
  - **Dual Local Engines:** **Piper** (VITS via vendored `plugins/piper_tts`) and **Kokoro 82M INT8** (via `flutter_kokoro_tts` + vendored `plugins/flutter_onnxruntime`), sharing **ONNX Runtime 1.18.1**.
  - **Background Isolate Pipeline:** Phonemization (`espeak-ng`) and neural inference run in a dedicated worker isolate with CPU-aware thread sizing and adaptive lookahead pre-buffering.
  - **Playback & Sync Controls:** Downloadable local Voice Manager, adjustable speech rate (`0.5x`–`2.5x`) and pitch (`0.5x`–`1.5x`), sentence-level highlighting (`Background` or `Underline`), auto-advance pages, *"Play from here"* text selection action, and an auto-collapsing floating control pill.
- **Library & Study Tools**
  - Local SQLite persistence via Drift (`documents`, `reading_progress`, `shelves`, `bookmarks`, `highlights`, `app_settings`).
  - Drag-and-drop and system file-picker import with Typeset Book Jacket fallback covers and custom shelves.
  - Persistent multi-color highlights (`Amber`, `Mint`, `Sky`, `Coral`, `Underline`) with notes and Obsidian/Logseq/Notion-compatible **Markdown annotation export**.
  - Bookmarks and isolate-backed full-text in-book EPUB search.
- **Typography, Themes & Desktop Polish**
  - **6 Curated Themes:** `Paper`, `Cupertino Light`, `Gruvbox Light`, `Gruvbox Dark`, `Cupertino Dark`, and `OLED Black`.
  - **3 Bundled SIL OFL Fonts:** `Literata`, `Inter`, and `Atkinson Hyperlegible`.
  - **Unified Settings Modal:** `Display`, `Audio`, and `About` tabs with runtime diagnostics and license attributions.
  - **Linux DE/WM Integration:** Automatically uses a GTK `HeaderBar` on GNOME (X11 & Wayland), native title bars on other floating DEs (KDE, Cinnamon, XFCE), and decoration-free windows on tiling WMs (Hyprland, Sway, i3).

## Platform Support

| Platform | Status | Notes |
|---|---|---|
| **Linux (x64)** | Active (Primary) | Includes prebuilt `native/prebuilt/linux/x64/libmupdf.so`, vendored `piper_tts`, and shared ONNX Runtime `1.18.1`. Distributed as `.tar.gz` and `.AppImage`. |
| **Android (ARM64)** | Active | `arm64-v8a` release `.apk` with CI-built `libmupdf.so`, `MediaSessionCompat` foreground audio service, and lock-screen controls. |
| **Windows (x64)** | Experimental | CI-built `mupdf.dll` and portable `.zip` release; Inno Setup `.exe` installer deferred. |
| **macOS (Universal)** | Deferred | Runner, `flutter_onnxruntime`, and FFI loader scaffolding present; CI builds and `.dmg` packaging deferred post-v0.9.0. |

## Building from Source (Linux)

### 1. System Dependencies

Install the Flutter SDK (Dart `^3.13.4`; tested with Flutter `3.50.1`), C/C++ build tools, GTK/audio dependencies, `espeak-ng`, and `xdg-utils`:

**Debian / Ubuntu:**
```bash
sudo apt-get update
sudo apt-get install -y \
  clang cmake ninja-build pkg-config \
  libgtk-3-dev liblzma-dev libsqlite3-dev \
  libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
  espeak-ng xdg-utils autoconf automake libtool
```

**Arch Linux:**
```bash
sudo pacman -S --needed \
  gcc cmake ninja pkgconf \
  gtk3 sqlite gst-plugins-base gstreamer \
  espeak-ng xdg-utils autoconf automake libtool
```

### 2. Shared ONNX Runtime (1.18.1)

Both `plugins/flutter_onnxruntime` and `plugins/piper_tts` share **ONNX Runtime 1.18.1** (`libonnxruntime.so.1.18.1`). Because the vendored binary directory is gitignored, download and extract Microsoft's Linux x64 release into `plugins/flutter_onnxruntime/linux/onnxruntime/`:

```bash
mkdir -p plugins/flutter_onnxruntime/linux/onnxruntime
curl -fsSL -o /tmp/onnxruntime-linux-x64-1.18.1.tgz \
  https://github.com/microsoft/onnxruntime/releases/download/v1.18.1/onnxruntime-linux-x64-1.18.1.tgz
tar -xzf /tmp/onnxruntime-linux-x64-1.18.1.tgz --strip-components=1 \
  -C plugins/flutter_onnxruntime/linux/onnxruntime
rm /tmp/onnxruntime-linux-x64-1.18.1.tgz
```

> **Note:** `plugins/piper_tts` will also fall back to a system-installed `onnxruntime` package if present, though using the vendored `1.18.1` archive above ensures version parity with Kokoro and Piper.

### 3. Build, Test & Run

```bash
# Install Dart/Flutter dependencies
flutter pub get

# Static analysis & test suite
flutter analyze
flutter test

# Run in debug/profile mode
flutter run -d linux

# Build standalone release bundle
flutter build linux --release
```

The standalone release bundle is output to `build/linux/x64/release/bundle/`.

### 4. Optional: Desktop Entry & Icons (Linux)

Desktop integration assets live in `linux/packaging/`:

```bash
install -Dm644 linux/packaging/id.web.marcelio.kawi.desktop \
  ~/.local/share/applications/id.web.marcelio.kawi.desktop
for size in 64 128 256 512; do
  install -Dm644 "linux/packaging/icons/id.web.marcelio.kawi-${size}.png" \
    ~/.local/share/icons/hicolor/${size}x${size}/apps/id.web.marcelio.kawi.png
done
install -Dm644 linux/packaging/icons/kawi-icon.svg \
  ~/.local/share/icons/hicolor/scalable/apps/id.web.marcelio.kawi.svg
```

*(Ensure `kawi` from `build/linux/x64/release/bundle/kawi` is on your `PATH`, or update `Exec=` in the installed `.desktop` file to point to the bundle executable.)*

## License & Credits

- **License:** [GNU Affero General Public License v3.0 (GNU AGPLv3)](LICENSE)
- **Credits:** [Third-Party Attributions](CREDITS.md)
- **Website:** [https://kawi.marcelio.web.id](https://kawi.marcelio.web.id)
- **Author:** Marcelio Adivio
