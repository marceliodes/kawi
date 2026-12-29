<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/branding/kawi-wordmark-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/branding/kawi-wordmark-light.svg">
    <img alt="Kawi" src="assets/branding/kawi-wordmark-light.svg" width="280">
  </picture>

  <p><strong>Fast, local-first EPUB and PDF reader with offline neural Text-to-Speech.</strong></p>

  <p>
    <a href="https://kawi.marcelio.web.id">Website</a> •
    <a href="#install-kawi">Install</a> •
    <a href="#build-from-source">Build from Source</a> •
    <a href="docs/ARCHITECTURE.md">Architecture</a> •
    <a href="CONTRIBUTING.md">Contributing</a> •
    <a href="LICENSE">GNU AGPLv3</a>
  </p>
</div>

---

Kawi is a distraction-free, cross-platform document reader built for quiet focus. Everything runs locally on your device—no cloud accounts, no background telemetry, and decoupled reading and audio playback so you can browse, highlight, or turn pages without interrupting speech.

Visit [kawi.marcelio.web.id](https://kawi.marcelio.web.id) for release downloads, FAQs, and project updates.

## Key features

- **EPUB and PDF reading:** Read EPUB books in paginated or continuous-scroll layouts with sub-chapter reading position persistence, and read PDFs in Original Layout with smooth zoom, panning, text selection, and highlighting.
- **Offline neural Text-to-Speech (TTS):** Listen to your books completely offline with Kokoro and Piper neural voices, live sentence highlighting, adjustable speech rate and pitch, *Play from here* selection, and an auto-collapsing control bar.
- **Personal library and annotations:** Organize books into custom collections, import via drag-and-drop or file picker, highlight passages with notes, add bookmarks, export annotations to Markdown, and back up or restore your library as JSON.
- **Desktop keyboard shortcuts:** Navigate pages, search, control TTS, and zoom PDFs from the keyboard. Press `?` anywhere in the desktop app—or open **Settings → About → Keyboard Shortcuts**—to view the full cheat sheet.
- **Offline-first privacy:** Kawi never phones home in the background. You can check for new releases manually on demand from **Settings → About → Check for Updates**.
- **Customizable reading environment & accessibility:** Choose from eight themes (Paper, Cupertino Light/Dark, Gruvbox Light/Dark, OLED Black, and WCAG AAA High Contrast Light/Dark), five bundled typefaces (Literata, Inter, Atkinson Hyperlegible, Lexend, and OpenDyslexic), frosted-glass reader chrome with Reduce Transparency fallback, fine-grained typography controls (up to 48 pt, bold body text, letter/word spacing), Reading Focus Mode, a Colorblind-Safe Palette, and screen-reader `Semantics` support.

## Install Kawi

Download the latest release files from [GitHub Releases](https://github.com/marceliodes/kawi/releases) or [kawi.marcelio.web.id](https://kawi.marcelio.web.id).

### Linux (AppImage)

1. Download `kawi-1.5.0-linux-x64.AppImage`.
2. Make the AppImage executable and launch it:

   ```bash
   chmod +x kawi-1.5.0-linux-x64.AppImage
   ./kawi-1.5.0-linux-x64.AppImage
   ```

### Linux (`.tar.gz`)

1. Download `kawi-1.5.0-linux-x64.tar.gz`.
2. Extract the archive and run the bundled installer script to install Kawi to `/opt/kawi`, symlink `/usr/local/bin/kawi`, and register the desktop entry and icon:

   ```bash
   tar -xzf kawi-1.5.0-linux-x64.tar.gz
   cd kawi-1.5.0-linux-x64
   ./install.sh
   ```

3. To uninstall Kawi later, run:

   ```bash
   /opt/kawi/install.sh --uninstall
   ```

If you prefer a portable installation in your home directory instead of `/opt/kawi`:

```bash
mkdir -p ~/.local/opt/kawi
tar -xzf kawi-1.5.0-linux-x64.tar.gz --strip-components=1 -C ~/.local/opt/kawi
~/.local/opt/kawi/kawi
```

### Windows (x64)

1. Download `kawi-1.5.0-windows-x64.zip`.
2. Extract the archive to a folder of your choice (for example, `C:\Users\<you>\Apps\Kawi`).
3. Keep all bundled `.dll` files and the `share\espeak-ng-data` directory in the same folder as `kawi.exe`.
4. Double-click `kawi.exe` to launch Kawi.

### Android (ARM64)

1. Download `kawi-1.5.0-android-arm64.apk` on your Android device.
2. Open the APK file and allow installation from your browser or file manager if prompted.
3. Tap **Install**, then open Kawi.

> **Upgrading from Android `v0.9.x`?** Kawi `v1.0.0` switches from debug signing to a dedicated release keystore, so Android cannot install `v1.0.0` directly over `v0.9.x`. Before upgrading, export a JSON backup (**Settings → Data → Export Backup**), uninstall `v0.9.x`, install `v1.0.0`, and import your backup (**Settings → Data → Import Backup**).

## Build from source

Kawi is tested with **Flutter `3.50.1`** (`stable` channel, Dart `^3.13.4`).

### Linux (x64)

#### Prerequisites

- **Flutter SDK** (`stable`, Dart `^3.13.4`)
- **C/C++ toolchains & build tools:** `gcc`, `g++`, `clang`, `cmake` (≥ 3.13), `ninja-build`, `pkg-config`, `autoconf`, `automake`, `libtool`, `curl`, `unzip`
- **GTK, SQLite, GStreamer & TTS runtime dev libraries:** `libgtk-3-dev`, `liblzma-dev`, `libsqlite3-dev`, `libgstreamer1.0-dev`, `libgstreamer-plugins-base1.0-dev`, `espeak-ng`, `xdg-utils`

Install system packages on **Debian / Ubuntu**:

```bash
sudo apt-get update
sudo apt-get install -y \
  gcc g++ clang cmake ninja-build pkg-config \
  libgtk-3-dev liblzma-dev libsqlite3-dev \
  libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
  espeak-ng xdg-utils autoconf automake libtool curl unzip
```

Install system packages on **Arch Linux**:

```bash
sudo pacman -S --needed \
  gcc clang cmake ninja pkgconf \
  gtk3 sqlite gst-plugins-base gstreamer \
  espeak-ng xdg-utils autoconf automake libtool curl unzip
```

#### Build steps

1. Clone the repository and enter the project directory:

   ```bash
   git clone https://github.com/marceliodes/kawi.git
   cd kawi
   ```

2. Download and extract **ONNX Runtime 1.32.0** (shared by `flutter_onnxruntime` and `piper_tts`):

   ```bash
   mkdir -p plugins/flutter_onnxruntime/linux/onnxruntime
   curl -fsSL -o /tmp/onnxruntime-linux-x64-1.32.0.tgz \
     https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/onnxruntime-linux-x64-1.32.0.tgz
   echo "bb169b7e374731730d2ae406fb39de7be4b315f413a9132efe896261c31bb503  /tmp/onnxruntime-linux-x64-1.32.0.tgz" | sha256sum -c -
   tar -xzf /tmp/onnxruntime-linux-x64-1.32.0.tgz --strip-components=1 \
     -C plugins/flutter_onnxruntime/linux/onnxruntime
   rm /tmp/onnxruntime-linux-x64-1.32.0.tgz
   ```

3. Compile the native MuPDF shared library (`native/prebuilt/linux/x64/libmupdf.so`):

   ```bash
   bash tools/build_mupdf.sh
   ```

4. Fetch Dart dependencies, run tests, and build the Linux release bundle:

   ```bash
   flutter pub get
   flutter analyze --no-pub --no-fatal-infos
   flutter test
   flutter build linux --release
   ```

The standalone bundle is written to `build/linux/x64/release/bundle/`.

### Windows (x64)

#### Prerequisites

- **Flutter SDK** (`stable`, Dart `^3.13.4`)
- **Visual Studio 2022 or 2026** with the **Desktop development with C++** workload (MSVC x64 toolset)
- **Git** and **CMake** (≥ 3.14; included with Visual Studio or installed separately)

#### Build steps

1. Open an **x64 Native Tools Command Prompt** (or a PowerShell session initialized with MSVC x64 tools) and clone the repository:

   ```powershell
   git clone https://github.com/marceliodes/kawi.git
   cd kawi
   ```

2. Build the native MuPDF DLL (`native\prebuilt\windows\x64\mupdf.dll`):

   ```powershell
   ./scripts/build_mupdf_windows.ps1
   ```

3. Fetch Dart dependencies and build the Windows release executable:

   ```powershell
   flutter pub get
   flutter build windows --release
   ```

The release bundle is written to `build\windows\x64\runner\Release\kawi.exe`. For portable distribution, keep `mupdf.dll`, `onnxruntime.dll`, `piper.dll`, `espeak-ng.dll`, the MSVC runtime DLLs, and `share\espeak-ng-data` alongside `kawi.exe`.

### Android (ARM64)

#### Prerequisites

- **Flutter SDK** (`stable`, Dart `^3.13.4`)
- **Java 17** (Eclipse Temurin recommended)
- **Android SDK** and **Android NDK** (`ndk;27.0.12077973`) with `ANDROID_HOME` and `ANDROID_NDK_HOME` exported

#### Build steps

1. Clone the repository and enter the project directory:

   ```bash
   git clone https://github.com/marceliodes/kawi.git
   cd kawi
   ```

2. Cross-compile `libmupdf.so` for `arm64-v8a`:

   ```bash
   ./scripts/build_mupdf_android.sh
   ```

3. Fetch Dart dependencies and build the ARM64 release APK:

   ```bash
   flutter pub get
   flutter build apk --release --target-platform android-arm64
   ```

The compiled APK is written to `build/app/outputs/flutter-apk/app-release.apk`.

> **R8 / ProGuard requirement for Kokoro TTS:** Android release builds enable R8 shrinking/obfuscation, and `onnxruntime-android:1.32.0`'s bundled `proguard.txt` omits the `ai.onnxruntime.*` classes resolved via JNI by `libonnxruntime4j_jni.so`. Kawi enforces `-keep class ai.onnxruntime.** { *; }` (and keeps `com.masicai.flutteronnxruntime.FlutterOnnxruntimePlugin`) in both `plugins/flutter_onnxruntime/android/consumer-rules.pro` and `android/app/proguard-rules.pro` (wired in `android/app/build.gradle.kts` via `getDefaultProguardFile("proguard-android-optimize.txt")` for AGP 9+). After a release build, verify the R8 outputs with:
>
> ```bash
> bash ./scripts/verify_android_r8_mapping.sh
> ```
>
> Release CI runs this check automatically after `flutter build apk --release`.

## Contributing and documentation

- **Contributing guide:** See [CONTRIBUTING.md](CONTRIBUTING.md) for the branch workflow, code checks, and pull request guidelines.
- **Architecture overview:** See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for a one-page map of the codebase and native integrations.
- **Release history:** See [CHANGELOG.md](CHANGELOG.md).
- **Third-party attributions:** See [CREDITS.md](CREDITS.md).

## License

Kawi is free software licensed under the [GNU Affero General Public License v3.0 (GNU AGPLv3)](LICENSE).
