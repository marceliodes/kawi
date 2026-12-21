# TTS Hardware Acceleration Benchmark Log (Phase 0 & Phase 1)

This document records the empirical hardware benchmarks, rejected execution provider paths, and locked-in production defaults from Phase 0 and Phase 1 of Kawi's offline neural TTS optimization work.

## Test Setup & Methodology

- **Linux**: Arch Linux (`linux_x64`), 4 CPU cores, ONNX Runtime `1.18.1`
- **Android**: Android 14 (`android_arm64`, `UP1A.231005.007`), 8 CPU cores (`big.LITTLE`), ONNX Runtime `1.23.0`
- **Models**:
  - **Kokoro**: `model_quantized.onnx` (88.1 MB, INT8)
  - **Piper**: `piper-en_US-lessac-medium.onnx` (60.3 MB)
- **Methodology**:
  - Flutter `--profile` builds via `tool/tts_benchmark.dart` (`TtsBenchmarkRunner`)
  - Fixed 3-sentence corpus: Short (10 words), Medium (25 words), Long (50 words)
  - 3 steady-state trials per sentence (reported as median) after 1 warmup inference (`First Infer`)
  - `synthesis_ms` measures end-to-end `bridge.speak()` wall time (G2P phonemization + ONNX Runtime inference + WAV encoding)
  - `RTF = synthesis_ms / audio_duration_ms` excludes `150 ms` `kTtsTrailingSilenceMs` synthetic EOF padding
  - Every passing run verified `PASS (10/10)` audio sanity checks (non-empty, finite float32/PCM16 samples, no silence, no DC-railed clipping)

---

## Linux Kokoro (`ORT 1.18.1`, 4 Cores)

| Configuration | Cold Init (ms) | First Infer (ms) | Short (ms / RTF) | Medium (ms / RTF) | Long (ms / RTF) | Curr / Peak RSS (MB) | Notes |
| :--- | ---: | ---: | :--- | :--- | :--- | ---: | :--- |
| Phase 0 Baseline (`void*` bug: Arena ON, default threads, GTK blocked) | 857.4 | 12,478.9 | 12,823.0 ms (2.273x) | 24,737.2 ms (2.186x) | 45,913.3 ms (2.139x) | 1,372.3 / 1,373.9 | Triggered Linux ANR dialog |
| Phase 1 Step 1 (`intraOp=1`, `useArena=false`, Worker Thread) | 1,472.2 | 16,813.4 | 15,851.0 ms (2.809x) | 30,754.6 ms (2.718x) | 58,880.9 ms (2.743x) | 425.5 / 918.7 | GTK 0.1% CPU, zero ANR |
| **Phase 1 Step 1 (`intraOp=2`, `useArena=false`, Worker Thread) [NEW DEFAULT]** | **1,341.8** | **12,919.2** | **13,417.8 ms (2.378x)** | **25,131.0 ms (2.221x)** | **49,604.7 ms (2.311x)** | **429.9 / 922.8** | **Zero ANR, -68.7% steady-state RSS** |

**Key Findings**:
- Fixing the Linux `void*` session-options bug and honoring `useArena: false` cut steady-state RSS by **68.7%** (`1,372.3 MB` to `429.9 MB`) and Peak RSS by **32.8%** (`1,373.9 MB` to `922.8 MB`).
- Moving desktop ONNX Runtime calls onto a dedicated native worker queue eliminated GTK main-thread stalls (`0.1%` GTK CPU, zero ANR).
- With the worker thread in place, `intraOp=2, interOp=1` is **15.4% to 18.3% faster** than `intraOp=1` across Short, Medium, and Long sentences (and **23.2% faster** on First Infer) with nearly identical RSS (`+4.4 MB` Curr, `+4.1 MB` Peak).

---

## Android Kokoro (`ORT 1.23.0`, 8 Cores `big.LITTLE`)

