import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:kawi/features/tts/benchmark/tts_benchmark_runner.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:piper_tts/piper_tts.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const _TtsBenchmarkApp());
}

enum _EngineSelection {
  all('All (Kokoro + Piper)', [TtsEngineType.kokoro, TtsEngineType.piper]),
  kokoroOnly('Kokoro only', [TtsEngineType.kokoro]),
  piperOnly('Piper only', [TtsEngineType.piper]);

  const _EngineSelection(this.label, this.engines);
  final String label;
  final List<TtsEngineType> engines;

  static _EngineSelection fromEngines(List<TtsEngineType> engines) {
    final hasKokoro = engines.contains(TtsEngineType.kokoro);
    final hasPiper = engines.contains(TtsEngineType.piper);
    if (hasKokoro && !hasPiper) return _EngineSelection.kokoroOnly;
    if (!hasKokoro && hasPiper) return _EngineSelection.piperOnly;
    return _EngineSelection.all;
  }
}

@immutable
class _PiperThreadChoice {
  const _PiperThreadChoice._(this.mode, this.threads, this.label);

  const _PiperThreadChoice.ortDefault()
    : this._(PiperThreadMode.ortDefault, null, 'ORT Default');

  const _PiperThreadChoice.autoProfiled()
    : this._(PiperThreadMode.autoProfiled, null, 'Auto');

  const _PiperThreadChoice.explicit(int count)
    : this._(PiperThreadMode.explicit, count, '$count');

  final PiperThreadMode mode;
  final int? threads;
  final String label;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is _PiperThreadChoice &&
            other.mode == mode &&
            other.threads == threads);
  }

  @override
  int get hashCode => Object.hash(mode, threads);
}

enum _KokoroMemPatternChoice {
  autoDefault(null),
  off(false),
  on(true);

  const _KokoroMemPatternChoice(this.value);
  final bool? value;

  static _KokoroMemPatternChoice fromValue(bool? value) {
    if (value == false) return _KokoroMemPatternChoice.off;
    if (value == true) return _KokoroMemPatternChoice.on;
    return _KokoroMemPatternChoice.autoDefault;
  }

  String get label {
    if (value == null) {
      return Platform.isAndroid ? 'Auto (OFF)' : 'Auto (ON)';
    }
    return value! ? 'ON' : 'OFF';
  }
}

class _TtsBenchmarkApp extends StatelessWidget {
  const _TtsBenchmarkApp();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Kawi TTS Benchmark',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: const _TtsBenchmarkScreen(),
    );
  }
}

class _TtsBenchmarkScreen extends StatefulWidget {
  const _TtsBenchmarkScreen();

  @override
  State<_TtsBenchmarkScreen> createState() => _TtsBenchmarkScreenState();
}

class _TtsBenchmarkScreenState extends State<_TtsBenchmarkScreen> {
  final TtsBenchmarkConfig _baseConfig = TtsBenchmarkConfig.fromEnvironment();
  final List<String> _logLines = [];

  late _EngineSelection _selectedEngine;
  late OrtProvider _selectedProvider;
  late int? _selectedThreads;
  late bool _xnnpackTuned;
  late Map<String, String>? _webGpuOptions;
  late bool? _kokoroMemPattern;
  late PiperGraphOptimizationLevel _selectedPiperOptLevel;
  late _PiperThreadChoice _selectedPiperThreads;
  late bool _includeStressSoak;
  List<OrtProvider> _availableProviders = const [OrtProvider.CPU];
  bool _hasCompletedInitialRun = false;

  bool _isRunning = false;
  double _progress = 0.0;
  String _status = 'Starting TTS benchmark...';
  TtsBenchmarkReport? _report;
  String? _fatalError;

