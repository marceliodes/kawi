import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:piper_tts/piper_tts.dart';

import '../../../core/utils/app_data_directory.dart';
import '../models/tts_models.dart';
import '../services/kokoro_model_storage.dart';
import '../services/onnx_thread_profiler.dart';
import '../services/tts_engine_bridge.dart';
import '../services/voice_manager_service.dart';

/// Report boundary markers for automated stdout/logcat parsing.
const String kBenchmarkReportStartMarker =
    '========== KAWI TTS BENCHMARK REPORT START ==========';
const String kBenchmarkReportEndMarker =
    '=========== KAWI TTS BENCHMARK REPORT END ===========';

/// A single sentence in the fixed TTS benchmark corpus.
@immutable
class BenchmarkSentence {
  const BenchmarkSentence({
    required this.id,
    required this.label,
    required this.text,
    required this.wordCount,
  });

  final String id;
  final String label;
  final String text;
  final int wordCount;
}

/// Fixed 3-sentence English e-book prose corpus (10 / 25 / 50 words).
const List<BenchmarkSentence> kTtsBenchmarkCorpus = [
  BenchmarkSentence(
    id: 'short',
    label: 'Short',
    text: 'The lantern flickered once before the narrow hallway went dark.',
    wordCount: 10,
  ),
  BenchmarkSentence(
    id: 'medium',
    label: 'Medium',
    text:
        'Outside the study window, steady rain tapped against the slate roof '
        'while Margaret turned another brittle page of the old ledger and '
        'paused to listen.',
    wordCount: 25,
  ),
  BenchmarkSentence(
    id: 'long',
    label: 'Long',
    text:
        'By the time the morning train reached the valley station, mist still '
        'clung to the orchard fences, and the few passengers stepping onto the '
        'wet platform pulled their coats tight against the chill before '
        'hurrying toward the warm golden lamps of the quiet waiting room just '
        'across the cobblestone square.',
    wordCount: 50,
  ),
];

/// Classic-literature-style 135-word multi-clause stress sentence exercising
/// semicolon, colon, em-dash, comma, and abbreviation (`Dr.`, `Mr.`) splitting.
const BenchmarkSentence kStressLongSentence = BenchmarkSentence(
  id: 'stress_135',
  label: 'Stress (135 words)',
  text:
      'When Dr. Hawthorne finally reached the summit of the old coastal ridge, '
      'the sea fog had retreated far beyond the stone breakwater; yet down in '
      'the quiet harbor, where the wooden fishing boats rocked gently beneath '
      'amber lanterns, Mr. Vance stood beside the weathered quay, listening — '
      'as he had listened every autumn since his youth — to the slow, measured '
      'tolling of the chapel bell: a sound neither joyful nor mournful, merely '
      'patient, as though the town itself understood that the long storm had '
      'passed, that the sailors who lingered past dusk would find their '
      'moorings safely by the pale glimmer of the lighthouse, and that '
      'tomorrow, despite the tattered rigging and the salt-stained shutters '
      'clinging tightly to the steep gables, warm ordinary morning life would '
      'quietly return once more to the narrow crooked cobblestone lanes.',
  wordCount: 135,
);

/// 30 varied consecutive English sentences for memory-creep soak verification.
const List<String> kStressSoakSentences = [
  'The clock on the mantelpiece struck seven with a clear silver note.',
  'Outside the parlor window, early clouds drifted steadily across the pale winter sky.',
  'Clara folded her letter twice and slipped it neatly beneath the brass paperweight.',
  '“Are you certain the coach leaves before noon?” asked Thomas from the doorway.',
  '“Yes, provided the bridge road is dry,” she answered, reaching for her woolen cloak.',
  'By the time they stepped into the courtyard, a sharp breeze rattled the ivy.',
  'Two sparrows darted from the garden wall and vanished into the cedar hedge.',
  'Across the square, shutters swung open one by one as the baker lit his ovens.',
  'A faint scent of toasted rye and cedar smoke lingered along the narrow lane.',
  'Dr. Mercer met them near the fountain, carrying a worn leather satchel under one arm.',
  'He nodded briefly toward the station road, noting that the morning train ran early.',
  'The luggage cart creaked past with iron-rimmed wheels echoing against damp cobbles.',
  'Pigeons scattered upward in a sudden clap of gray wings above the timber arcade.',
  'When the travelers paused to catch their breath, distant bells rang from the hill.',
  '“We should keep moving before the mist rolls back,” murmured Thomas quietly.',
  'They followed the curved embankment where reeds bent low beside the dark canal.',
  'An old bargeman tipped his cap while guiding his flat boat beneath the stone arch.',
  'Sunlight broke briefly through the overcast, gilding the rooftops in pale copper.',
  'Clara smiled and remarked that the weather always relented once bags were packed.',
  'At the crossing gate, a small boy counted passing timber wagons with earnest focus.',
  'The station awning smelled of damp canvas, coal dust, and freshly spilled tea.',
  'Mr. Hale waited by the ticket booth, checking his pocket watch every half minute.',
  '“Seats are open in the third carriage,” he called, waving toward the platform.',
  'Steam curled upward in thick white ribbons around the iron pillars of the roof.',
  'Passengers traded brief farewells before stepping carefully onto the polished boards.',
  'The whistle sounded twice, bright and insistent against the murmur of the crowd.',
  'With a gentle shudder of couplings, the engine eased forward past the water tower.',
  'Brick cottages gave way to wet pastures lined with bare hawthorn hedges.',
  'Inside the quiet compartment, Clara opened her notebook and began a fresh page.',
  'The steady rhythm of the rails carried them onward toward the valley by midday.',
];

/// Threading strategy for Piper ONNX Runtime sessions in the benchmark harness.
enum PiperThreadMode {
  /// Keep ONNX Runtime's built-in default thread counts (`intraOp=0, interOp=0`).
  ortDefault,

  /// Use `computeOnnxThreadConfig()` (`intraOp=auto, interOp=1`).
  autoProfiled,

  /// Use an explicit intra-op thread count (`intraOp=N, interOp=1`).
  explicit,
}

/// Compile-time and runtime configuration for the TTS benchmark harness.
@immutable
class TtsBenchmarkConfig {
  const TtsBenchmarkConfig({
    required this.engines,
    required this.providers,
    required this.providersRaw,
    required this.threadsOverride,
    required this.runsPerSentence,
    required this.autoExit,
    required this.autoDownload,
    required this.kokoroModelPathOverride,
    required this.piperModelPathOverride,
    this.xnnpackTuned = true,
    this.webGpuOptions,
    this.kokoroMemPattern,
    this.piperGraphOptLevel = PiperGraphOptimizationLevel.extended,
    this.piperThreadMode = PiperThreadMode.autoProfiled,
    this.piperThreadsOverride,
    this.includeStressSoak = false,
  });

  factory TtsBenchmarkConfig.fromEnvironment() {
    const enginesRaw = String.fromEnvironment(
      'BENCH_ENGINES',
      defaultValue: 'kokoro,piper',
    );
    const providersRaw = String.fromEnvironment(
      'BENCH_PROVIDERS',
      defaultValue: 'cpu',
    );
    const threadsRaw = int.fromEnvironment('BENCH_THREADS');
    const runsRaw = int.fromEnvironment('BENCH_RUNS', defaultValue: 3);
    const autoExit = bool.fromEnvironment('BENCH_AUTO_EXIT');
    const autoDownload = bool.fromEnvironment('BENCH_AUTO_DOWNLOAD');
    const includeStressSoak = bool.fromEnvironment('BENCH_STRESS_SOAK');
    const kokoroPath = String.fromEnvironment('BENCH_KOKORO_MODEL_PATH');
    const piperPath = String.fromEnvironment('BENCH_PIPER_MODEL_PATH');
    const xnnpackTuned = bool.fromEnvironment(
      'BENCH_XNNPACK_TUNED',
      defaultValue: true,
    );
    const webGpuOptionsRaw = String.fromEnvironment('BENCH_WEBGPU_OPTIONS');
    const kokoroMemPatternRaw = String.fromEnvironment(
      'BENCH_KOKORO_MEM_PATTERN',
    );
    const piperOptRaw = String.fromEnvironment(
      'BENCH_PIPER_OPT_LEVEL',
      defaultValue: 'extended',
    );
    const piperThreadsRaw = String.fromEnvironment('BENCH_PIPER_THREADS');

    final threadsOverride = threadsRaw > 0 ? threadsRaw : null;
    final piperThreads = parsePiperThreadSelection(
      piperThreadsRaw: piperThreadsRaw,
      globalThreadsOverride: threadsOverride,
    );

    return TtsBenchmarkConfig(
      engines: parseBenchmarkEngines(enginesRaw),
      providers: parseBenchmarkProviders(providersRaw),
      providersRaw: providersRaw.trim().isEmpty ? 'cpu' : providersRaw.trim(),
      threadsOverride: threadsOverride,
      runsPerSentence: runsRaw < 1 ? 1 : runsRaw,
      autoExit: autoExit,
      autoDownload: autoDownload,
      kokoroModelPathOverride: kokoroPath.trim().isEmpty
          ? null
          : kokoroPath.trim(),
      piperModelPathOverride: piperPath.trim().isEmpty
          ? null
          : piperPath.trim(),
      // ignore: avoid_redundant_argument_values
      xnnpackTuned: xnnpackTuned,
      webGpuOptions: parseWebGpuOptions(webGpuOptionsRaw),
      kokoroMemPattern: parseKokoroMemPattern(kokoroMemPatternRaw),
      piperGraphOptLevel: parsePiperOptLevel(piperOptRaw),
      piperThreadMode: piperThreads.mode,
      piperThreadsOverride: piperThreads.explicitThreads,
      includeStressSoak: includeStressSoak,
    );
  }

  final List<TtsEngineType> engines;
  final List<OrtProvider> providers;
  final String providersRaw;
  final int? threadsOverride;
  final int runsPerSentence;
  final bool autoExit;
  final bool autoDownload;
  final String? kokoroModelPathOverride;
  final String? piperModelPathOverride;
  final bool xnnpackTuned;
  final Map<String, String>? webGpuOptions;
  final bool? kokoroMemPattern;
  final PiperGraphOptimizationLevel piperGraphOptLevel;
  final PiperThreadMode piperThreadMode;
  final int? piperThreadsOverride;
  final bool includeStressSoak;

