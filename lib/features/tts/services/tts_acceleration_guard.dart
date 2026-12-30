import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:piper_tts/piper_tts.dart';

import '../models/tts_models.dart';

/// Bundled Android ONNX Runtime version used to key self-healing EP blacklists.
const String kBundledOrtVersion = '1.32.0';

/// Minimum Android API level required for `NNAPI_FLAG_CPU_DISABLED`.
const int kMinNnapiApiLevel = 29;

/// Single-source blacklist JSON filename inside `getApplicationSupportDirectory()`.
const String kTtsEpBlacklistFileName = 'tts_ep_blacklist.json';

/// Tightly-scoped crash sentinel JSON filename inside `getApplicationSupportDirectory()`.
const String kTtsEpInflightFileName = 'tts_ep_inflight.json';

/// Resolved execution provider plan for a single TTS engine session.
@immutable
class ResolvedEngineEpPlan {
  const ResolvedEngineEpPlan({
    required this.requestedMode,
    required this.providerName,
    required this.ortProviders,
    required this.piperProvider,
    this.epFlags = PiperNnapiFlags.none,
    this.fallbackReason,
    this.hasBlacklistedEp = false,
  });

  final TtsAccelerationMode requestedMode;
  final String providerName;
  final List<OrtProvider> ortProviders;
  final PiperExecutionProvider piperProvider;
  final int epFlags;
  final String? fallbackReason;
  final bool hasBlacklistedEp;

  bool get isNonCpu => providerName != 'CPU';
}

/// Record describing a crashed in-flight native call recovered from disk.
@immutable
class RecoveredInflightEpCrash {
  const RecoveredInflightEpCrash({
    required this.engine,
    required this.epName,
    required this.stage,
  });

  final TtsEngineType engine;
  final String epName;
  final String stage;
}

/// Persistent single-source-of-truth guard managing Android EP selection,
/// self-healing blacklist storage (`tts_ep_blacklist.json`), and tightly-scoped
/// blocking-call crash sentinels (`tts_ep_inflight.json`).
class TtsAccelerationGuard {
  TtsAccelerationGuard({
    Future<Directory> Function()? supportDirProvider,
    this._isAndroidOverride,
    this._androidApiLevelOverride,
    this._osVersionOverride,
    this.ortVersion = kBundledOrtVersion,
  }) : _hasExplicitSupportDirProvider = supportDirProvider != null,
       _supportDirProvider = supportDirProvider ?? getApplicationSupportDirectory;

  final bool _hasExplicitSupportDirProvider;
  final Future<Directory> Function() _supportDirProvider;
  final bool? _isAndroidOverride;
  final int? _androidApiLevelOverride;
  final String? _osVersionOverride;
  final String ortVersion;

  Directory? _cachedSupportDir;
  bool _supportDirChecked = false;
  final Set<String> _inMemoryBlacklist = <String>{};

  bool get _isAndroid => _isAndroidOverride ?? (!kIsWeb && Platform.isAndroid);

  /// Whether persistent Android guard files should be touched on this host.
  bool get isPersistenceEnabled =>
      _hasExplicitSupportDirProvider ||
      (_isAndroid && !Platform.environment.containsKey('FLUTTER_TEST'));

  String get _osVersion {
    if (_osVersionOverride != null) return _osVersionOverride;
    try {
      return Platform.operatingSystemVersion;
    } catch (_) {
      return 'unknown';
    }
  }

  /// Ensures the support directory handle is resolved once on the calling
  /// isolate. Swallows missing-plugin errors in bare unit test environments.
  Future<Directory?> ensureSupportDir() async {
    if (_supportDirChecked) return _cachedSupportDir;
    _supportDirChecked = true;
    if (!isPersistenceEnabled) {
      _cachedSupportDir = null;
      return null;
    }
    try {
      final dir = await _supportDirProvider();
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      _cachedSupportDir = dir;
    } catch (_) {
      _cachedSupportDir = null;
    }
    return _cachedSupportDir;
  }

  File? get _blacklistFile {
    final dir = _cachedSupportDir;
    return dir != null ? File(p.join(dir.path, kTtsEpBlacklistFileName)) : null;
  }

  File? get _inflightFile {
    final dir = _cachedSupportDir;
    return dir != null ? File(p.join(dir.path, kTtsEpInflightFileName)) : null;
  }

  String buildBlacklistKey({
    required TtsEngineType engine,
    required String epName,
    String? ortVer,
    String? osVer,
  }) {
    return '${engine.name}|$epName|${ortVer ?? ortVersion}|${osVer ?? _osVersion}';
  }

