# Credits & Third-Party Attributions

Kawi is licensed under the **[GNU Affero General Public License v3.0 (GNU AGPLv3)](LICENSE)**.

Kawi builds upon the following open-source libraries, neural models, icons, and typefaces:

## Core Engines & Runtime

| Component | Role in Kawi | License | Upstream |
|---|---|---|---|
| **MuPDF (1.24.10)** | Fixed-layout PDF metadata, cover rendering, TOC, and text extraction via `dart:ffi` | GNU AGPLv3 | https://mupdf.com |
| **ONNX Runtime (1.32.0)** | Shared local neural inference runtime for Kokoro and Piper TTS | MIT | https://github.com/microsoft/onnxruntime |
| **Piper TTS** | Offline VITS neural text-to-speech synthesis (`plugins/piper_tts`) | MIT | https://github.com/rhasspy/piper |
| **eSpeak-NG** | Phonemization backend for Piper TTS | GNU GPLv3+ | https://github.com/espeak-ng/espeak-ng |
| **Kokoro (Kokoro-82M / `flutter_kokoro_tts`)** | Offline 82M-parameter INT8 neural text-to-speech engine | Apache 2.0 / MIT | https://huggingface.co/hexgrad/Kokoro-82M |

## UI & Typography

| Component | Role in Kawi | License | Upstream |
|---|---|---|---|
| **Phosphor Icons (`phosphoricons_flutter`)** | Interface iconography | MIT | https://phosphoricons.com |
| **Literata** | Bundled serif reading typeface (`assets/fonts/Literata-*.ttf`) | SIL OFL 1.1 | https://github.com/googlefonts/literata |
| **Inter** | Bundled sans-serif UI & reading typeface (`assets/fonts/Inter-*.ttf`) | SIL OFL 1.1 | https://rsms.me/inter/ |
| **Atkinson Hyperlegible** | Bundled high-legibility reading typeface (`assets/fonts/AtkinsonHyperlegible-*.ttf`) | SIL OFL 1.1 | https://brailleinstitute.org/freefont |
| **Lexend** | Bundled reading-fluency typeface (`assets/fonts/Lexend-*.ttf`) | SIL OFL 1.1 | https://github.com/googlefonts/lexend |
| **OpenDyslexic** | Bundled dyslexia-friendly typeface (`assets/fonts/OpenDyslexic-*.otf`) | SIL OFL 1.1 | https://opendyslexic.org (source: https://forge.hackers.town/antijingoist/opendyslexic) |

## Application Framework & Persistence

Kawi also uses Flutter (BSD 3-Clause), Drift & SQLite (MIT / Public Domain), `epubx` (MIT), `audioplayers` (MIT), `audio_service` (MIT), and `flutter_riverpod` (MIT). Full license texts for Dart/Flutter packages are also accessible at runtime inside **Settings → About**.