  TtsBenchmarkConfig copyWith({
    List<TtsEngineType>? engines,
    List<OrtProvider>? providers,
    String? providersRaw,
    int? threadsOverride,
    bool clearThreadsOverride = false,
    int? runsPerSentence,
    bool? autoExit,
    bool? autoDownload,
    String? kokoroModelPathOverride,
    String? piperModelPathOverride,
    bool? xnnpackTuned,
    Map<String, String>? webGpuOptions,
    bool clearWebGpuOptions = false,
    bool? kokoroMemPattern,
    bool clearKokoroMemPattern = false,
    PiperGraphOptimizationLevel? piperGraphOptLevel,
    PiperThreadMode? piperThreadMode,
    int? piperThreadsOverride,
    bool clearPiperThreadsOverride = false,
    bool? includeStressSoak,
  }) {
    return TtsBenchmarkConfig(
      engines: engines ?? this.engines,
      providers: providers ?? this.providers,
      providersRaw: providersRaw ?? this.providersRaw,
      threadsOverride: clearThreadsOverride
          ? null
          : (threadsOverride ?? this.threadsOverride),
      runsPerSentence: runsPerSentence ?? this.runsPerSentence,
      autoExit: autoExit ?? this.autoExit,
      autoDownload: autoDownload ?? this.autoDownload,
      kokoroModelPathOverride:
          kokoroModelPathOverride ?? this.kokoroModelPathOverride,
      piperModelPathOverride:
          piperModelPathOverride ?? this.piperModelPathOverride,
      xnnpackTuned: xnnpackTuned ?? this.xnnpackTuned,
      webGpuOptions: clearWebGpuOptions
          ? null
          : (webGpuOptions ?? this.webGpuOptions),
      kokoroMemPattern: clearKokoroMemPattern
          ? null
          : (kokoroMemPattern ?? this.kokoroMemPattern),
      piperGraphOptLevel: piperGraphOptLevel ?? this.piperGraphOptLevel,
      piperThreadMode: piperThreadMode ?? this.piperThreadMode,
      piperThreadsOverride: clearPiperThreadsOverride
          ? null
          : (piperThreadsOverride ?? this.piperThreadsOverride),
      includeStressSoak: includeStressSoak ?? this.includeStressSoak,
    );
  }
}

/// Resolved Kokoro ONNX Runtime session configuration for a benchmark run.
@immutable
class ResolvedKokoroSessionConfig {
  const ResolvedKokoroSessionConfig({
    required this.providers,
    required this.ortIntraOpThreads,
    required this.ortInterOpThreads,
    required this.xnnpackTunedActive,
    required this.providerOptions,
    required this.sessionConfigEntries,
    this.enableMemPattern,
    this.memPatternSummary,
    required this.effectiveProviderSummary,
    required this.effectiveThreadSummary,
    required this.providerOptionsSummary,
    required this.sessionConfigSummary,
  });

  final List<OrtProvider> providers;
  final int ortIntraOpThreads;
  final int ortInterOpThreads;
  final bool xnnpackTunedActive;
  final Map<String, Map<String, String>>? providerOptions;
  final Map<String, String>? sessionConfigEntries;
  final bool? enableMemPattern;
  final String? memPatternSummary;
  final String effectiveProviderSummary;
  final String effectiveThreadSummary;
  final String providerOptionsSummary;
  final String sessionConfigSummary;
}

/// Parses `--dart-define=BENCH_KOKORO_MEM_PATTERN` (`default|on|off`).
bool? parseKokoroMemPattern(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'on':
    case 'true':
    case '1':
    case 'enabled':
      return true;
    case 'off':
    case 'false':
    case '0':
    case 'disabled':
      return false;
    case '':
    case 'default':
    case 'ort_default':
    case 'auto':
    default:
      return null;
  }
}

/// Formats `enableMemPattern` deterministically for logs and reports.
String formatKokoroMemPatternSummary(bool? value, {bool? isAndroid}) {
  final effectiveIsAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid);
  if (value == null) {
    return effectiveIsAndroid ? 'default (OFF)' : 'default (ON)';
  }
  return value ? 'ON' : 'OFF';
}

/// Tuned WebGPU EP provider options A/B-tested against default empty options.
const Map<String, String> kTunedWebGpuOptions = {
  'preferredLayout': 'NHWC',
  'validationMode': 'disabled',
};

/// Parses comma-separated `key=value` entries for `--dart-define=BENCH_WEBGPU_OPTIONS`.
Map<String, String>? parseWebGpuOptions(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final parsed = <String, String>{};
  for (final pair in trimmed.split(',')) {
    final eq = pair.indexOf('=');
    if (eq <= 0 || eq >= pair.length - 1) continue;
    final key = pair.substring(0, eq).trim();
    final value = pair.substring(eq + 1).trim();
    if (key.isNotEmpty && value.isNotEmpty) {
      parsed[key] = value;
    }
  }
  return parsed.isEmpty ? null : Map<String, String>.unmodifiable(parsed);
}

/// Formats nested provider options deterministically for Markdown reports.
String formatProviderOptionsSummary(
  Map<String, Map<String, String>>? providerOptions,
) {
  if (providerOptions == null || providerOptions.isEmpty) return 'none';
  final parts = <String>[];
  for (final entry in providerOptions.entries) {
    final inner = entry.value.entries
        .map((kv) => '${kv.key}: ${kv.value}')
        .join(', ');
    parts.add('${entry.key}: {$inner}');
  }
  return '{${parts.join('; ')}}';
}

/// Formats session config entries deterministically for Markdown reports.
String formatSessionConfigSummary(Map<String, String>? sessionConfigEntries) {
  if (sessionConfigEntries == null || sessionConfigEntries.isEmpty) {
    return 'none';
  }
  final parts = sessionConfigEntries.entries
      .map((kv) => '${kv.key}: ${kv.value}')
      .join(', ');
  return '{$parts}';
}

/// Resolves the effective ONNX Runtime session options for a Kokoro benchmark.
///
/// When [OrtProvider.XNNPACK] is selected and [TtsBenchmarkConfig.xnnpackTuned]
/// is enabled, orders [OrtProvider.XNNPACK] strictly before [OrtProvider.CPU],
/// pins ORT `intraOpNumThreads = 1`, disables intra-op spin-waiting
/// (`session.intra_op.allow_spinning = "0"`), and assigns the selected thread
/// count to XNNPACK's `intra_op_num_threads` provider option.
ResolvedKokoroSessionConfig resolveKokoroSessionConfig({
  required TtsBenchmarkConfig config,
  required OnnxThreadConfig defaultThreads,
  bool? isAndroid,
}) {
  final effectiveIsAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid);
  final targetThreads =
      config.threadsOverride ?? defaultThreads.intraOpNumThreads;
  final threadOrigin = config.threadsOverride != null ? 'override' : 'auto';
  final hasXnnpack = config.providers.contains(OrtProvider.XNNPACK);
  final hasWebGpu =
      config.providers.contains(OrtProvider.WEBGPU) ||
      config.providers.contains(OrtProvider.WEB_GPU);
  final memPatternSummary = config.kokoroMemPattern != null
      ? (config.kokoroMemPattern! ? 'ON' : 'OFF')
      : (effectiveIsAndroid ? 'OFF (auto)' : null);
  final memPatternSuffix = memPatternSummary != null
      ? '; memPattern=$memPatternSummary'
      : '';

  if (hasXnnpack && config.xnnpackTuned) {
    final orderedProviders = <OrtProvider>[
      OrtProvider.XNNPACK,
      for (final p in config.providers)
        if (p != OrtProvider.XNNPACK && p != OrtProvider.CPU) p,
      OrtProvider.CPU,
    ];
    final providerOptions = <String, Map<String, String>>{
      OrtProvider.XNNPACK.name: {'intra_op_num_threads': '$targetThreads'},
    };
    const sessionConfigEntries = <String, String>{
      'session.intra_op.allow_spinning': '0',
    };
    final providerOptsSummary = formatProviderOptionsSummary(providerOptions);
    final sessionCfgSummary = formatSessionConfigSummary(sessionConfigEntries);

    return ResolvedKokoroSessionConfig(
      providers: orderedProviders,
      ortIntraOpThreads: 1,
      ortInterOpThreads: 1,
      xnnpackTunedActive: true,
      providerOptions: providerOptions,
      sessionConfigEntries: sessionConfigEntries,
      enableMemPattern: config.kokoroMemPattern,
      memPatternSummary: memPatternSummary,
      effectiveProviderSummary:
          '${orderedProviders.map((p) => p.name).join('+')} (tuned)',
      effectiveThreadSummary:
          'ORT intraOp=1, interOp=1; '
          'providerOptions=$providerOptsSummary ($threadOrigin); '
          'sessionConfig=$sessionCfgSummary$memPatternSuffix',
      providerOptionsSummary: providerOptsSummary,
      sessionConfigSummary: sessionCfgSummary,
    );
  }

  if (hasWebGpu) {
    final primaryWebGpu = config.providers.contains(OrtProvider.WEBGPU)
        ? OrtProvider.WEBGPU
        : OrtProvider.WEB_GPU;
    final orderedProviders = <OrtProvider>[
      primaryWebGpu,
      for (final p in config.providers)
        if (p != OrtProvider.WEBGPU &&
            p != OrtProvider.WEB_GPU &&
            p != OrtProvider.CPU)
          p,
      OrtProvider.CPU,
    ];
    final hasWebGpuOpts =
        config.webGpuOptions != null && config.webGpuOptions!.isNotEmpty;
    final providerOptions = hasWebGpuOpts
        ? <String, Map<String, String>>{
            primaryWebGpu.name: Map<String, String>.from(config.webGpuOptions!),
          }
        : null;
    final providerOptsSummary = formatProviderOptionsSummary(providerOptions);
    final providerNames = orderedProviders.map((p) => p.name).join('+');
    final threadPrefix =
        'intraOp=$targetThreads${config.threadsOverride != null ? ' (override)' : ''}, interOp=1';

    return ResolvedKokoroSessionConfig(
      providers: orderedProviders,
      ortIntraOpThreads: targetThreads,
      ortInterOpThreads: 1,
      xnnpackTunedActive: false,
      providerOptions: providerOptions,
      sessionConfigEntries: null,
      enableMemPattern: config.kokoroMemPattern,
      memPatternSummary: memPatternSummary,
      effectiveProviderSummary: providerNames,
      effectiveThreadSummary:
          '$threadPrefix; providerOptions=$providerOptsSummary$memPatternSuffix',
      providerOptionsSummary: providerOptsSummary,
      sessionConfigSummary: 'none',
    );
  }

  final providerNames = config.providers.map((p) => p.name).join('+');
  final providerSummary = hasXnnpack
      ? '$providerNames (untuned)'
      : providerNames;
  final threadSummary = hasXnnpack
      ? 'intraOp=$targetThreads${config.threadsOverride != null ? ' (override)' : ''}, interOp=1; '
            'providerOptions=none; sessionConfig=none$memPatternSuffix'
      : 'intraOp=$targetThreads${config.threadsOverride != null ? ' (override)' : ''}, interOp=1$memPatternSuffix';

  return ResolvedKokoroSessionConfig(
    providers: config.providers,
    ortIntraOpThreads: targetThreads,
    ortInterOpThreads: 1,
    xnnpackTunedActive: false,
    providerOptions: null,
    sessionConfigEntries: null,
    enableMemPattern: config.kokoroMemPattern,
    memPatternSummary: memPatternSummary,
    effectiveProviderSummary: providerSummary,
    effectiveThreadSummary: threadSummary,
    providerOptionsSummary: 'none',
    sessionConfigSummary: 'none',
  );
}

/// Resolved Piper ONNX Runtime session configuration for a benchmark run.
@immutable
class ResolvedPiperSessionConfig {
  const ResolvedPiperSessionConfig({
    required this.intraOpThreads,
    required this.interOpThreads,
    required this.graphOptimizationLevel,
    required this.effectiveProviderSummary,
    required this.effectiveThreadSummary,
    required this.threadSummaryOnly,
    required this.graphOptSummary,
  });

  final int intraOpThreads;
  final int interOpThreads;
  final PiperGraphOptimizationLevel graphOptimizationLevel;
  final String effectiveProviderSummary;
  final String effectiveThreadSummary;
  final String threadSummaryOnly;
  final String graphOptSummary;
}