  Map<String, Map<String, dynamic>> _readBlacklistEntriesSync() {
    final file = _blacklistFile;
    if (file == null || !file.existsSync()) return {};
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, dynamic>) return {};
      final rawEntries = decoded['entries'];
      if (rawEntries is! Map) return {};
      final valid = <String, Map<String, dynamic>>{};
      var pruned = false;
      for (final entry in rawEntries.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        if (value is! Map) {
          pruned = true;
          continue;
        }
        final map = Map<String, dynamic>.from(value);
        final entryOrt = map['ortVersion']?.toString();
        final entryOs = map['osVersion']?.toString();
        if (entryOrt == ortVersion && entryOs == _osVersion) {
          valid[key] = map;
        } else {
          pruned = true;
        }
      }
      if (pruned) {
        _writeBlacklistEntriesSync(valid);
      }
      return valid;
    } catch (_) {
      return {};
    }
  }

  void _writeBlacklistEntriesSync(Map<String, Map<String, dynamic>> entries) {
    final file = _blacklistFile;
    if (file == null) return;
    try {
      if (entries.isEmpty) {
        if (file.existsSync()) {
          file.deleteSync();
        }
        return;
      }
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      final payload = jsonEncode(<String, dynamic>{
        'version': 1,
        'entries': entries,
      });
      file.writeAsStringSync(payload, flush: true);
    } catch (_) {}
  }

  bool isBlacklistedSync(TtsEngineType engine, String epName) {
    final key = buildBlacklistKey(engine: engine, epName: epName);
    if (_inMemoryBlacklist.contains(key)) return true;
    final entries = _readBlacklistEntriesSync();
    final found = entries.containsKey(key);
    if (found) {
      _inMemoryBlacklist.add(key);
    }
    return found;
  }

  Map<String, dynamic>? getBlacklistEntrySync(
    TtsEngineType engine,
    String epName,
  ) {
    final key = buildBlacklistKey(engine: engine, epName: epName);
    final entries = _readBlacklistEntriesSync();
    return entries[key];
  }

  bool hasAnyBlacklistedEntriesSync() {
    if (_inMemoryBlacklist.isNotEmpty) return true;
    return _readBlacklistEntriesSync().isNotEmpty;
  }

  /// Returns sorted, deduplicated `<engine>/<EP>` labels (e.g. `piper/XNNPACK`)
  /// currently blacklisted for this ORT + OS combination.
  List<String> listBlacklistedEpLabelsSync() {
    final labels = <String>{};
    for (final key in _inMemoryBlacklist) {
      final parts = key.split('|');
      if (parts.length >= 2 && parts[0].isNotEmpty && parts[1].isNotEmpty) {
        labels.add('${parts[0]}/${parts[1]}');
      }
    }
    final entries = _readBlacklistEntriesSync();
    for (final entry in entries.entries) {
      final map = entry.value;
      final engine = map['engine']?.toString();
      final ep = map['ep']?.toString();
      if (engine != null &&
          engine.isNotEmpty &&
          ep != null &&
          ep.isNotEmpty) {
        labels.add('$engine/$ep');
      } else {
        final parts = entry.key.split('|');
        if (parts.length >= 2 && parts[0].isNotEmpty && parts[1].isNotEmpty) {
          labels.add('${parts[0]}/${parts[1]}');
        }
      }
    }
    final sorted = labels.toList()..sort();
    return List<String>.unmodifiable(sorted);
  }

  void recordFailureSync({
    required TtsEngineType engine,
    required String epName,
    required String stage,
    required String reason,
  }) {
    if (epName == 'CPU') return;
    final key = buildBlacklistKey(engine: engine, epName: epName);
    _inMemoryBlacklist.add(key);
    final entries = _readBlacklistEntriesSync();
    entries[key] = <String, dynamic>{
      'engine': engine.name,
      'ep': epName,
      'ortVersion': ortVersion,
      'osVersion': _osVersion,
      'stage': stage,
      'reason': reason,
      'recordedAtUtc': DateTime.now().toUtc().toIso8601String(),
    };
    _writeBlacklistEntriesSync(entries);
  }

  /// Writes the pre-flight sentinel synchronously immediately before a
  /// blocking native call (`createSession` or first `runInference`).
  void writeInflightSentinelSync({
    required TtsEngineType engine,
    required String epName,
    required String stage,
  }) {
    if (epName == 'CPU') return;
    final file = _inflightFile;
    if (file == null) return;
    try {
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      final payload = jsonEncode(<String, dynamic>{
        'engine': engine.name,
        'ep': epName,
        'stage': stage,
        'ortVersion': ortVersion,
        'osVersion': _osVersion,
        'timestampMs': DateTime.now().toUtc().millisecondsSinceEpoch,
      });
      file.writeAsStringSync(payload, flush: true);
    } catch (_) {}
  }

  /// Clears the pre-flight sentinel immediately when the blocking native call
  /// completes or raises a handled exception.
  void clearInflightSentinelSync() {
    final file = _inflightFile;
    if (file == null) return;
    try {
      if (file.existsSync()) {
        file.deleteSync();
      }
    } catch (_) {}
  }

  /// Checks whether a previous native call died abruptly while holding the
  /// sentinel, promotes that `(engine, ep)` into the blacklist, and deletes
  /// the stale sentinel.
  Future<RecoveredInflightEpCrash?> recoverCrashedInflightEp() async {
    await ensureSupportDir();
    return recoverCrashedInflightEpSync();
  }

  RecoveredInflightEpCrash? recoverCrashedInflightEpSync() {
    final file = _inflightFile;
    if (file == null || !file.existsSync()) return null;
    try {
      final raw = file.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      final engineName = decoded['engine']?.toString();
      final epName = decoded['ep']?.toString();
      final stage = decoded['stage']?.toString() ?? 'unknown';
      final recordedOrt = decoded['ortVersion']?.toString();
      final recordedOs = decoded['osVersion']?.toString();

      final engine = TtsEngineType.values.where((e) => e.name == engineName).firstOrNull;
      if (engine == null || epName == null || epName.isEmpty || epName == 'CPU') {
        return null;
      }

      if (recordedOrt == ortVersion && recordedOs == _osVersion) {
        recordFailureSync(
          engine: engine,
          epName: epName,
          stage: 'crash_$stage',
          reason: 'Native crash or process kill during $stage',
        );
        return RecoveredInflightEpCrash(
          engine: engine,
          epName: epName,
          stage: stage,
        );
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      clearInflightSentinelSync();
    }
  }

  Future<void> clearBlacklist() async {
    await ensureSupportDir();
    _inMemoryBlacklist.clear();
    clearInflightSentinelSync();
    final file = _blacklistFile;
    if (file != null && file.existsSync()) {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  /// Resolves the EP plan for Kokoro.
  ///
  /// Kokoro always stays on CPU under `auto`, `cpuOnly`, and `experimental`
  /// modes (verified INT8 NNAPI/XNNPACK/WebGPU regressions on Android), while
  /// honoring explicit [explicitProviders] (for benchmarks/testing, gating
  /// NNAPI to API >= 29).
  Future<ResolvedEngineEpPlan> resolveKokoroPlan({
    required TtsAccelerationMode mode,
    List<OrtProvider>? explicitProviders,
    bool bypassBlacklist = false,
  }) async {
    await ensureSupportDir();

    if (explicitProviders != null && explicitProviders.isNotEmpty) {
      final nonCpu = explicitProviders.where((p) => p != OrtProvider.CPU).firstOrNull;
      if (nonCpu != null) {
        if (nonCpu == OrtProvider.NNAPI &&
            _androidApiLevelOverride != null &&
            _androidApiLevelOverride < kMinNnapiApiLevel) {
          return ResolvedEngineEpPlan(
            requestedMode: mode,
            providerName: 'CPU',
            ortProviders: const [OrtProvider.CPU],
            piperProvider: PiperExecutionProvider.cpu,
            fallbackReason:
                'NNAPI requires Android API >= $kMinNnapiApiLevel',
          );
        }
        if (!bypassBlacklist && isBlacklistedSync(TtsEngineType.kokoro, nonCpu.name)) {
          final entry = getBlacklistEntrySync(TtsEngineType.kokoro, nonCpu.name);
          return ResolvedEngineEpPlan(
            requestedMode: mode,
            providerName: 'CPU',
            ortProviders: const [OrtProvider.CPU],
            piperProvider: PiperExecutionProvider.cpu,
            fallbackReason:
                entry?['reason']?.toString() ??
                '${nonCpu.name} disabled after previous failure',
            hasBlacklistedEp: true,
          );
        }
        return ResolvedEngineEpPlan(
          requestedMode: mode,
          providerName: nonCpu.name,
          ortProviders: explicitProviders,
          piperProvider: PiperExecutionProvider.cpu,
          hasBlacklistedEp: hasAnyBlacklistedEntriesSync(),
        );
      }
      return ResolvedEngineEpPlan(
        requestedMode: mode,
        providerName: 'CPU',
        ortProviders: const [OrtProvider.CPU],
        piperProvider: PiperExecutionProvider.cpu,
        hasBlacklistedEp: hasAnyBlacklistedEntriesSync(),
      );
    }

    return ResolvedEngineEpPlan(
      requestedMode: mode,
      providerName: 'CPU',
      ortProviders: const [OrtProvider.CPU],
      piperProvider: PiperExecutionProvider.cpu,
      hasBlacklistedEp: hasAnyBlacklistedEntriesSync(),
    );
  }

  /// Resolves the EP plan for Piper.
  ///
  /// - `auto` / `cpuOnly` -> `CPU`
  /// - `experimental` (Android) -> `XNNPACK` (falling back to `CPU` if blacklisted)
  Future<ResolvedEngineEpPlan> resolvePiperPlan({
    required TtsAccelerationMode mode,
    PiperExecutionProvider? explicitProvider,
    int explicitEpFlags = PiperNnapiFlags.none,
    bool bypassBlacklist = false,
  }) async {
    await ensureSupportDir();

    if (explicitProvider != null) {
      if (explicitProvider == PiperExecutionProvider.nnapi &&
          _androidApiLevelOverride != null &&
          _androidApiLevelOverride < kMinNnapiApiLevel) {
        return ResolvedEngineEpPlan(
          requestedMode: mode,
          providerName: 'CPU',
          ortProviders: const [OrtProvider.CPU],
          piperProvider: PiperExecutionProvider.cpu,
          fallbackReason: 'NNAPI requires Android API >= $kMinNnapiApiLevel',
        );
      }
      if (explicitProvider != PiperExecutionProvider.cpu &&
          !bypassBlacklist &&
          isBlacklistedSync(TtsEngineType.piper, explicitProvider.ortName)) {
        final entry = getBlacklistEntrySync(
          TtsEngineType.piper,
          explicitProvider.ortName,
        );
        return ResolvedEngineEpPlan(
          requestedMode: mode,
          providerName: 'CPU',
          ortProviders: const [OrtProvider.CPU],
          piperProvider: PiperExecutionProvider.cpu,
          fallbackReason:
              entry?['reason']?.toString() ??
              '${explicitProvider.ortName} disabled after previous failure',
          hasBlacklistedEp: true,
        );
      }
      return ResolvedEngineEpPlan(
        requestedMode: mode,
        providerName: explicitProvider.ortName,
        ortProviders: explicitProvider == PiperExecutionProvider.cpu
            ? const [OrtProvider.CPU]
            : [
                explicitProvider == PiperExecutionProvider.xnnpack
                    ? OrtProvider.XNNPACK
                    : OrtProvider.NNAPI,
                OrtProvider.CPU,
              ],
        piperProvider: explicitProvider,
        epFlags: explicitProvider == PiperExecutionProvider.nnapi
            ? (explicitEpFlags != 0
                  ? explicitEpFlags
                  : PiperNnapiFlags.cpuDisabled)
            : explicitEpFlags,
        hasBlacklistedEp: hasAnyBlacklistedEntriesSync(),
      );
    }

    if (!_isAndroid || mode != TtsAccelerationMode.experimental) {
      return ResolvedEngineEpPlan(
        requestedMode: mode,
        providerName: 'CPU',
        ortProviders: const [OrtProvider.CPU],
        piperProvider: PiperExecutionProvider.cpu,
        hasBlacklistedEp: hasAnyBlacklistedEntriesSync(),
      );
    }

    const candidate = PiperExecutionProvider.xnnpack;
    if (isBlacklistedSync(TtsEngineType.piper, candidate.ortName)) {
      final entry = getBlacklistEntrySync(
        TtsEngineType.piper,
        candidate.ortName,
      );
      return ResolvedEngineEpPlan(
        requestedMode: mode,
        providerName: 'CPU',
        ortProviders: const [OrtProvider.CPU],
        piperProvider: PiperExecutionProvider.cpu,
        fallbackReason:
            entry?['reason']?.toString() ??
            '${candidate.ortName} disabled after previous failure',
        hasBlacklistedEp: true,
      );
    }

    return ResolvedEngineEpPlan(
      requestedMode: mode,
      providerName: candidate.ortName,
      ortProviders: const [OrtProvider.XNNPACK, OrtProvider.CPU],
      piperProvider: candidate,
      hasBlacklistedEp: hasAnyBlacklistedEntriesSync(),
    );
  }

  /// Clears `<supportDir>/tts_ep_blacklist.json` and `tts_ep_inflight.json`
  /// directly on disk (used by Settings reset even before a worker exists).
  static Future<void> clearPersistedFiles({
    Future<Directory> Function()? supportDirProvider,
  }) async {
    final guard = TtsAccelerationGuard(supportDirProvider: supportDirProvider);
    await guard.clearBlacklist();
  }

  /// Reads persisted blacklisted `<engine>/<EP>` labels asynchronously without
  /// instantiating a TTS isolate or `AudioPlayer`.
  static Future<List<String>> readPersistedBlacklistedEps({
    Future<Directory> Function()? supportDirProvider,
    bool? isAndroidOverride,
    String? osVersionOverride,
  }) async {
    final guard = TtsAccelerationGuard(
      supportDirProvider: supportDirProvider,
      isAndroidOverride: isAndroidOverride,
      osVersionOverride: osVersionOverride,
    );
    await guard.ensureSupportDir();
    return guard.listBlacklistedEpLabelsSync();
  }
}
