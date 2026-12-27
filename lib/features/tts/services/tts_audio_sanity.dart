import 'dart:math' as math;
import 'dart:typed_data';

import '../../../core/utils/wav_encoder.dart';

/// Result of verifying a synthesized audio output for corruption or silence.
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

/// Validates raw Float32 PCM samples (expected in `[-1.0, 1.0]`) in a single
/// pass without allocating WAV buffers.
AudioSanityResult validateRawFloatSamples(
  Float32List samples, {
  int sampleRate = 24000,
  double minRms = 1e-4,
  double minAcRms = 1e-4,
  double maxRailedRatio = 0.95,
}) {
  if (samples.isEmpty) {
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

  var nonFiniteCount = 0;
  var sum = 0.0;
  var sumSq = 0.0;
  var railedCount = 0;
  final count = samples.length;

  for (var i = 0; i < count; i++) {
    final s = samples[i];
    if (s.isNaN || s.isInfinite) {
      nonFiniteCount++;
      continue;
    }
    if (s >= 1.0 || s <= -1.0) {
      railedCount++;
    }
    sum += s;
    sumSq += s * s;
  }

  if (nonFiniteCount > 0) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: 0,
      wavDurationMs: 0,
      sampleCount: count,
      rms: 0.0,
      acRms: 0.0,
      railedRatio: 0.0,
      nonFiniteCount: nonFiniteCount,
      failureReason: 'Found $nonFiniteCount NaN/Inf raw float32 sample(s)',
    );
  }

  final durationMs = sampleRate > 0 ? ((count / sampleRate) * 1000).round() : 0;
  final mean = sum / count;
  final meanSq = sumSq / count;
  final rms = math.sqrt(meanSq);
  final acVariance = math.max(0.0, meanSq - mean * mean);
  final acRms = math.sqrt(acVariance);
  final railedRatio = railedCount / count;

  if (rms < minRms) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: durationMs,
      wavDurationMs: durationMs,
      sampleCount: count,
      rms: rms,
      acRms: acRms,
      railedRatio: railedRatio,
      nonFiniteCount: 0,
      failureReason:
          'Silent output (RMS=${rms.toStringAsExponential(2)} < $minRms)',
    );
  }

  if (acRms < minAcRms) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: durationMs,
      wavDurationMs: durationMs,
      sampleCount: count,
      rms: rms,
      acRms: acRms,
      railedRatio: railedRatio,
      nonFiniteCount: 0,
      failureReason:
          'Constant DC output (acRMS=${acRms.toStringAsExponential(2)})',
    );
  }

  if (railedRatio >= maxRailedRatio) {
    return AudioSanityResult(
      passed: false,
      speechDurationMs: durationMs,
      wavDurationMs: durationMs,
      sampleCount: count,
      rms: rms,
      acRms: acRms,
      railedRatio: railedRatio,
      nonFiniteCount: 0,
      failureReason:
          'Full-scale clipped/railed output (${(railedRatio * 100).toStringAsFixed(1)}% at ±1.0)',
    );
  }

  return AudioSanityResult(
    passed: true,
    speechDurationMs: durationMs,
    wavDurationMs: durationMs,
    sampleCount: count,
    rms: rms,
    acRms: acRms,
    railedRatio: railedRatio,
    nonFiniteCount: 0,
  );
}

/// Validates synthesized WAV audio (and optional raw Float32 samples before WAV
/// encoding) to ensure non-empty, finite, non-silent, non-railed speech output.
AudioSanityResult validateBenchmarkAudio({
  required Uint8List wavBytes,
  Float32List? rawFloatSamples,
  int trailingSilenceMs = 150,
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

/// Convenience alias validating a synthesized WAV buffer via [validateBenchmarkAudio].
AudioSanityResult validateSynthesizedAudio({
  required Uint8List wavBytes,
  Float32List? rawFloatSamples,
  int trailingSilenceMs = 0,
}) => validateBenchmarkAudio(
  wavBytes: wavBytes,
  rawFloatSamples: rawFloatSamples,
  trailingSilenceMs: trailingSilenceMs,
);

/// Helper re-export check for WAV duration estimation in tests.
int estimateSanitizedWavDurationMs(Uint8List wavBytes) =>
    estimateWavDurationMs(wavBytes);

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