/// Parses `BENCH_PIPER_OPT_LEVEL` values into [PiperGraphOptimizationLevel].
///
/// Defaults to [PiperGraphOptimizationLevel.extended] (`ORT_ENABLE_EXTENDED`)
/// to match the production Piper default when omitted or unrecognized.
PiperGraphOptimizationLevel parsePiperOptLevel(String raw) {
  final normalized = raw.trim().toLowerCase().replaceAll('-', '_');
  return switch (normalized) {
    'disable_all' || 'ort_disable_all' || 'disable' || '0' =>
      PiperGraphOptimizationLevel.disableAll,
    'basic' || 'enable_basic' || 'ort_enable_basic' || '1' =>
      PiperGraphOptimizationLevel.basic,
    'all' || 'enable_all' || 'ort_enable_all' || '99' =>
      PiperGraphOptimizationLevel.all,
    'extended' || 'enable_extended' || 'ort_enable_extended' || '2' || _ =>
      PiperGraphOptimizationLevel.extended,
  };
}

/// Parses `BENCH_PIPER_THREADS` (with fallback to `BENCH_THREADS`) into a
/// [PiperThreadMode] and optional explicit thread count.
///
/// Defaults to [PiperThreadMode.autoProfiled] (`computeOnnxThreadConfig()`)
/// when neither `BENCH_PIPER_THREADS` nor `BENCH_THREADS` is set.
({PiperThreadMode mode, int? explicitThreads}) parsePiperThreadSelection({
  required String piperThreadsRaw,
  required int? globalThreadsOverride,
}) {
  final normalized = piperThreadsRaw.trim().toLowerCase().replaceAll('-', '_');
  if (normalized.isNotEmpty) {
    if (normalized == 'ort_default' ||
        normalized == 'default' ||
        normalized == '0') {
      return (mode: PiperThreadMode.ortDefault, explicitThreads: null);
    }
    if (normalized == 'auto' || normalized == 'profiled') {
      return (mode: PiperThreadMode.autoProfiled, explicitThreads: null);
    }
    final parsed = int.tryParse(normalized);
    if (parsed != null && parsed > 0) {
      return (mode: PiperThreadMode.explicit, explicitThreads: parsed);
    }
  }
  if (globalThreadsOverride != null && globalThreadsOverride > 0) {
    return (
      mode: PiperThreadMode.explicit,
      explicitThreads: globalThreadsOverride,
    );
  }
  return (mode: PiperThreadMode.autoProfiled, explicitThreads: null);
}

/// Resolves the effective ONNX Runtime session options for a Piper benchmark.
ResolvedPiperSessionConfig resolvePiperSessionConfig({
  required TtsBenchmarkConfig config,
  required OnnxThreadConfig defaultThreads,
}) {
  final opt = config.piperGraphOptLevel;
  late final int intraOp;
  late final int interOp;
  late final String threadOnly;

  switch (config.piperThreadMode) {
    case PiperThreadMode.ortDefault:
      intraOp = 0;
      interOp = 0;
      threadOnly = 'ORT default threads';
    case PiperThreadMode.autoProfiled:
      intraOp = defaultThreads.intraOpNumThreads;
      interOp = defaultThreads.interOpNumThreads;
      threadOnly = 'intraOp=$intraOp (auto), interOp=$interOp';
    case PiperThreadMode.explicit:
      final target =
          config.piperThreadsOverride ??
          config.threadsOverride ??
          defaultThreads.intraOpNumThreads;
      intraOp = target;
      interOp = 1;
      threadOnly = 'intraOp=$intraOp (override), interOp=$interOp';
  }

  return ResolvedPiperSessionConfig(
    intraOpThreads: intraOp,
    interOpThreads: interOp,
    graphOptimizationLevel: opt,
    effectiveProviderSummary: 'CPU (Piper FFI)',
    effectiveThreadSummary: '$threadOnly, ${opt.ortName}',
    threadSummaryOnly: threadOnly,
    graphOptSummary: opt.ortName,
  );
}

/// Builds an ONNX Runtime provider fallback chain for a selected primary EP.
///
/// Selecting a non-CPU accelerator (e.g., XNNPACK or NNAPI) appends
/// [OrtProvider.CPU] so any unsupported ops fall back cleanly to CPU.
List<OrtProvider> buildProviderFallbackChain(OrtProvider primary) {
  if (primary == OrtProvider.CPU) {
    return const [OrtProvider.CPU];
  }
  return [primary, OrtProvider.CPU];
}

/// Parses comma-separated engine names (e.g. `kokoro,piper`).
List<TtsEngineType> parseBenchmarkEngines(String raw) {
  final result = <TtsEngineType>[];
  for (final token in raw.split(',')) {
    final normalized = token.trim().toLowerCase();
    if (normalized.isEmpty) continue;
    switch (normalized) {
      case 'kokoro':
        if (!result.contains(TtsEngineType.kokoro)) {
          result.add(TtsEngineType.kokoro);
        }
      case 'piper':
        if (!result.contains(TtsEngineType.piper)) {
          result.add(TtsEngineType.piper);
        }
    }
  }
  return result.isEmpty
      ? const [TtsEngineType.kokoro, TtsEngineType.piper]
      : result;
}

/// Parses comma-separated ONNX Runtime provider names (e.g. `xnnpack,cpu`).
List<OrtProvider> parseBenchmarkProviders(String raw) {
  final result = <OrtProvider>[];
  for (final token in raw.split(',')) {
    final normalized = token.trim().toLowerCase().replaceAll('-', '_');
    if (normalized.isEmpty) continue;
    final provider = switch (normalized) {
      'cpu' => OrtProvider.CPU,
      'xnnpack' => OrtProvider.XNNPACK,
      'nnapi' => OrtProvider.NNAPI,
      'qnn' => OrtProvider.QNN,
      'direct_ml' || 'directml' || 'dml' => OrtProvider.DIRECT_ML,
      'web_gpu' || 'webgpu' => OrtProvider.WEBGPU,
      'cuda' => OrtProvider.CUDA,
      'core_ml' || 'coreml' => OrtProvider.CORE_ML,
      'tensor_rt' || 'tensorrt' || 'trt' => OrtProvider.TENSOR_RT,
      'open_vino' || 'openvino' => OrtProvider.OPEN_VINO,
      'dnnl' => OrtProvider.DNNL,
      'acl' => OrtProvider.ACL,
      'arm_nn' || 'armnn' => OrtProvider.ARM_NN,
      'rocm' => OrtProvider.ROCM,
      _ => null,
    };
    if (provider != null && !result.contains(provider)) {
      result.add(provider);
    }
  }
  return result.isEmpty ? const [OrtProvider.CPU] : result;
}

/// Result of verifying a synthesized audio output for corruption or silence.
@immutable
class AudioSanityResult {
  const AudioSanityResult({
    required this.passed,
    required this.speechDurationMs,
    required this.wavDurationMs,
    required this.sampleCount,
    required this.rms,
    required this.acRms,
    required this.railedRatio,
    required this.nonFiniteCount,
    this.failureReason,
  });

  final bool passed;
  final int speechDurationMs;
  final int wavDurationMs;
  final int sampleCount;
  final double rms;
  final double acRms;
  final double railedRatio;
  final int nonFiniteCount;
  final String? failureReason;
}

/// Validates synthesized WAV audio (and optional raw Float32 samples before WAV
/// encoding) to ensure non-empty, finite, non-silent, non-railed speech output.
AudioSanityResult validateBenchmarkAudio({
  required Uint8List wavBytes,
  Float32List? rawFloatSamples,
  int trailingSilenceMs = kTtsTrailingSilenceMs,
  double minRms = 1e-4,
  double minAcRms = 1e-4,
  double maxRailedRatio = 0.95,
}) {
  var nonFiniteCount = 0;
  if (rawFloatSamples != null) {
    if (rawFloatSamples.isEmpty) {
      return const AudioSanityResult(
        passed: false,
        speechDurationMs: 0,
        wavDurationMs: 0,
        sampleCount: 0,
        rms: 0.0,
        acRms: 0.0,
        railedRatio: 0.0,
        nonFiniteCount: 0,
        failureReason: 'Raw float32 output is empty',
      );
    }
    for (var i = 0; i < rawFloatSamples.length; i++) {
      final s = rawFloatSamples[i];
      if (s.isNaN || s.isInfinite) {
        nonFiniteCount++;
      }
    }
    if (nonFiniteCount > 0) {
      return AudioSanityResult(
        passed: false,
        speechDurationMs: 0,
        wavDurationMs: 0,
        sampleCount: rawFloatSamples.length,
        rms: 0.0,
        acRms: 0.0,
        railedRatio: 0.0,
        nonFiniteCount: nonFiniteCount,
        failureReason: 'Found $nonFiniteCount NaN/Inf raw float32 sample(s)',
      );
    }
  }

  final parsed = _parsePcm16Wav(wavBytes);
  if (parsed == null) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: 0,
      wavDurationMs: 0,
      sampleCount: 0,
      rms: 0.0,
      acRms: 0.0,
      railedRatio: 0.0,
      nonFiniteCount: nonFiniteCount,
      failureReason: 'Invalid or non-PCM16 WAV output (${wavBytes.length} B)',
    );
  }

  final wavDurationMs =
      ((parsed.dataSize / parsed.byteRate) * 1000).round();
  final totalSamples = parsed.dataSize ~/ 2;
  final trailingSamples = trailingSilenceMs > 0
      ? (parsed.sampleRate * trailingSilenceMs / 1000).round() *
            parsed.numChannels
      : 0;
  final activeSamples = totalSamples - trailingSamples;
  final speechDurationMs = math.max(0, wavDurationMs - trailingSilenceMs);

  if (activeSamples <= 0 || speechDurationMs <= 0) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: speechDurationMs,
      wavDurationMs: wavDurationMs,
      sampleCount: math.max(0, activeSamples),
      rms: 0.0,
      acRms: 0.0,
      railedRatio: 0.0,
      nonFiniteCount: nonFiniteCount,
      failureReason:
          'Active speech audio is empty (wav=${wavDurationMs}ms, trailing=${trailingSilenceMs}ms)',
    );
  }

  final view = ByteData.sublistView(
    wavBytes,
    parsed.dataOffset,
    parsed.dataOffset + activeSamples * 2,
  );
  var sum = 0.0;
  var sumSq = 0.0;
  var railedCount = 0;

  for (var i = 0; i < activeSamples; i++) {
    final pcm = view.getInt16(i * 2, Endian.little);
    if (pcm == 32767 || pcm == -32768) {
      railedCount++;
    }
    final norm = pcm / 32768.0;
    sum += norm;
    sumSq += norm * norm;
  }

  final mean = sum / activeSamples;
  final meanSq = sumSq / activeSamples;
  final rms = math.sqrt(meanSq);
  final acVariance = math.max(0.0, meanSq - mean * mean);
  final acRms = math.sqrt(acVariance);
  final railedRatio = railedCount / activeSamples;

  if (rms < minRms) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: speechDurationMs,
      wavDurationMs: wavDurationMs,
      sampleCount: activeSamples,
      rms: rms,
      acRms: acRms,
      railedRatio: railedRatio,
      nonFiniteCount: nonFiniteCount,
      failureReason:
          'Silent output (RMS=${rms.toStringAsExponential(2)} < $minRms)',
    );
  }

  if (acRms < minAcRms) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: speechDurationMs,
      wavDurationMs: wavDurationMs,
      sampleCount: activeSamples,
      rms: rms,
      acRms: acRms,
      railedRatio: railedRatio,
      nonFiniteCount: nonFiniteCount,
      failureReason:
          'Constant DC output (acRMS=${acRms.toStringAsExponential(2)})',
    );
  }

  if (railedRatio >= maxRailedRatio) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: speechDurationMs,
      wavDurationMs: wavDurationMs,
      sampleCount: activeSamples,
      rms: rms,
      acRms: acRms,
      railedRatio: railedRatio,
      nonFiniteCount: nonFiniteCount,
      failureReason:
          'Full-scale clipped/railed output (${(railedRatio * 100).toStringAsFixed(1)}% at ±32767)',
    );
  }

  return AudioSanityResult(
    passed: true,
    speechDurationMs: speechDurationMs,
    wavDurationMs: wavDurationMs,
    sampleCount: activeSamples,
    rms: rms,
    acRms: acRms,
    railedRatio: railedRatio,
    nonFiniteCount: nonFiniteCount,
  );
}