| Configuration | Cold Init (ms) | First Infer (ms) | Short (ms / RTF) | Medium (ms / RTF) | Long (ms / RTF) | Curr / Peak RSS (MB) | Verdict |
| :--- | ---: | ---: | :--- | :--- | :--- | ---: | :--- |
| **CPU (`intraOp=2`, Auto)** | **2,697.9** | **11,224.8** | **9,989.4 ms (1.771x)** | **19,608.9 ms (1.740x)** | **36,263.2 ms (1.711x)** | **509.3 / 760.0** | **[KEPT]** |
| CPU (`intraOp=4`) | 1,457.6 | 10,302.7 | 10,190.3 ms (1.806x) | 19,505.6 ms (1.731x) | 35,425.8 ms (1.672x) | 561.4 / 898.5 | Rejected (+138.5 MB Peak RSS) |
| NNAPI+CPU | FAIL | - | - | - | - | - | **[NO-GO]** |
| XNNPACK+CPU (untuned, `intraOp=2`) | 1,565.8 | 10,358.8 | 10,148.6 ms (1.799x) | 19,244.3 ms (1.708x) | 79,647.5 ms (3.758x) | 154.2 / 884.6 | **[NO-GO]** |
| XNNPACK+CPU (tuned: `ORT=1`, `allow_spinning=0`, XNNPACK 2T) | 4,409.4 | 13,976.9 | 11,613.1 ms (2.058x) | 22,901.6 ms (2.033x) | 179,806.1 ms (8.485x) | 212.5 / 617.7 | **[NO-GO]** |
| XNNPACK+CPU (tuned: `ORT=1`, `allow_spinning=0`, XNNPACK 4T) | 2,969.4 | 21,057.5 | 25,623.5 ms (4.542x) | 63,510.4 ms (5.637x) | 160,744.8 ms (7.585x) | 422.9 / 617.7 | **[NO-GO]** |

**Rejected Paths & Root Causes**:
- **CPU `intraOp=4`**: Added `+138.5 MB` Peak RSS (`+18.2%`) and `+52.1 MB` Curr RSS while making Short `2.0%` slower and Long only `2.3%` faster. Android stays capped at `intraOp=2`.
- **NNAPI+CPU (`[NO-GO]`)**: Fails deterministically during `createSession` with `AddNnapiSplit count [0] does not evenly divide dimension 1 [256]`.
- **XNNPACK+CPU (`[NO-GO]`)**: Even with proper ORT tuning (`intraOp=1`, `session.intra_op.allow_spinning="0"`, dedicated XNNPACK `intra_op_num_threads`), Kokoro's INT8 graph falls back across partition boundaries and regresses Long latency by **2.20x** (untuned), **4.96x** (tuned 2 threads), and **4.43x** (tuned 4 threads) relative to CPU `intraOp=2`.

---

## Linux Piper Isolated (`ORT 1.18.1`, 4 Cores)

| Configuration | Cold Init (ms) | First Infer (ms) | Short (ms / RTF) | Medium (ms / RTF) | Long (ms / RTF) | Curr / Peak RSS (MB) | Status |
| :--- | ---: | ---: | :--- | :--- | :--- | ---: | :--- |
| `ORT_DISABLE_ALL`, ORT default (Baseline) | 1,700.2 | 718.1 | 797.9 ms (0.245x) | 1,645.2 ms (0.212x) | 3,036.1 ms (0.206x) | 330.3 / 569.1 | Baseline |
| `ORT_ENABLE_ALL`, ORT default | 1,992.9 | 675.7 | 642.3 ms (0.198x) | 1,474.9 ms (0.192x) | 3,095.9 ms (0.210x) | 333.9 / 568.9 | Tested |
| `ORT_ENABLE_ALL`, `intraOp=1` (old auto), `interOp=1` | 1,855.8 | 952.4 | 841.6 ms (0.260x) | 2,066.8 ms (0.262x) | 4,083.1 ms (0.272x) | 337.4 / 575.6 | Tested |
| `ORT_ENABLE_ALL`, `intraOp=2`, `interOp=1` | 1,932.6 | 639.0 | 571.8 ms (0.182x) | 1,515.6 ms (0.190x) | 2,937.6 ms (0.199x) | 329.8 / 566.3 | Tested |
| **`ORT_ENABLE_EXTENDED`, `intraOp=2`, `interOp=1`** | **1,345.2** | **542.7** | **501.6 ms (0.156x)** | **1,368.4 ms (0.173x)** | **2,815.2 ms (0.187x)** | **332.0 / 572.0** | **[NEW DEFAULT]** |

**Key Findings**:
- **vs `ORT_DISABLE_ALL` baseline**: `ORT_ENABLE_EXTENDED` + `intraOp=2, interOp=1` reduced Cold Init by **20.9%**, First Infer by **24.4%**, Short latency by **37.1%**, Medium latency by **16.8%**, and Long latency by **7.3%**, with negligible RSS delta (`+1.7 MB` Curr, `+2.9 MB` Peak).
- **vs `ORT_ENABLE_ALL` at `intraOp=1` (old 4-core auto)**: `ORT_ENABLE_EXTENDED` + `intraOp=2` is **31.1% to 40.4% faster** across Long (`-31.1%`), Medium (`-33.8%`), and Short (`-40.4%`), and **43.0% faster** on First Infer.
- **vs `ORT_ENABLE_ALL` at `intraOp=2`**: `ORT_ENABLE_EXTENDED` cut Cold Init by **30.4%** (`1,932.6 ms` to `1,345.2 ms`) while also beating `ORT_ENABLE_ALL` on Short (`-12.3%`), Medium (`-9.7%`), and Long (`-4.2%`).

