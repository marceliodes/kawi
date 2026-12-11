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
    <a href="#building-from-source">Build from Source</a> •
    <a href="LICENSE">GNU AGPLv3</a>
  </p>
</div>

---

Kawi is a distraction-free, cross-platform document reader designed for quiet focus. Everything runs locally on your machine—zero cloud accounts, zero telemetry, and decoupled reading and audio playback so you can browse, highlight, or turn pages without interrupting speech.

## Features

- **Clean, Distraction-Free Reading:** Crisp typography and smooth paginated or continuous-scroll layouts for both EPUB and PDF books, keeping your exact reading place when you resize the window or adjust layout settings.
- **Offline Neural Text-to-Speech:** Natural-sounding voices (Piper & Kokoro) that read aloud completely offline with live sentence highlighting, adjustable speed and pitch, *"Play from here"* text selection, and an auto-collapsing control bar.
- **Personal Library & Reading Tracking:** Organize books into custom shelves, import via drag-and-drop or file picker, track reading progress across sessions, and search text and metadata in seconds.
- **Highlights, Notes & Bookmarks:** Mark passages in multiple colors, attach notes, save bookmarks, and export annotations directly to Markdown (ready for Obsidian, Logseq, and Notion).
- **Reading Customization:** Adjust curated themes (Paper, Cupertino Light/Dark, Gruvbox Light/Dark, OLED Black), bundled fonts (Literata, Inter, Atkinson Hyperlegible), line spacing, and margins to fit your eyes.

## Platform Support

| Platform | Status | Notes |
|---|---|---|
| **Linux (x64)** | Active (Primary) | CI-built `libmupdf.so` (or built locally via `bash tools/build_mupdf.sh`), vendored `piper_tts`, and shared ONNX Runtime `1.18.1`. Distributed as `.tar.gz` and `.AppImage`. |
| **Android (ARM64)** | Active | `arm64-v8a` release `.apk` with CI-built `libmupdf.so`, `MediaSessionCompat` foreground audio service, and lock-screen controls. |
| **Windows (x64)** | Active | CI-built `mupdf.dll` and portable `.zip` release; Inno Setup `.exe` installer deferred. |
| **macOS (Universal)** | Deferred | Runner, `flutter_onnxruntime`, and FFI loader scaffolding present; CI builds and `.dmg` packaging deferred post-v0.9.0. |

## Installation

### Linux (`.tar.gz`)

Extract the release archive and run the bundled installer script to install Kawi into `/opt/kawi`, symlink `/usr/local/bin/kawi`, and register the desktop entry and icon:

```bash
tar -xzf kawi-<version>-linux-x64.tar.gz
cd kawi-<version>-linux-x64
./install.sh
```

To uninstall later:

```bash
/opt/kawi/install.sh --uninstall
```

If you prefer a portable extract into a custom directory without the top-level `kawi-<version>-linux-x64/` folder:

```bash
mkdir -p ~/.local/opt/kawi
tar -xzf kawi-<version>-linux-x64.tar.gz --strip-components=1 -C ~/.local/opt/kawi
~/.local/opt/kawi/kawi
```

## Building from Source

### Linux

#### 1. System Dependencies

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

#### 2. Shared ONNX Runtime (1.18.1)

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

#### 3. Build Native MuPDF Library

Run the Linux MuPDF build script once after cloning to compile `native/prebuilt/linux/x64/libmupdf.so` (and update headers under `native/include/`):

```bash
bash tools/build_mupdf.sh
```

#### 4. Build, Test & Run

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

#### 5. Optional: Desktop Entry & Icons (Linux)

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

### Windows

#### 1. Prerequisites

- **Visual Studio 2022 or 2026** with the **Desktop development with C++** workload (MSVC x64 toolset)
- **Git** and **CMake** (included with Visual Studio or installed separately)
- **Flutter SDK** (`stable` channel, Dart `^3.13.4`; tested with Flutter `3.50.1`)

#### 2. Prebuilt MuPDF Library

From an **x64 Native Tools Command Prompt** (or a PowerShell session initialized with MSVC x64 tools), run the Windows MuPDF build script to compile `native/prebuilt/windows/x64/mupdf.dll`:

```powershell
./scripts/build_mupdf_windows.ps1
```

*(Alternatively, place your prebuilt `mupdf.dll` in `native/prebuilt/windows/x64/mupdf.dll` and matching headers under `native/include/mupdf/`.)*

#### 3. Build the Executable

```powershell
flutter pub get
flutter build windows --release
```

#### 4. Running & Portable Packaging

The release executable is output to:

```text
build\windows\x64\runner\Release\kawi.exe
```

For portable use or distribution, ensure the required runtime DLLs (`mupdf.dll`, `onnxruntime.dll`, `piper.dll`, `espeak-ng.dll`, plus the MSVC runtime DLLs if targeting machines without Visual Studio) and the `share\espeak-ng-data` directory are located in the same folder as `kawi.exe`.

### Android (ARM64)

#### 1. Prerequisites

- **Java 17**, **Android SDK**, and **Android NDK** (e.g., `ndk;27.0.12077973` with `ANDROID_NDK_HOME` exported)
- **Flutter SDK** (`stable` channel)

#### 2. Build Native MuPDF & Release APK

```bash
# Cross-compile libmupdf.so for arm64-v8a
./scripts/build_mupdf_android.sh

# Build the release APK
flutter pub get
flutter build apk --release --target-platform android-arm64
```

The compiled APK is output to `build/app/outputs/flutter-apk/app-release.apk`.

## License & Credits

- **License:** [GNU Affero General Public License v3.0 (GNU AGPLv3)](LICENSE)
- **Credits:** [Third-Party Attributions](CREDITS.md)
- **Website:** [https://kawi.marcelio.web.id](https://kawi.marcelio.web.id)
- **Author:** Marcelio D. Adivio