class _Pcm16WavLayout {
  const _Pcm16WavLayout({
    required this.sampleRate,
    required this.numChannels,
    required this.byteRate,
    required this.dataOffset,
    required this.dataSize,
  });

  final int sampleRate;
  final int numChannels;
  final int byteRate;
  final int dataOffset;
  final int dataSize;
}

_Pcm16WavLayout? _parsePcm16Wav(Uint8List bytes) {
  if (bytes.length < 44) return null;
  if (bytes[0] != 0x52 ||
      bytes[1] != 0x49 ||
      bytes[2] != 0x46 ||
      bytes[3] != 0x46 ||
      bytes[8] != 0x57 ||
      bytes[9] != 0x41 ||
      bytes[10] != 0x56 ||
      bytes[11] != 0x45) {
    return null;
  }

  final view = ByteData.sublistView(bytes);
  int? sampleRate;
  int? numChannels;
  int? bitsPerSample;
  int? byteRate;
  int? dataOffset;
  int? dataSize;

  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final chunkSize = view.getUint32(offset + 4, Endian.little);
    final payloadStart = offset + 8;

    if (bytes[offset] == 0x66 &&
        bytes[offset + 1] == 0x6D &&
        bytes[offset + 2] == 0x74 &&
        bytes[offset + 3] == 0x20) {
      if (chunkSize < 16 || payloadStart + 16 > bytes.length) return null;
      final audioFormat = view.getUint16(payloadStart, Endian.little);
      if (audioFormat != 1) return null;
      numChannels = view.getUint16(payloadStart + 2, Endian.little);
      sampleRate = view.getUint32(payloadStart + 4, Endian.little);
      byteRate = view.getUint32(payloadStart + 8, Endian.little);
      bitsPerSample = view.getUint16(payloadStart + 14, Endian.little);
    } else if (bytes[offset] == 0x64 &&
        bytes[offset + 1] == 0x61 &&
        bytes[offset + 2] == 0x74 &&
        bytes[offset + 3] == 0x61) {
      dataOffset = payloadStart;
      final available = bytes.length - payloadStart;
      dataSize = chunkSize <= available ? chunkSize : available;
      if (sampleRate != null && numChannels != null && bitsPerSample != null) {
        break;
      }
    }

    final padded = chunkSize.isOdd ? chunkSize + 1 : chunkSize;
    final nextOffset = payloadStart + padded;
    if (nextOffset <= offset || nextOffset > bytes.length) break;
    offset = nextOffset;
  }

  if (sampleRate == null ||
      sampleRate <= 0 ||
      numChannels == null ||
      numChannels <= 0 ||
      bitsPerSample != 16 ||
      dataOffset == null ||
      dataSize == null ||
      dataSize <= 0) {
    return null;
  }

  final effectiveByteRate = (byteRate != null && byteRate > 0)
      ? byteRate
      : sampleRate * numChannels * 2;
  return _Pcm16WavLayout(
    sampleRate: sampleRate,
    numChannels: numChannels,
    byteRate: effectiveByteRate,
    dataOffset: dataOffset,
    dataSize: dataSize,
  );
}

/// Computes the median of a non-empty list of numbers.
double computeMedian(List<num> values) {
  if (values.isEmpty) return 0.0;
  final sorted = values.map((v) => v.toDouble()).toList()..sort();
  final mid = sorted.length ~/ 2;
  if (sorted.length.isOdd) {
    return sorted[mid];
  }
  return (sorted[mid - 1] + sorted[mid]) / 2.0;
}

/// Computes Real-Time Factor (`synthesisMs / audioDurationMs`).
double computeBenchmarkRtf({
  required double synthesisMs,
  required double audioDurationMs,
}) {
  if (audioDurationMs <= 0) return 0.0;
  return synthesisMs / audioDurationMs;
}

/// Steady-state metrics for a single corpus sentence.
@immutable
class SentenceBenchmarkResult {
  const SentenceBenchmarkResult({
    required this.sentenceId,
    required this.label,
    required this.trialSynthesisMs,
    required this.medianSynthesisMs,
    required this.medianAudioDurationMs,
    required this.rtf,
    required this.sanityPassedCount,
    required this.sanityTotalCount,
    this.sanityFailures = const [],
  });

  final String sentenceId;
  final String label;
  final List<double> trialSynthesisMs;
  final double medianSynthesisMs;
  final double medianAudioDurationMs;
  final double rtf;
  final int sanityPassedCount;
  final int sanityTotalCount;
  final List<String> sanityFailures;
}

/// RSS sample recorded at a checkpoint during the 30-sentence soak loop.
@immutable
class SoakRssSample {
  const SoakRssSample({
    required this.sentenceNumber,
    required this.currentRssMb,
    required this.peakRssMb,
    required this.chunkCount,
  });

  final int sentenceNumber;
  final double currentRssMb;
  final double peakRssMb;
  final int chunkCount;
}

/// Results from the optional 135-word stress sentence + 30-sentence soak test.
@immutable
class StressSoakResult {
  const StressSoakResult({
    required this.longSentenceSynthesisMs,
    required this.longSentenceAudioDurationMs,
    required this.longSentenceChunkCount,
    required this.longSentenceSanityPassed,
    this.longSentenceSanityError,
    required this.longSentenceCurrentRssMb,
    required this.longSentencePeakRssMb,
    required this.soakTotalCount,
    required this.soakSanityPassedCount,
    this.soakSanityFailures = const [],
    required this.soakSamples,
    required this.rssAfterDisposeMb,
  });

  final double longSentenceSynthesisMs;
  final double longSentenceAudioDurationMs;
  final int longSentenceChunkCount;
  final bool longSentenceSanityPassed;
  final String? longSentenceSanityError;
  final double longSentenceCurrentRssMb;
  final double longSentencePeakRssMb;
  final int soakTotalCount;
  final int soakSanityPassedCount;
  final List<String> soakSanityFailures;
  final List<SoakRssSample> soakSamples;
  final double rssAfterDisposeMb;

  double get longSentenceRtf => computeBenchmarkRtf(
    synthesisMs: longSentenceSynthesisMs,
    audioDurationMs: longSentenceAudioDurationMs,
  );

  int get totalSanityPassed =>
      (longSentenceSanityPassed ? 1 : 0) + soakSanityPassedCount;

  int get totalSanityChecks => 1 + soakTotalCount;

  bool get allPassed => totalSanityPassed == totalSanityChecks;
}

/// Execution status of a single engine benchmark.
enum EngineBenchmarkStatus { passed, failed, skipped }

/// Complete benchmark metrics for one TTS engine.
@immutable
class EngineBenchmarkResult {
  const EngineBenchmarkResult({
    required this.engineName,
    required this.status,
    required this.effectiveProviderSummary,
    required this.effectiveThreadSummary,
    this.modelFileName,
    this.modelSizeBytes,
    this.skipOrErrorReason,
    this.coldInitMs,
    this.firstInferenceMs,
    this.firstInferenceSanityPassed,
    this.firstInferenceSanityError,
    this.sentences = const [],
    this.currentRssBeforeMb,
    this.currentRssAfterRunMb,
    this.currentRssAfterDisposeMb,
    this.peakRssMb,
    this.stressSoakResult,
  });

  final String engineName;
  final EngineBenchmarkStatus status;
  final String effectiveProviderSummary;
  final String effectiveThreadSummary;
  final String? modelFileName;
  final int? modelSizeBytes;
  final String? skipOrErrorReason;
  final double? coldInitMs;
  final double? firstInferenceMs;
  final bool? firstInferenceSanityPassed;
  final String? firstInferenceSanityError;
  final List<SentenceBenchmarkResult> sentences;
  final double? currentRssBeforeMb;
  final double? currentRssAfterRunMb;
  final double? currentRssAfterDisposeMb;
  final double? peakRssMb;
  final StressSoakResult? stressSoakResult;

  int get totalSanityPassed {
    var count = (firstInferenceSanityPassed ?? false) ? 1 : 0;
    for (final s in sentences) {
      count += s.sanityPassedCount;
    }
    final soak = stressSoakResult;
    if (soak != null) {
      count += soak.totalSanityPassed;
    }
    return count;
  }

  int get totalSanityChecks {
    var count = firstInferenceSanityPassed != null ? 1 : 0;
    for (final s in sentences) {
      count += s.sanityTotalCount;
    }
    final soak = stressSoakResult;
    if (soak != null) {
      count += soak.totalSanityChecks;
    }
    return count;
  }

  bool get allSanityChecksPassed =>
      totalSanityChecks > 0 && totalSanityPassed == totalSanityChecks;
}

/// Host & runtime environment metadata captured for the report.
@immutable
class BenchmarkEnvironmentInfo {
  const BenchmarkEnvironmentInfo({
    required this.timestampUtc,
    required this.buildMode,
    required this.operatingSystem,
    required this.operatingSystemVersion,
    required this.architecture,
    required this.cpuCores,
    required this.availableOrtProviders,
    required this.ortPlatformVersion,
    required this.detectedOrtBinary,
    required this.requestedProviders,
    required this.defaultThreadConfig,
    required this.threadsOverride,
    required this.runsPerSentence,
    required this.kokoroModelSummary,
    required this.piperModelSummary,
    this.xnnpackTuned = false,
    this.kokoroProviderOptionsSummary = 'none',
    this.kokoroSessionConfigSummary = 'none',
    this.kokoroMemPattern,
    this.kokoroMemPatternSummary,
    this.piperGraphOptSummary = 'ORT_ENABLE_EXTENDED',
    this.piperThreadSummary = 'auto',
  });

  final String timestampUtc;
  final String buildMode;
  final String operatingSystem;
  final String operatingSystemVersion;
  final String architecture;
  final int cpuCores;
  final List<String> availableOrtProviders;
  final String ortPlatformVersion;
  final String? detectedOrtBinary;
  final String requestedProviders;
  final OnnxThreadConfig defaultThreadConfig;
  final int? threadsOverride;
  final int runsPerSentence;
  final String kokoroModelSummary;
  final String piperModelSummary;
  final bool xnnpackTuned;
  final String kokoroProviderOptionsSummary;
  final String kokoroSessionConfigSummary;
  final bool? kokoroMemPattern;
  final String? kokoroMemPatternSummary;
  final String piperGraphOptSummary;
  final String piperThreadSummary;
}

/// Top-level result of a benchmark run.
@immutable
class TtsBenchmarkReport {
  const TtsBenchmarkReport({
    required this.environment,
    required this.engineResults,
    required this.markdown,
  });