  @override
  void initState() {
    super.initState();
    _selectedEngine = _EngineSelection.fromEngines(_baseConfig.engines);
    _selectedProvider = _baseConfig.providers.firstWhere(
      (p) => p != OrtProvider.CPU,
      orElse: () => _baseConfig.providers.isNotEmpty
          ? _baseConfig.providers.first
          : OrtProvider.CPU,
    );
    _selectedThreads = _baseConfig.threadsOverride;
    _xnnpackTuned = _baseConfig.xnnpackTuned;
    _webGpuOptions = _baseConfig.webGpuOptions;
    _kokoroMemPattern = _baseConfig.kokoroMemPattern;
    _selectedPiperOptLevel = _baseConfig.piperGraphOptLevel;
    _selectedPiperThreads = switch (_baseConfig.piperThreadMode) {
      PiperThreadMode.ortDefault => const _PiperThreadChoice.ortDefault(),
      PiperThreadMode.autoProfiled => const _PiperThreadChoice.autoProfiled(),
      PiperThreadMode.explicit => _PiperThreadChoice.explicit(
        _baseConfig.piperThreadsOverride ?? _baseConfig.threadsOverride ?? 2,
      ),
    };
    _includeStressSoak = _baseConfig.includeStressSoak;
    _availableProviders = _mergeProviders(
      const [OrtProvider.CPU],
      _selectedProvider,
    );
    unawaited(_initAndAutoRun());
  }

  List<OrtProvider> _mergeProviders(
    List<OrtProvider> detected,
    OrtProvider requiredProvider,
  ) {
    final merged = <OrtProvider>[];
    for (final p in detected) {
      if (!merged.contains(p)) merged.add(p);
    }
    if (!merged.contains(requiredProvider)) {
      merged.insert(0, requiredProvider);
    }
    if (!merged.contains(OrtProvider.CPU)) {
      merged.add(OrtProvider.CPU);
    }
    return merged;
  }

  Future<void> _initAndAutoRun() async {
    try {
      final detected = await OnnxRuntime().getAvailableProviders();
      if (mounted && detected.isNotEmpty) {
        setState(() {
          _availableProviders = _mergeProviders(detected, _selectedProvider);
        });
      }
    } catch (_) {
      // Fall back to default provider list if query fails.
    }
    await _startBenchmark();
  }

  TtsBenchmarkConfig _buildActiveConfig() {
    final providers = buildProviderFallbackChain(_selectedProvider);
    final activeWebGpuOptions = _selectedProvider == OrtProvider.WEBGPU
        ? _webGpuOptions
        : null;
    return _baseConfig.copyWith(
      engines: _selectedEngine.engines,
      providers: providers,
      providersRaw: providers.map((p) => p.name.toLowerCase()).join(','),
      threadsOverride: _selectedThreads,
      clearThreadsOverride: _selectedThreads == null,
      xnnpackTuned: _xnnpackTuned,
      webGpuOptions: activeWebGpuOptions,
      clearWebGpuOptions: activeWebGpuOptions == null,
      kokoroMemPattern: _kokoroMemPattern,
      clearKokoroMemPattern: _kokoroMemPattern == null,
      piperGraphOptLevel: _selectedPiperOptLevel,
      piperThreadMode: _selectedPiperThreads.mode,
      piperThreadsOverride: _selectedPiperThreads.threads,
      clearPiperThreadsOverride: _selectedPiperThreads.threads == null,
      includeStressSoak: _includeStressSoak,
    );
  }