---

## Android Piper Isolated (`ORT 1.23.0`, 8 Cores `big.LITTLE`)

| Configuration | Cold Init (ms) | First Infer (ms) | Short (ms / RTF) | Medium (ms / RTF) | Long (ms / RTF) | Curr / Peak RSS (MB) | Status |
| :--- | ---: | ---: | :--- | :--- | :--- | ---: | :--- |
| `ORT_DISABLE_ALL`, ORT default (Baseline) | 2,123.0 | 735.7 | 735.0 ms (0.224x) | 1,395.9 ms (0.179x) | 2,720.5 ms (0.183x) | 662.4 / 686.1 | Baseline |
| `ORT_ENABLE_ALL`, ORT default | 1,955.9 | 750.0 | 708.6 ms (0.216x) | 1,380.3 ms (0.177x) | 2,693.4 ms (0.181x) | 547.2 / 686.1 | Tested |
| `ORT_ENABLE_ALL`, `intraOp=2` (auto), `interOp=1` | 2,027.5 | 648.2 | 620.7 ms (0.189x) | 1,392.1 ms (0.178x) | 2,805.7 ms (0.189x) | 541.4 / 686.1 | Tested |
| `ORT_ENABLE_ALL`, `intraOp=4`, `interOp=1` | 1,987.1 | 651.1 | 708.0 ms (0.215x) | 1,429.3 ms (0.183x) | 2,696.4 ms (0.182x) | 528.7 / 686.1 | Tested |
| **`ORT_ENABLE_EXTENDED`, `intraOp=2` (auto), `interOp=1`** | **1,841.3** | **649.8** | **601.2 ms (0.192x)** | **1,376.4 ms (0.176x)** | **2,854.0 ms (0.191x)** | **536.3 / 699.8** | **[NEW DEFAULT]** |

**Key Findings**:
- **vs `ORT_DISABLE_ALL` baseline**: `ORT_ENABLE_EXTENDED` + `intraOp=2, interOp=1` cut Cold Init by **13.3%**, First Infer by **11.7%**, Short latency by **18.2%**, Medium latency by **1.4%**, and steady-state Curr RSS by **19.0%** (`-126.1 MB`, from `662.4 MB` to `536.3 MB`). Long latency was `+4.9%` (`0.191x` vs `0.183x`), remaining well below `0.20x` real-time.
- `intraOp=4` regressed Short (`708.0 ms` vs `601.2 ms`) and Medium (`1,429.3 ms` vs `1,376.4 ms`) on `big.LITTLE`, confirming `intraOp=2` as the right cap on Android.

---

## Decisions & Phase 2 Outlook

### Locked-In Phase 1 Production Defaults

| Subsystem | Desktop (Linux / Windows) | Android (`arm64`) |
| :--- | :--- | :--- |
| **Desktop ORT Threading** | Dedicated native FIFO worker queue (zero UI thread freeze) | Native async executor |
| **Memory Arena** | `useArena: false` (Kokoro) and `DisableCpuMemArena()` (Piper) | `useArena: false` (Kokoro) and `DisableCpuMemArena()` (Piper) |
| **`computeOnnxThreadConfig()`** | `<= 3` cores: `1`; `4` cores: `2`; `5-8` cores: `cores - 3`; `> 8` cores: `(cores - 4).clamp(4, 6)`; `interOp=1` | `<= 4` cores: `1`; `> 4` cores: `2` (`big.LITTLE` cap); `interOp=1` |
| **Kokoro Execution Provider** | CPU EP | CPU EP (NNAPI and XNNPACK rejected for INT8 Kokoro) |
| **Piper Session Options** | `computeOnnxThreadConfig()` + `ORT_ENABLE_EXTENDED` | `computeOnnxThreadConfig()` + `ORT_ENABLE_EXTENDED` |
| **Benchmark Harness Defaults** | Aligned to production (`Auto` threads, Piper `ORT_ENABLE_EXTENDED`); `disable_all` and `ort_default` remain selectable for A/B testing | Same |

### Phase 2 Outlook
- **ONNX Runtime `v1.32.0` Upgrade** (latest Nov 2026 release): Unify desktop and Android onto ONNX Runtime `v1.32.0` to evaluate newer INT8/FP32 CPU kernels and runtime improvements across both Kokoro and Piper.
- **WebGPU Plugin EP `v0.6.0` Exploration** (matched to ORT `v1.32.0`; minimum ORT core `1.24.4`): Evaluate GPU-accelerated Kokoro synthesis via the ONNX Runtime WebGPU Plugin Execution Provider on supported desktop and mobile GPUs.