  final BenchmarkEnvironmentInfo environment;
  final List<EngineBenchmarkResult> engineResults;
  final String markdown;

  bool get hasFailures => engineResults.any(
    (r) =>
        r.status == EngineBenchmarkStatus.failed ||
        (r.status == EngineBenchmarkStatus.passed && !r.allSanityChecksPassed),
  );
}

/// Formats a complete Markdown benchmark report wrapped in clear markers.
String formatBenchmarkMarkdownReport({
  required BenchmarkEnvironmentInfo environment,
  required List<EngineBenchmarkResult> results,
}) {
  final effectiveMemPatternSummary =
      environment.kokoroMemPatternSummary ??
      (environment.kokoroMemPattern != null
          ? (environment.kokoroMemPattern! ? 'ON' : 'OFF')
          : null);
  final buf = StringBuffer()
    ..writeln(kBenchmarkReportStartMarker)
    ..writeln('# Kawi TTS Benchmark Report')
    ..writeln()
    ..writeln('## Environment')
    ..writeln('- **Timestamp (UTC)**: `${environment.timestampUtc}`')
    ..writeln('- **Build Mode**: `${environment.buildMode}`')
    ..writeln(
      '- **OS / Arch**: `${environment.operatingSystem}` (`${environment.architecture}`) — `${environment.operatingSystemVersion}`',
    )
    ..writeln('- **CPU Cores**: `${environment.cpuCores}`')
    ..writeln(
      '- **ORT Platform / Binary**: `${environment.ortPlatformVersion}`'
      '${environment.detectedOrtBinary != null ? ' (`${environment.detectedOrtBinary}`)' : ''}',
    )
    ..writeln(
      '- **Available ORT Providers**: `${environment.availableOrtProviders.isEmpty ? 'none' : environment.availableOrtProviders.join(', ')}`',
    )
    ..writeln(
      '- **Requested Kokoro Config**: providers=`${environment.requestedProviders}`, '
      'threads=`${environment.xnnpackTuned ? 'ORT intraOp=1, interOp=1 (xnnpackTuned=true)' : (environment.threadsOverride != null ? 'intraOp=${environment.threadsOverride} (override), interOp=1' : 'intraOp=${environment.defaultThreadConfig.intraOpNumThreads}, interOp=${environment.defaultThreadConfig.interOpNumThreads} (auto)')}`, '
      'providerOptions=`${environment.kokoroProviderOptionsSummary}`, '
      'sessionConfigEntries=`${environment.kokoroSessionConfigSummary}`, '
      '${effectiveMemPatternSummary != null ? 'memPattern=`$effectiveMemPatternSummary`, ' : ''}'
      'runs/sentence=`${environment.runsPerSentence}`',
    )
    ..writeln(
      '- **Requested Piper Config**: provider=`CPU (Piper FFI)`, '
      'threads=`${environment.piperThreadSummary}`, '
      'graphOpt=`${environment.piperGraphOptSummary}`, '
      'runs/sentence=`${environment.runsPerSentence}`',
    )
    ..writeln('- **Kokoro Model**: ${environment.kokoroModelSummary}')
    ..writeln('- **Piper Model**: ${environment.piperModelSummary}')
    ..writeln()
    ..writeln('## Methodology Notes')
    ..writeln(
      '- `synthesis_ms` measures end-to-end `bridge.speak()` wall time '
      '(G2P phonemization + ONNX Runtime inference + WAV encoding).',
    )
    ..writeln(
      '- `audio_duration_ms` and `RTF = synthesis_ms / audio_duration_ms` '
      'exclude `kTtsTrailingSilenceMs` ($kTtsTrailingSilenceMs ms synthetic EOF padding).',
    )
    ..writeln(
      '- `Peak RSS` is process-lifetime `ProcessInfo.maxRss` (monotonic OS high-water mark). '
      'Run with `--dart-define=BENCH_ENGINES=piper` for isolated Piper peak RSS.',
    )
    ..writeln()
    ..writeln('## Per-Engine Summary')
    ..writeln()
    ..writeln(
      '| Engine | Effective Config | Cold Init (ms) | First Infer (ms) | Short (ms / dur / RTF) | Medium (ms / dur / RTF) | Long (ms / dur / RTF) | Curr / Peak RSS (MB) | Sanity |',
    )
    ..writeln(
      '| :--- | :--- | ---: | ---: | :--- | :--- | :--- | ---: | :--- |',
    );

  for (final r in results) {
    final configCell =
        '${r.effectiveProviderSummary}; ${r.effectiveThreadSummary}';
    if (r.status == EngineBenchmarkStatus.skipped) {
      buf.writeln(
        '| ${r.engineName} | $configCell | - | - | - | - | - | - | SKIPPED (${r.skipOrErrorReason ?? 'not installed'}) |',
      );
      continue;
    }
    if (r.status == EngineBenchmarkStatus.failed) {
      buf.writeln(
        '| ${r.engineName} | $configCell | ${_fmtMs(r.coldInitMs)} | ${_fmtMs(r.firstInferenceMs)} | - | - | - | ${_fmtRss(r.currentRssAfterRunMb, r.peakRssMb)} | FAIL (${r.skipOrErrorReason ?? 'error'}) |',
      );
      continue;
    }

    final shortCell = _fmtSentenceCell(r.sentences, 'short');
    final medCell = _fmtSentenceCell(r.sentences, 'medium');
    final longCell = _fmtSentenceCell(r.sentences, 'long');
    final sanityCell = r.allSanityChecksPassed
        ? 'PASS (${r.totalSanityPassed}/${r.totalSanityChecks})'
        : 'FAIL (${r.totalSanityPassed}/${r.totalSanityChecks})';

    buf.writeln(
      '| ${r.engineName} | $configCell | ${_fmtMs(r.coldInitMs)} | ${_fmtMs(r.firstInferenceMs)} | $shortCell | $medCell | $longCell | ${_fmtRss(r.currentRssAfterRunMb, r.peakRssMb)} | $sanityCell |',
    );
  }

  final details = <String>[];
  for (final r in results) {
    if (r.firstInferenceSanityPassed == false &&
        r.firstInferenceSanityError != null) {
      details.add(
        '- **${r.engineName} (First Inference)**: ${r.firstInferenceSanityError}',
      );
    }
    for (final s in r.sentences) {
      for (final err in s.sanityFailures) {
        details.add('- **${r.engineName} (${s.label})**: $err');
      }
    }
    final soak = r.stressSoakResult;
    if (soak != null) {
      if (!soak.longSentenceSanityPassed &&
          soak.longSentenceSanityError != null) {
        details.add(
          '- **${r.engineName} (Stress 135w)**: ${soak.longSentenceSanityError}',
        );
      }
      for (final err in soak.soakSanityFailures) {
        details.add('- **${r.engineName} (Soak)**: $err');
      }
    }
  }
  if (details.isNotEmpty) {
    buf
      ..writeln()
      ..writeln('### Sanity Check Failures');
    for (final line in details) {
      buf.writeln(line);
    }
  }

  final soakResults = results.where((r) => r.stressSoakResult != null).toList();
  if (soakResults.isNotEmpty) {
    buf
      ..writeln()
      ..writeln('## Stress & Soak Results')
      ..writeln();
    for (final r in soakResults) {
      final soak = r.stressSoakResult!;
      buf
        ..writeln('### ${r.engineName}')
        ..writeln(
          '- **135-word multi-clause sentence**: '
          'chunks=`${soak.longSentenceChunkCount}`, '
          'synth=`${soak.longSentenceSynthesisMs.toStringAsFixed(1)} ms`, '
          'dur=`${soak.longSentenceAudioDurationMs.toStringAsFixed(0)} ms`, '
          'RTF=`${soak.longSentenceRtf.toStringAsFixed(3)}x`, '
          'RSS=`${soak.longSentenceCurrentRssMb.toStringAsFixed(1)} / ${soak.longSentencePeakRssMb.toStringAsFixed(1)} MB`, '
          'sanity=`${soak.longSentenceSanityPassed ? 'PASS' : 'FAIL'}`',
        )
        ..writeln(
          '- **30-sentence soak**: '
          'sanity=`${soak.soakSanityPassedCount}/${soak.soakTotalCount}`, '
          'after_dispose_RSS=`${soak.rssAfterDisposeMb.toStringAsFixed(1)} MB`',
        )
        ..writeln()
        ..writeln('| Checkpoint | Curr RSS (MB) | Peak RSS (MB) | Chunks |')
        ..writeln('| :--- | ---: | ---: | ---: |');
      for (final sample in soak.soakSamples) {
        buf.writeln(
          '| S${sample.sentenceNumber} | ${sample.currentRssMb.toStringAsFixed(1)} | ${sample.peakRssMb.toStringAsFixed(1)} | ${sample.chunkCount} |',
        );
      }
      buf.writeln();
    }
  }

  buf.writeln(kBenchmarkReportEndMarker);
  return buf.toString();
}

String _fmtMs(double? ms) => ms == null ? '-' : ms.toStringAsFixed(1);

String _fmtRss(double? currMb, double? peakMb) {
  if (currMb == null && peakMb == null) return '-';
  final c = currMb == null ? '-' : currMb.toStringAsFixed(1);
  final p = peakMb == null ? '-' : peakMb.toStringAsFixed(1);
  return '$c / $p';
}

String _fmtSentenceCell(List<SentenceBenchmarkResult> list, String id) {
  for (final item in list) {
    if (item.sentenceId == id) {
      return '${item.medianSynthesisMs.toStringAsFixed(1)} ms / '
          '${item.medianAudioDurationMs.toStringAsFixed(0)} ms / '
          '${item.rtf.toStringAsFixed(3)}x';
    }
  }
  return '-';
}

/// Emits the Markdown report synchronously line-by-line so `debugPrintThrottled`
/// never truncates output before desktop `exit(0)` and Android logcat receives
/// every line intact.
void emitBenchmarkReport(String markdown) {
  for (final line in markdown.split('\n')) {
    debugPrintSynchronously(line);
  }
}

/// Runs the full TTS benchmark inside a dedicated background [Isolate].
class TtsBenchmarkRunner {
  TtsBenchmarkRunner({TtsBenchmarkConfig? config})
    : config = config ?? TtsBenchmarkConfig.fromEnvironment();

  final TtsBenchmarkConfig config;

  Future<TtsBenchmarkReport> run({
    void Function(String status, double progress)? onProgress,
  }) async {
    // Extract espeak-ng-data on the MAIN isolate before spawning the worker
    // isolate. On Android, rootBundle.load() (flutter/assets) is only reliably
    // serviced on the root isolate, matching production AudioPlaybackService
    // and VoiceManagerService.
    onProgress?.call(
      'Ensuring espeak-ng-data is extracted (main isolate)...',
      0.02,
    );
    final storage = KokoroModelStorage();
    try {
      await storage.ensureEspeakData(throwOnError: true);
    } catch (e, st) {
      Error.throwWithStackTrace(
        StateError(
          'Failed to extract espeak-ng-data on main isolate '
          '(target: ${p.join(storage.kokoroBaseDir, 'espeak-ng-data', 'phontab')}): $e',
        ),
        st,
      );
    }

    final token = RootIsolateToken.instance;
    final receivePort = ReceivePort();
    final completer = Completer<TtsBenchmarkReport>();

    late final StreamSubscription<dynamic> sub;
    sub = receivePort.listen((message) {
      if (message is _BenchProgressMessage) {
        onProgress?.call(message.status, message.progress);
      } else if (message is _BenchDoneMessage) {
        if (!completer.isCompleted) {
          completer.complete(message.report);
        }
        sub.cancel();
        receivePort.close();
      } else if (message is _BenchErrorMessage) {
        if (!completer.isCompleted) {
          completer.completeError(
            StateError(message.error),
            StackTrace.fromString(message.stackTrace),
          );
        }
        sub.cancel();
        receivePort.close();
      }
    });

    await Isolate.spawn(
      _benchmarkIsolateEntry,
      _BenchIsolateArgs(
        sendPort: receivePort.sendPort,
        rootIsolateToken: token,
        config: config,
      ),
      debugName: 'TtsBenchmarkWorker',
    );

    return completer.future;
  }
}