  Future<void> _startBenchmark() async {
    if (_isRunning) return;
    final activeConfig = _buildActiveConfig();
    final xnnpackNote = _selectedProvider == OrtProvider.XNNPACK
        ? ', xnnpackTuned=$_xnnpackTuned'
        : '';
    final webGpuNote = _selectedProvider == OrtProvider.WEBGPU
        ? ', webGpuOptions=${formatProviderOptionsSummary(_webGpuOptions != null && _webGpuOptions!.isNotEmpty ? {'WEBGPU': _webGpuOptions!} : null)}'
        : '';
    final memPatternNote =
        _selectedEngine.engines.contains(TtsEngineType.kokoro)
        ? ', memPattern=${formatKokoroMemPatternSummary(_kokoroMemPattern)}'
        : '';
    final piperNote = _selectedEngine.engines.contains(TtsEngineType.piper)
        ? ', piperOpt=${_selectedPiperOptLevel.ortName}, '
              'piperThreads=${_selectedPiperThreads.label}'
        : '';
    setState(() {
      _isRunning = true;
      _progress = 0.0;
      _status = 'Initializing benchmark...';
      _report = null;
      _fatalError = null;
      _logLines
        ..clear()
        ..add(
          'Starting Kawi TTS Benchmark '
          '(engines=${_selectedEngine.label}, '
          'providers=${activeConfig.providers.map((p) => p.name).join('+')}, '
          'threads=${_selectedThreads?.toString() ?? 'Auto'}$xnnpackNote$webGpuNote$memPatternNote$piperNote)...',
        );
    });

    final runner = TtsBenchmarkRunner(config: activeConfig);
    try {
      final report = await runner.run(
        onProgress: (status, progress) {
          if (!mounted) return;
          setState(() {
            _status = status;
            _progress = progress;
            _logLines.add(status);
          });
        },
      );

      emitBenchmarkReport(report.markdown);

      if (mounted) {
        setState(() {
          _isRunning = false;
          _hasCompletedInitialRun = true;
          _progress = 1.0;
          _status = report.hasFailures
              ? 'Benchmark finished with failures.'
              : 'Benchmark finished successfully.';
          _report = report;
        });
      }

      if (activeConfig.autoExit && _isDesktop) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        exit(report.hasFailures ? 1 : 0);
      }
    } catch (e, st) {
      final errText = 'Benchmark runner error: $e\n$st';
      emitBenchmarkReport(errText);
      if (mounted) {
        setState(() {
          _isRunning = false;
          _hasCompletedInitialRun = true;
          _status = 'Benchmark failed: $e';
          _fatalError = errText;
        });
      }
      if (activeConfig.autoExit && _isDesktop) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        exit(1);
      }
    }
  }

  bool get _isDesktop =>
      Platform.isLinux || Platform.isWindows || Platform.isMacOS;

  Future<void> _copyReport() async {
    final text = _report?.markdown ?? _fatalError;
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Benchmark Markdown report copied to clipboard.'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  List<int?> _threadOptions() {
    final options = <int?>[null, 1, 2, 3, 4];
    if (_selectedThreads != null && !options.contains(_selectedThreads)) {
      options.add(_selectedThreads);
    }
    return options;
  }

  List<_PiperThreadChoice> _piperThreadOptions() {
    final options = <_PiperThreadChoice>[
      const _PiperThreadChoice.ortDefault(),
      const _PiperThreadChoice.autoProfiled(),
      const _PiperThreadChoice.explicit(1),
      const _PiperThreadChoice.explicit(2),
      const _PiperThreadChoice.explicit(4),
    ];
    if (!options.contains(_selectedPiperThreads)) {
      options.add(_selectedPiperThreads);
    }
    return options;
  }

  String _providerLabel(OrtProvider provider) {
    if (provider == OrtProvider.CPU) return 'CPU';
    return '${provider.name} (+CPU)';
  }

  Widget _buildConfigControls() {
    final showKokoroControls =
        _selectedEngine.engines.contains(TtsEngineType.kokoro);
    final showPiperControls =
        _selectedEngine.engines.contains(TtsEngineType.piper);
    final kokoroThreadsLabel =
        _selectedProvider == OrtProvider.XNNPACK && _xnnpackTuned
        ? 'XNNPACK Threads'
        : (showPiperControls ? 'Kokoro Threads' : 'Threads');

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _LabeledDropdown<_EngineSelection>(
              label: 'Engines',
              value: _selectedEngine,
              enabled: !_isRunning,
              items: _EngineSelection.values
                  .map(
                    (e) => DropdownMenuItem(value: e, child: Text(e.label)),
                  )
                  .toList(),
              onChanged: (v) {
                if (v == null) return;
                setState(() => _selectedEngine = v);
              },
            ),
            if (showKokoroControls) ...[
              _LabeledDropdown<OrtProvider>(
                label: 'Provider',
                value: _selectedProvider,
                enabled: !_isRunning,
                items: _availableProviders
                    .map(
                      (p) => DropdownMenuItem(
                        value: p,
                        child: Text(_providerLabel(p)),
                      ),
                    )
                    .toList(),
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _selectedProvider = v);
                },
              ),
              _LabeledDropdown<int?>(
                label: kokoroThreadsLabel,
                value: _selectedThreads,
                enabled: !_isRunning,
                items: _threadOptions()
                    .map(
                      (t) => DropdownMenuItem<int?>(
                        value: t,
                        child: Text(t == null ? 'Auto' : '$t'),
                      ),
                    )
                    .toList(),
                onChanged: (v) {
                  setState(() => _selectedThreads = v);
                },
              ),
              if (_selectedProvider == OrtProvider.XNNPACK)
                FilterChip(
                  label: const Text('Tuned (spin=0, ORT=1)'),
                  selected: _xnnpackTuned,
                  onSelected: _isRunning
                      ? null
                      : (v) => setState(() => _xnnpackTuned = v),
                ),
              if (_selectedProvider == OrtProvider.WEBGPU)
                FilterChip(
                  label: const Text('Tuned (NHWC, validation=off)'),
                  selected:
                      _webGpuOptions != null && _webGpuOptions!.isNotEmpty,
                  onSelected: _isRunning
                      ? null
                      : (v) => setState(
                          () => _webGpuOptions = v ? kTunedWebGpuOptions : null,
                        ),
                ),
              _LabeledDropdown<_KokoroMemPatternChoice>(
                label: 'MemPattern',
                value: _KokoroMemPatternChoice.fromValue(_kokoroMemPattern),
                enabled: !_isRunning,
                items: _KokoroMemPatternChoice.values
                    .map(
                      (choice) => DropdownMenuItem(
                        value: choice,
                        child: Text(choice.label),
                      ),
                    )
                    .toList(),
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _kokoroMemPattern = v.value);
                },
              ),
            ],
            if (showPiperControls) ...[
              _LabeledDropdown<PiperGraphOptimizationLevel>(
                label: 'Piper Opt',
                value: _selectedPiperOptLevel,
                enabled: !_isRunning,
                items: PiperGraphOptimizationLevel.values
                    .map(
                      (opt) => DropdownMenuItem(
                        value: opt,
                        child: Text(opt.shortLabel),
                      ),
                    )
                    .toList(),
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _selectedPiperOptLevel = v);
                },
              ),
              _LabeledDropdown<_PiperThreadChoice>(
                label: 'Piper Threads',
                value: _selectedPiperThreads,
                enabled: !_isRunning,
                items: _piperThreadOptions()
                    .map(
                      (choice) => DropdownMenuItem(
                        value: choice,
                        child: Text(choice.label),
                      ),
                    )
                    .toList(),
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _selectedPiperThreads = v);
                },
              ),
            ],
            FilterChip(
              label: const Text('Stress Soak'),
              selected: _includeStressSoak,
              onSelected: _isRunning
                  ? null
                  : (v) => setState(() => _includeStressSoak = v),
            ),
            FilledButton.icon(
              onPressed: _isRunning ? null : _startBenchmark,
              icon: Icon(
                _hasCompletedInitialRun ? Icons.refresh : Icons.play_arrow,
                size: 18,
              ),
              label: Text(_hasCompletedInitialRun ? 'Re-run' : 'Run'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasOutput = _report != null || _fatalError != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Kawi TTS Benchmark'),
        actions: [
          if (hasOutput)
            IconButton(
              tooltip: 'Copy Markdown Report',
              onPressed: _copyReport,
              icon: const Icon(Icons.copy),
            ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildConfigControls(),
            const SizedBox(height: 12),
            Text(
              _status,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(value: _isRunning ? _progress : 1.0),
            const SizedBox(height: 12),
            if (hasOutput) ...[
              Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: _copyReport,
                    icon: const Icon(Icons.copy, size: 18),
                    label: const Text('Copy Markdown Report'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.black26,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.white24),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      _report?.markdown ?? _fatalError ?? '',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              ),
            ] else ...[
              Expanded(
                child: ListView.builder(
                  itemCount: _logLines.length,
                  itemBuilder: (context, index) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        _logLines[index],
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _LabeledDropdown<T> extends StatelessWidget {
  const _LabeledDropdown({
    required this.label,
    required this.value,
    required this.enabled,
    required this.items,
    required this.onChanged,
  });

  final String label;
  final T value;
  final bool enabled;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label:',
          style: Theme.of(context).textTheme.labelMedium,
        ),
        const SizedBox(width: 6),
        DropdownButton<T>(
          value: value,
          isDense: true,
          items: items,
          onChanged: enabled ? onChanged : null,
        ),
      ],
    );
  }
}