class _BenchIsolateArgs {
  const _BenchIsolateArgs({
    required this.sendPort,
    required this.rootIsolateToken,
    required this.config,
  });

  final SendPort sendPort;
  final RootIsolateToken? rootIsolateToken;
  final TtsBenchmarkConfig config;
}

class _BenchProgressMessage {
  const _BenchProgressMessage(this.status, this.progress);
  final String status;
  final double progress;
}

class _BenchDoneMessage {
  const _BenchDoneMessage(this.report);
  final TtsBenchmarkReport report;
}

class _BenchErrorMessage {
  const _BenchErrorMessage(this.error, this.stackTrace);
  final String error;
  final String stackTrace;
}

Future<void> _benchmarkIsolateEntry(_BenchIsolateArgs args) async {
  final send = args.sendPort;
  void progress(String status, double value) {
    send.send(_BenchProgressMessage(status, value.clamp(0.0, 1.0)));
  }

  try {
    if (args.rootIsolateToken != null) {
      try {
        BackgroundIsolateBinaryMessenger.ensureInitialized(
          args.rootIsolateToken!,
        );
      } catch (_) {}
    }

    final config = args.config;
    progress('Inspecting environment and ONNX Runtime providers...', 0.05);

    final ort = OnnxRuntime();
    String ortPlatformVersion = 'unknown';
    List<String> availableProviders = const [];
    try {
      ortPlatformVersion = await ort.getPlatformVersion() ?? 'unknown';
    } catch (e) {
      ortPlatformVersion = 'error ($e)';
    }
    try {
      final providers = await ort.getAvailableProviders();
      availableProviders = providers.map((p) => p.name).toList();
    } catch (e) {
      availableProviders = ['error ($e)'];
    }

    final detectedOrtBinary = _detectBundledOrtBinary();
    final defaultThreads = computeOnnxThreadConfig();

    progress('Discovering installed Kokoro and Piper models...', 0.10);
    final voiceManager = VoiceManagerService();
    final kokoroStorage = KokoroModelStorage();

    final kokoroModel = await _discoverKokoroModel(
      config: config,
      voiceManager: voiceManager,
      kokoroStorage: kokoroStorage,
      onProgress: (msg) => progress(msg, 0.14),
    );
    final piperModel = await _discoverPiperModel(
      config: config,
      voiceManager: voiceManager,
      onProgress: (msg) => progress(msg, 0.18),
    );

    final resolvedKokoro = resolveKokoroSessionConfig(
      config: config,
      defaultThreads: defaultThreads,
    );
    final resolvedPiper = resolvePiperSessionConfig(
      config: config,
      defaultThreads: defaultThreads,
    );

    final envInfo = BenchmarkEnvironmentInfo(
      timestampUtc: DateTime.now().toUtc().toIso8601String(),
      buildMode: kReleaseMode
          ? 'release'
          : (kProfileMode ? 'profile' : 'debug'),
      operatingSystem: Platform.operatingSystem,
      operatingSystemVersion: Platform.operatingSystemVersion,
      architecture: Abi.current().toString(),
      cpuCores: Platform.numberOfProcessors,
      availableOrtProviders: availableProviders,
      ortPlatformVersion: ortPlatformVersion,
      detectedOrtBinary: detectedOrtBinary,
      requestedProviders: resolvedKokoro.providers.map((p) => p.name).join(', '),
      defaultThreadConfig: defaultThreads,
      threadsOverride: config.threadsOverride,
      runsPerSentence: config.runsPerSentence,
      kokoroModelSummary: kokoroModel.summary,
      piperModelSummary: piperModel.summary,
      xnnpackTuned: resolvedKokoro.xnnpackTunedActive,
      kokoroProviderOptionsSummary: resolvedKokoro.providerOptionsSummary,
      kokoroSessionConfigSummary: resolvedKokoro.sessionConfigSummary,
      kokoroMemPattern: resolvedKokoro.enableMemPattern,
      kokoroMemPatternSummary: resolvedKokoro.memPatternSummary,
      piperGraphOptSummary: resolvedPiper.graphOptSummary,
      piperThreadSummary: resolvedPiper.threadSummaryOnly,
    );

    final results = <EngineBenchmarkResult>[];
    final engineCount = config.engines.length;

    for (var idx = 0; idx < engineCount; idx++) {
      final engineType = config.engines[idx];
      final baseProgress = 0.22 + (idx / engineCount) * 0.72;
      final spanProgress = (1 / engineCount) * 0.72;

      if (engineType == TtsEngineType.kokoro) {
        final res = await _runKokoroBenchmark(
          config: config,
          defaultThreads: defaultThreads,
          discovered: kokoroModel,
          rootIsolateToken: args.rootIsolateToken,
          onProgress: (msg, frac) =>
              progress(msg, baseProgress + frac * spanProgress),
        );
        results.add(res);
      } else if (engineType == TtsEngineType.piper) {
        final res = await _runPiperBenchmark(
          config: config,
          defaultThreads: defaultThreads,
          discovered: piperModel,
          rootIsolateToken: args.rootIsolateToken,
          onProgress: (msg, frac) =>
              progress(msg, baseProgress + frac * spanProgress),
        );
        results.add(res);
      }

      // Allow native memory/session teardown to settle between engines.
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }

    progress('Formatting benchmark report...', 0.98);
    final markdown = formatBenchmarkMarkdownReport(
      environment: envInfo,
      results: results,
    );
    final report = TtsBenchmarkReport(
      environment: envInfo,
      engineResults: results,
      markdown: markdown,
    );
    progress('Benchmark complete.', 1.0);
    send.send(_BenchDoneMessage(report));
  } catch (e, st) {
    send.send(_BenchErrorMessage(e.toString(), st.toString()));
  }
}

class _DiscoveredModel {
  const _DiscoveredModel({
    required this.voice,
    required this.fileName,
    required this.sizeBytes,
    required this.summary,
    this.missingReason,
  });

  final TtsVoiceModel? voice;
  final String? fileName;
  final int? sizeBytes;
  final String summary;
  final String? missingReason;
}

Future<_DiscoveredModel> _discoverKokoroModel({
  required TtsBenchmarkConfig config,
  required VoiceManagerService voiceManager,
  required KokoroModelStorage kokoroStorage,
  required void Function(String) onProgress,
}) async {
  if (config.kokoroModelPathOverride != null) {
    final f = File(config.kokoroModelPathOverride!);
    if (f.existsSync() && f.lengthSync() > 0) {
      final size = f.lengthSync();
      final name = p.basename(f.path);
      return _DiscoveredModel(
        voice: TtsVoiceModel(
          id: 'kokoro-override',
          name: 'Kokoro (override)',
          engineType: TtsEngineType.kokoro,
          voiceStyle: 'Default',
          isInstalled: true,
          sizeBytes: size,
          localPath: f.path,
        ),
        fileName: name,
        sizeBytes: size,
        summary: '`$name` (${_formatMb(size)} MB) at `${f.path}`',
      );
    }
    return _DiscoveredModel(
      voice: null,
      fileName: null,
      sizeBytes: null,
      summary: 'not found at override `${config.kokoroModelPathOverride}`',
      missingReason:
          'override path not found: ${config.kokoroModelPathOverride}',
    );
  }

  KokoroEngineBridge.resetAvailability();
  var voices = await voiceManager.loadAllVoices();
  var installed = voices
      .where((v) => v.engineType == TtsEngineType.kokoro && v.isInstalled)
      .toList();

  if (installed.isEmpty && config.autoDownload) {
    onProgress('Downloading Kokoro model (BENCH_AUTO_DOWNLOAD=true)...');
    await voiceManager.downloadKokoroModel(
      onProgress: (_, status) => onProgress('Kokoro download: $status'),
    );
    voices = await voiceManager.loadAllVoices();
    installed = voices
        .where((v) => v.engineType == TtsEngineType.kokoro && v.isInstalled)
        .toList();
  }

  if (installed.isNotEmpty) {
    final chosen = installed.first;
    final path = chosen.localPath!;
    final size = File(path).lengthSync();
    final name = p.basename(path);
    return _DiscoveredModel(
      voice: chosen,
      fileName: name,
      sizeBytes: size,
      summary: '`$name` (${_formatMb(size)} MB)',
    );
  }

  String expectedPath = '<kawiDataDir>/kokoro/Kokoro-82M-ONNX/model_quantized.onnx';
  try {
    final dir = await getKawiDataDirectory();
    expectedPath = p.join(
      dir.path,
      'kokoro',
      'Kokoro-82M-ONNX',
      'model_quantized.onnx',
    );
  } catch (_) {}

  return _DiscoveredModel(
    voice: null,
    fileName: null,
    sizeBytes: null,
    summary: 'not installed (expected `$expectedPath`)',
    missingReason: 'model not installed at $expectedPath',
  );
}

Future<_DiscoveredModel> _discoverPiperModel({
  required TtsBenchmarkConfig config,
  required VoiceManagerService voiceManager,
  required void Function(String) onProgress,
}) async {
  if (config.piperModelPathOverride != null) {
    final f = File(config.piperModelPathOverride!);
    final cfg = File('${f.path}.json');
    if (f.existsSync() &&
        f.lengthSync() > 0 &&
        cfg.existsSync() &&
        cfg.lengthSync() > 0) {
      final size = f.lengthSync();
      final name = p.basename(f.path);
      return _DiscoveredModel(
        voice: TtsVoiceModel(
          id: p.basenameWithoutExtension(f.path),
          name: 'Piper (override)',
          engineType: TtsEngineType.piper,
          isInstalled: true,
          sizeBytes: size,
          localPath: f.path,
        ),
        fileName: name,
        sizeBytes: size,
        summary: '`$name` (${_formatMb(size)} MB) at `${f.path}`',
      );
    }
    return _DiscoveredModel(
      voice: null,
      fileName: null,
      sizeBytes: null,
      summary:
          'not found at override `${config.piperModelPathOverride}` (requires .onnx + .onnx.json)',
      missingReason:
          'override path missing .onnx or .onnx.json: ${config.piperModelPathOverride}',
    );
  }

  var voices = await voiceManager.loadAllVoices();
  var installed = voices
      .where((v) => v.engineType == TtsEngineType.piper && v.isInstalled)
      .toList();

  // Also check for any non-catalog .onnx + .onnx.json file in piper_models/.
  if (installed.isEmpty) {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final piperDir = Directory(p.join(supportDir.path, 'piper_models'));
      if (piperDir.existsSync()) {
        for (final entity in piperDir.listSync().whereType<File>()) {
          if (!entity.path.endsWith('.onnx')) continue;
          final cfg = File('${entity.path}.json');
          if (entity.lengthSync() > 0 &&
              cfg.existsSync() &&
              cfg.lengthSync() > 0) {
            installed = [
              TtsVoiceModel(
                id: p.basenameWithoutExtension(entity.path),
                name: p.basenameWithoutExtension(entity.path),
                engineType: TtsEngineType.piper,
                isInstalled: true,
                sizeBytes: entity.lengthSync(),
                localPath: entity.path,
              ),
            ];
            break;
          }
        }
      }
    } catch (_) {}
  }

  if (installed.isEmpty && config.autoDownload) {
    final defaultCatalog = voices.firstWhere(
      (v) => v.engineType == TtsEngineType.piper && v.isDefault,
      orElse: () => voices.firstWhere((v) => v.engineType == TtsEngineType.piper),
    );
    onProgress(
      'Downloading Piper model ${defaultCatalog.id} (BENCH_AUTO_DOWNLOAD=true)...',
    );
    await voiceManager.downloadPiperModel(
      defaultCatalog,
      onProgress: (_, status) => onProgress('Piper download: $status'),
    );
    voices = await voiceManager.loadAllVoices();
    installed = voices
        .where((v) => v.engineType == TtsEngineType.piper && v.isInstalled)
        .toList();
  }

  if (installed.isNotEmpty) {
    final chosen = installed.firstWhere(
      (v) => v.isDefault,
      orElse: () => installed.first,
    );
    final path = chosen.localPath!;
    final size = File(path).lengthSync();
    final name = p.basename(path);
    return _DiscoveredModel(
      voice: chosen,
      fileName: name,
      sizeBytes: size,
      summary: '`$name` (${_formatMb(size)} MB)',
    );
  }

  String expectedDir = '<appSupportDir>/piper_models/';
  try {
    final supportDir = await getApplicationSupportDirectory();
    expectedDir = p.join(supportDir.path, 'piper_models');
  } catch (_) {}

  return _DiscoveredModel(
    voice: null,
    fileName: null,
    sizeBytes: null,
    summary: 'not installed (expected `.onnx` + `.onnx.json` in `$expectedDir`)',
    missingReason: 'no Piper model installed in $expectedDir',
  );
}

Future<EngineBenchmarkResult> _runKokoroBenchmark({
  required TtsBenchmarkConfig config,
  required OnnxThreadConfig defaultThreads,
  required _DiscoveredModel discovered,
  required RootIsolateToken? rootIsolateToken,
  required void Function(String status, double fraction) onProgress,
}) async {
  final resolved = resolveKokoroSessionConfig(
    config: config,
    defaultThreads: defaultThreads,
  );
  final providerSummary = resolved.effectiveProviderSummary;
  final threadSummary = resolved.effectiveThreadSummary;

  if (discovered.voice == null) {
    onProgress('Skipping Kokoro (${discovered.missingReason})', 1.0);
    return EngineBenchmarkResult(
      engineName: 'Kokoro',
      status: EngineBenchmarkStatus.skipped,
      effectiveProviderSummary: providerSummary,
      effectiveThreadSummary: threadSummary,
      skipOrErrorReason: discovered.missingReason,
    );
  }

  Float32List? lastRawSamples;
  final bridge = KokoroEngineBridge(
    intraOpThreadsOverride: resolved.ortIntraOpThreads,
    interOpThreadsOverride: resolved.ortInterOpThreads,
    providersOverride: resolved.providers,
    providerOptionsOverride: resolved.providerOptions,
    sessionConfigEntriesOverride: resolved.sessionConfigEntries,
    enableMemPatternOverride: resolved.enableMemPattern,
    enablePiperFallback: false,
    onRawSamples: (samples) => lastRawSamples = samples,
  );

  final rssBeforeMb = _bytesToMb(ProcessInfo.currentRss);
  double? coldInitMs;
  double? firstInferMs;
  bool? firstSanityPassed;
  String? firstSanityError;

  try {
    onProgress('Kokoro: Cold session init ($providerSummary)...', 0.05);
    final initSw = Stopwatch()..start();
    await bridge.initialize(
      voice: discovered.voice!,
      rootIsolateToken: rootIsolateToken,
    );
    initSw.stop();
    coldInitMs = initSw.elapsedMicroseconds / 1000.0;

    onProgress('Kokoro: First-inference latency (warmup)...', 0.15);
    final warmup = await _timeSingleSpeak(
      bridge: bridge,
      text: kTtsBenchmarkCorpus.first.text,
      takeRawSamples: () {
        final s = lastRawSamples;
        lastRawSamples = null;
        return s;
      },
    );
    firstInferMs = warmup.elapsedMs;
    firstSanityPassed = warmup.sanity.passed;
    firstSanityError = warmup.sanity.failureReason;

    final sentenceResults = <SentenceBenchmarkResult>[];
    final totalSteps = kTtsBenchmarkCorpus.length * config.runsPerSentence;
    var completedSteps = 0;

    for (final sentence in kTtsBenchmarkCorpus) {
      final synthTimes = <double>[];
      final audioDurations = <double>[];
      var sanityPass = 0;
      final sanityFailures = <String>[];

      for (var run = 1; run <= config.runsPerSentence; run++) {
        onProgress(
          'Kokoro: ${sentence.label} trial $run/${config.runsPerSentence}...',
          0.20 + (completedSteps / totalSteps) * 0.75,
        );
        final res = await _timeSingleSpeak(
          bridge: bridge,
          text: sentence.text,
          takeRawSamples: () {
            final s = lastRawSamples;
            lastRawSamples = null;
            return s;
          },
        );
        synthTimes.add(res.elapsedMs);
        audioDurations.add(res.sanity.speechDurationMs.toDouble());
        if (res.sanity.passed) {
          sanityPass++;
        } else {
          sanityFailures.add(
            'trial $run: ${res.sanity.failureReason ?? 'failed'}',
          );
        }
        completedSteps++;
      }

      final medianSynth = computeMedian(synthTimes);
      final medianAudio = computeMedian(audioDurations);
      sentenceResults.add(
        SentenceBenchmarkResult(
          sentenceId: sentence.id,
          label: sentence.label,
          trialSynthesisMs: synthTimes,
          medianSynthesisMs: medianSynth,
          medianAudioDurationMs: medianAudio,
          rtf: computeBenchmarkRtf(
            synthesisMs: medianSynth,
            audioDurationMs: medianAudio,
          ),
          sanityPassedCount: sanityPass,
          sanityTotalCount: config.runsPerSentence,
          sanityFailures: sanityFailures,
        ),
      );
    }

    StressSoakResult? stressSoak;
    if (config.includeStressSoak) {
      stressSoak = await _runStressSoak(
        engineLabel: 'Kokoro',
        bridge: bridge,
        chunkCountGetter: () => bridge.lastChunkCount,
        takeRawSamples: () {
          final s = lastRawSamples;
          lastRawSamples = null;
          return s;
        },
        onProgress: onProgress,
        progressStart: 0.85,
        progressSpan: 0.12,
      );
    }

    final rssAfterRunMb = _bytesToMb(ProcessInfo.currentRss);
    final peakRssMb = _bytesToMb(ProcessInfo.maxRss);

    onProgress('Kokoro: Disposing session...', 0.98);
    await bridge.dispose();
    final rssAfterDisposeMb = _bytesToMb(ProcessInfo.currentRss);
    if (stressSoak != null) {
      stressSoak = StressSoakResult(
        longSentenceSynthesisMs: stressSoak.longSentenceSynthesisMs,
        longSentenceAudioDurationMs: stressSoak.longSentenceAudioDurationMs,
        longSentenceChunkCount: stressSoak.longSentenceChunkCount,
        longSentenceSanityPassed: stressSoak.longSentenceSanityPassed,
        longSentenceSanityError: stressSoak.longSentenceSanityError,
        longSentenceCurrentRssMb: stressSoak.longSentenceCurrentRssMb,
        longSentencePeakRssMb: stressSoak.longSentencePeakRssMb,
        soakTotalCount: stressSoak.soakTotalCount,
        soakSanityPassedCount: stressSoak.soakSanityPassedCount,
        soakSanityFailures: stressSoak.soakSanityFailures,
        soakSamples: stressSoak.soakSamples,
        rssAfterDisposeMb: rssAfterDisposeMb,
      );
    }

    return EngineBenchmarkResult(
      engineName: 'Kokoro',
      status: EngineBenchmarkStatus.passed,
      effectiveProviderSummary: providerSummary,
      effectiveThreadSummary: threadSummary,
      modelFileName: discovered.fileName,
      modelSizeBytes: discovered.sizeBytes,
      coldInitMs: coldInitMs,
      firstInferenceMs: firstInferMs,
      firstInferenceSanityPassed: firstSanityPassed,
      firstInferenceSanityError: firstSanityError,
      sentences: sentenceResults,
      currentRssBeforeMb: rssBeforeMb,
      currentRssAfterRunMb: rssAfterRunMb,
      currentRssAfterDisposeMb: rssAfterDisposeMb,
      peakRssMb: peakRssMb,
      stressSoakResult: stressSoak,
    );
  } catch (e) {
    final rssAfterRunMb = _bytesToMb(ProcessInfo.currentRss);
    final peakRssMb = _bytesToMb(ProcessInfo.maxRss);
    try {
      await bridge.dispose();
    } catch (_) {}
    return EngineBenchmarkResult(
      engineName: 'Kokoro',
      status: EngineBenchmarkStatus.failed,
      effectiveProviderSummary: providerSummary,
      effectiveThreadSummary: threadSummary,
      modelFileName: discovered.fileName,
      modelSizeBytes: discovered.sizeBytes,
      skipOrErrorReason: e.toString(),
      coldInitMs: coldInitMs,
      firstInferenceMs: firstInferMs,
      currentRssBeforeMb: rssBeforeMb,
      currentRssAfterRunMb: rssAfterRunMb,
      currentRssAfterDisposeMb: _bytesToMb(ProcessInfo.currentRss),
      peakRssMb: peakRssMb,
    );
  }
}

Future<EngineBenchmarkResult> _runPiperBenchmark({
  required TtsBenchmarkConfig config,
  required OnnxThreadConfig defaultThreads,
  required _DiscoveredModel discovered,
  required RootIsolateToken? rootIsolateToken,
  required void Function(String status, double fraction) onProgress,
}) async {
  final resolved = resolvePiperSessionConfig(
    config: config,
    defaultThreads: defaultThreads,
  );
  final providerSummary = resolved.effectiveProviderSummary;
  final threadSummary = resolved.effectiveThreadSummary;

  if (discovered.voice == null) {
    onProgress('Skipping Piper (${discovered.missingReason})', 1.0);
    return EngineBenchmarkResult(
      engineName: 'Piper',
      status: EngineBenchmarkStatus.skipped,
      effectiveProviderSummary: providerSummary,
      effectiveThreadSummary: threadSummary,
      skipOrErrorReason: discovered.missingReason,
    );
  }

  final bridge = PiperEngineBridge(
    intraOpThreadsOverride: resolved.intraOpThreads,
    interOpThreadsOverride: resolved.interOpThreads,
    graphOptimizationLevelOverride: resolved.graphOptimizationLevel,
  );
  final rssBeforeMb = _bytesToMb(ProcessInfo.currentRss);
  double? coldInitMs;
  double? firstInferMs;
  bool? firstSanityPassed;
  String? firstSanityError;

  try {
    // Ensure any previously cached native Piper session is cleared before
    // timing Cold Init so repeat runs measure a true session creation.
    Piper.clearModel();

    onProgress(
      'Piper: Cold session init (${resolved.effectiveThreadSummary})...',
      0.05,
    );
    final initSw = Stopwatch()..start();
    await bridge.initialize(
      voice: discovered.voice!,
      rootIsolateToken: rootIsolateToken,
    );
    initSw.stop();
    coldInitMs = initSw.elapsedMicroseconds / 1000.0;

    onProgress('Piper: First-inference latency (warmup)...', 0.15);
    final warmup = await _timeSingleSpeak(
      bridge: bridge,
      text: kTtsBenchmarkCorpus.first.text,
    );
    firstInferMs = warmup.elapsedMs;
    firstSanityPassed = warmup.sanity.passed;
    firstSanityError = warmup.sanity.failureReason;

    final sentenceResults = <SentenceBenchmarkResult>[];
    final totalSteps = kTtsBenchmarkCorpus.length * config.runsPerSentence;
    var completedSteps = 0;

    for (final sentence in kTtsBenchmarkCorpus) {
      final synthTimes = <double>[];
      final audioDurations = <double>[];
      var sanityPass = 0;
      final sanityFailures = <String>[];

      for (var run = 1; run <= config.runsPerSentence; run++) {
        onProgress(
          'Piper: ${sentence.label} trial $run/${config.runsPerSentence}...',
          0.20 + (completedSteps / totalSteps) * 0.75,
        );
        final res = await _timeSingleSpeak(
          bridge: bridge,
          text: sentence.text,
        );
        synthTimes.add(res.elapsedMs);
        audioDurations.add(res.sanity.speechDurationMs.toDouble());
        if (res.sanity.passed) {
          sanityPass++;
        } else {
          sanityFailures.add(
            'trial $run: ${res.sanity.failureReason ?? 'failed'}',
          );
        }
        completedSteps++;
      }

      final medianSynth = computeMedian(synthTimes);
      final medianAudio = computeMedian(audioDurations);
      sentenceResults.add(
        SentenceBenchmarkResult(
          sentenceId: sentence.id,
          label: sentence.label,
          trialSynthesisMs: synthTimes,
          medianSynthesisMs: medianSynth,
          medianAudioDurationMs: medianAudio,
          rtf: computeBenchmarkRtf(
            synthesisMs: medianSynth,
            audioDurationMs: medianAudio,
          ),
          sanityPassedCount: sanityPass,
          sanityTotalCount: config.runsPerSentence,
          sanityFailures: sanityFailures,
        ),
      );
    }

    StressSoakResult? stressSoak;
    if (config.includeStressSoak) {
      stressSoak = await _runStressSoak(
        engineLabel: 'Piper',
        bridge: bridge,
        chunkCountGetter: () => 1,
        takeRawSamples: null,
        onProgress: onProgress,
        progressStart: 0.85,
        progressSpan: 0.12,
      );
    }

    final rssAfterRunMb = _bytesToMb(ProcessInfo.currentRss);
    final peakRssMb = _bytesToMb(ProcessInfo.maxRss);

    onProgress('Piper: Disposing session...', 0.98);
    await bridge.dispose();
    final rssAfterDisposeMb = _bytesToMb(ProcessInfo.currentRss);
    if (stressSoak != null) {
      stressSoak = StressSoakResult(
        longSentenceSynthesisMs: stressSoak.longSentenceSynthesisMs,
        longSentenceAudioDurationMs: stressSoak.longSentenceAudioDurationMs,
        longSentenceChunkCount: stressSoak.longSentenceChunkCount,
        longSentenceSanityPassed: stressSoak.longSentenceSanityPassed,
        longSentenceSanityError: stressSoak.longSentenceSanityError,
        longSentenceCurrentRssMb: stressSoak.longSentenceCurrentRssMb,
        longSentencePeakRssMb: stressSoak.longSentencePeakRssMb,
        soakTotalCount: stressSoak.soakTotalCount,
        soakSanityPassedCount: stressSoak.soakSanityPassedCount,
        soakSanityFailures: stressSoak.soakSanityFailures,
        soakSamples: stressSoak.soakSamples,
        rssAfterDisposeMb: rssAfterDisposeMb,
      );
    }

    return EngineBenchmarkResult(
      engineName: 'Piper',
      status: EngineBenchmarkStatus.passed,
      effectiveProviderSummary: providerSummary,
      effectiveThreadSummary: threadSummary,
      modelFileName: discovered.fileName,
      modelSizeBytes: discovered.sizeBytes,
      coldInitMs: coldInitMs,
      firstInferenceMs: firstInferMs,
      firstInferenceSanityPassed: firstSanityPassed,
      firstInferenceSanityError: firstSanityError,
      sentences: sentenceResults,
      currentRssBeforeMb: rssBeforeMb,
      currentRssAfterRunMb: rssAfterRunMb,
      currentRssAfterDisposeMb: rssAfterDisposeMb,
      peakRssMb: peakRssMb,
      stressSoakResult: stressSoak,
    );
  } catch (e) {
    final rssAfterRunMb = _bytesToMb(ProcessInfo.currentRss);
    final peakRssMb = _bytesToMb(ProcessInfo.maxRss);
    try {
      await bridge.dispose();
    } catch (_) {}
    return EngineBenchmarkResult(
      engineName: 'Piper',
      status: EngineBenchmarkStatus.failed,
      effectiveProviderSummary: providerSummary,
      effectiveThreadSummary: threadSummary,
      modelFileName: discovered.fileName,
      modelSizeBytes: discovered.sizeBytes,
      skipOrErrorReason: e.toString(),
      coldInitMs: coldInitMs,
      firstInferenceMs: firstInferMs,
      currentRssBeforeMb: rssBeforeMb,
      currentRssAfterRunMb: rssAfterRunMb,
      currentRssAfterDisposeMb: _bytesToMb(ProcessInfo.currentRss),
      peakRssMb: peakRssMb,
    );
  }
}

Future<StressSoakResult> _runStressSoak({
  required String engineLabel,
  required TtsEngineBridge bridge,
  required int Function() chunkCountGetter,
  required Float32List? Function()? takeRawSamples,
  required void Function(String status, double fraction) onProgress,
  required double progressStart,
  required double progressSpan,
}) async {
  onProgress(
    '$engineLabel: Stress test (135-word multi-clause sentence)...',
    progressStart,
  );
  final longRes = await _timeSingleSpeak(
    bridge: bridge,
    text: kStressLongSentence.text,
    takeRawSamples: takeRawSamples,
  );
  final longChunks = chunkCountGetter();
  final longCurrRss = _bytesToMb(ProcessInfo.currentRss);
  final longPeakRss = _bytesToMb(ProcessInfo.maxRss);

  final total = kStressSoakSentences.length;
  var passed = 0;
  final failures = <String>[];
  final samples = <SoakRssSample>[];

  for (var i = 0; i < total; i++) {
    final num = i + 1;
    onProgress(
      '$engineLabel: Soak sentence $num/$total...',
      progressStart + progressSpan * (num / (total + 1)),
    );
    final res = await _timeSingleSpeak(
      bridge: bridge,
      text: kStressSoakSentences[i],
      takeRawSamples: takeRawSamples,
    );
    if (res.sanity.passed) {
      passed++;
    } else {
      failures.add('S$num: ${res.sanity.failureReason ?? 'failed'}');
    }
    if (num == 1 || num % 5 == 0 || num == total) {
      samples.add(
        SoakRssSample(
          sentenceNumber: num,
          currentRssMb: _bytesToMb(ProcessInfo.currentRss),
          peakRssMb: _bytesToMb(ProcessInfo.maxRss),
          chunkCount: chunkCountGetter(),
        ),
      );
    }
  }

  return StressSoakResult(
    longSentenceSynthesisMs: longRes.elapsedMs,
    longSentenceAudioDurationMs: longRes.sanity.speechDurationMs.toDouble(),
    longSentenceChunkCount: longChunks,
    longSentenceSanityPassed: longRes.sanity.passed,
    longSentenceSanityError: longRes.sanity.failureReason,
    longSentenceCurrentRssMb: longCurrRss,
    longSentencePeakRssMb: longPeakRss,
    soakTotalCount: total,
    soakSanityPassedCount: passed,
    soakSanityFailures: failures,
    soakSamples: samples,
    rssAfterDisposeMb: 0.0,
  );
}

class _SingleSpeakTiming {
  const _SingleSpeakTiming({required this.elapsedMs, required this.sanity});
  final double elapsedMs;
  final AudioSanityResult sanity;
}

Future<_SingleSpeakTiming> _timeSingleSpeak({
  required TtsEngineBridge bridge,
  required String text,
  Float32List? Function()? takeRawSamples,
}) async {
  Uint8List? capturedWav;
  final sw = Stopwatch()..start();
  await bridge.speak(
    text,
    onDone: () {},
    onAudioBytes: (wavBytes, _) {
      capturedWav = wavBytes;
    },
  );
  sw.stop();

  final rawSamples = takeRawSamples?.call();
  final sanity = validateBenchmarkAudio(
    wavBytes: capturedWav ?? Uint8List(0),
    rawFloatSamples: rawSamples,
  );
  return _SingleSpeakTiming(
    elapsedMs: sw.elapsedMicroseconds / 1000.0,
    sanity: sanity,
  );
}

/// Selects the most descriptive bundled ONNX Runtime binary filename from a
/// list of regular files in the bundle directory.
///
/// Excludes provider helper libraries (`libonnxruntime_providers_*`) and
/// prefers full semantic version filenames (`libonnxruntime.so.1.32.0`) over
/// SONAME or unversioned names (`libonnxruntime.so.1`, `libonnxruntime.so`).
@visibleForTesting
String? selectPreferredBundledOrtBinaryName(Iterable<String> fileNames) {
  final versionedPattern = RegExp(r'^libonnxruntime\.so\.\d+\.\d+');
  final linuxCandidates = <String>[];
  for (final name in fileNames) {
    if (name.toLowerCase() == 'onnxruntime.dll') {
      return name;
    }
    if (name.startsWith('libonnxruntime_providers_')) continue;
    if (name == 'libonnxruntime.so' || name.startsWith('libonnxruntime.so.')) {
      linuxCandidates.add(name);
    }
  }
  if (linuxCandidates.isEmpty) return null;
  linuxCandidates.sort((a, b) {
    final aVer = versionedPattern.hasMatch(a) ? 0 : 1;
    final bVer = versionedPattern.hasMatch(b) ? 0 : 1;
    if (aVer != bVer) return aVer.compareTo(bVer);
    return b.compareTo(a);
  });
  return linuxCandidates.first;
}

String? _detectBundledOrtBinary() {
  if (!Platform.isLinux && !Platform.isWindows) return null;
  try {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final dirs = Platform.isLinux
        ? [p.join(exeDir, 'lib'), p.join(exeDir, 'data', 'lib')]
        : [exeDir];
    for (final dirPath in dirs) {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) continue;
      final regularFiles = <String, File>{};
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File) continue;
        regularFiles[p.basename(entity.path)] = entity;
      }
      final preferred = selectPreferredBundledOrtBinaryName(regularFiles.keys);
      if (preferred != null) {
        final file = regularFiles[preferred]!;
        return '$preferred (${_formatMb(file.lengthSync())} MB)';
      }
    }
  } catch (_) {}
  return null;
}

double _bytesToMb(int bytes) => bytes / (1024 * 1024);

String _formatMb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);
