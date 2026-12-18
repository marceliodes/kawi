import 'dart:typed_data';

/// Encodes raw PCM audio samples into a standard RIFF/WAVE file format byte array.
///
/// [samples] contains floating point audio samples normalized to the range [-1.0, 1.0].
/// [sampleRate] is the audio sample rate in Hz (e.g. 24000 for Kokoro, 22050 for Piper).
/// [numChannels] is 1 for mono (default), 2 for stereo.
/// [trailingSilenceMs] appends that many milliseconds of zero-PCM silence at the end
/// so platform audio backends (notably Windows Media Foundation / WASAPI) drain pure
/// silence at EOF instead of repeating the final speech buffer.
/// Output is a standard 16-bit signed PCM WAV buffer (AudioFormat = 1).
Uint8List encodeWav({
  required List<double> samples,
  required int sampleRate,
  int numChannels = 1,
  int trailingSilenceMs = 0,
}) {
  final silenceSamples = trailingSilenceMs > 0
      ? (sampleRate * trailingSilenceMs / 1000).round() * numChannels
      : 0;
  final numSamples = samples.length;
  final totalSamples = numSamples + silenceSamples;
  const bitsPerSample = 16;
  const bytesPerSample = bitsPerSample ~/ 8;
  final subchunk2Size = totalSamples * bytesPerSample;
  final chunkSize = 36 + subchunk2Size;
  final byteRate = sampleRate * numChannels * bytesPerSample;
  final blockAlign = numChannels * bytesPerSample;

  // Dart zero-initializes Uint8List, so trailing silence samples are already 0.
  final bytes = Uint8List(44 + subchunk2Size);
  final header = ByteData.sublistView(bytes, 0, 44);

  // RIFF Chunk Descriptor
  // 'RIFF'
  header.setUint8(0, 0x52);
  header.setUint8(1, 0x49);
  header.setUint8(2, 0x46);
  header.setUint8(3, 0x46);
  header.setUint32(4, chunkSize, Endian.little);
  // 'WAVE'
  header.setUint8(8, 0x57);
  header.setUint8(9, 0x41);
  header.setUint8(10, 0x56);
  header.setUint8(11, 0x45);

  // 'fmt ' Subchunk
  header.setUint8(12, 0x66);
  header.setUint8(13, 0x6D);
  header.setUint8(14, 0x74);
  header.setUint8(15, 0x20);
  header.setUint32(16, 16, Endian.little); // Subchunk1Size for PCM
  header.setUint16(20, 1, Endian.little); // AudioFormat 1 = PCM
  header.setUint16(22, numChannels, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, byteRate, Endian.little);
  header.setUint16(32, blockAlign, Endian.little);
  header.setUint16(34, bitsPerSample, Endian.little);

  // 'data' Subchunk
  header.setUint8(36, 0x64);
  header.setUint8(37, 0x61);
  header.setUint8(38, 0x74);
  header.setUint8(39, 0x61);
  header.setUint32(40, subchunk2Size, Endian.little);

  // Convert float samples [-1.0, 1.0] to 16-bit signed PCM
  if (Endian.host == Endian.little) {
    final pcmView = Int16List.view(
      bytes.buffer,
      bytes.offsetInBytes + 44,
      numSamples,
    );
    for (var i = 0; i < numSamples; i++) {
      final s = samples[i];
      final int pcm16;
      if (s.isNaN) {
        pcm16 = 0;
      } else if (s >= 1.0) {
        pcm16 = 32767;
      } else if (s <= -1.0) {
        pcm16 = -32768;
      } else if (s < 0.0) {
        pcm16 = (s * 32768.0).round();
      } else {
        pcm16 = (s * 32767.0).round();
      }
      pcmView[i] = pcm16;
    }
  } else {
    final body = ByteData.sublistView(bytes, 44);
    var offset = 0;
    for (var i = 0; i < numSamples; i++) {
      final s = samples[i];
      final int pcm16;
      if (s.isNaN) {
        pcm16 = 0;
      } else if (s >= 1.0) {
        pcm16 = 32767;
      } else if (s <= -1.0) {
        pcm16 = -32768;
      } else if (s < 0.0) {
        pcm16 = (s * 32768.0).round();
      } else {
        pcm16 = (s * 32767.0).round();
      }
      body.setInt16(offset, pcm16, Endian.little);
      offset += 2;
    }
  }

  return bytes;
}

class _WavChunkLayout {
  const _WavChunkLayout({
    required this.sampleRate,
    required this.numChannels,
    required this.bitsPerSample,
    required this.byteRate,
    required this.blockAlign,
    required this.dataSizeOffset,
    required this.dataOffset,
    required this.dataSize,
  });

  final int sampleRate;
  final int numChannels;
  final int bitsPerSample;
  final int byteRate;
  final int blockAlign;
  final int dataSizeOffset;
  final int dataOffset;
  final int dataSize;
}

bool _matchesChunkId(Uint8List bytes, int offset, int a, int b, int c, int d) {
  return bytes[offset] == a &&
      bytes[offset + 1] == b &&
      bytes[offset + 2] == c &&
      bytes[offset + 3] == d;
}

/// Scans RIFF/WAVE subchunks dynamically to locate `'fmt '` and `'data'`.
/// Returns `null` if [wavBytes] is not a valid PCM/WAVE buffer.
_WavChunkLayout? _parseWavLayout(Uint8List wavBytes) {
  if (wavBytes.length < 12) return null;
  if (!_matchesChunkId(wavBytes, 0, 0x52, 0x49, 0x46, 0x46) || // 'RIFF'
      !_matchesChunkId(wavBytes, 8, 0x57, 0x41, 0x56, 0x45)) {
    // 'WAVE'
    return null;
  }

  final view = ByteData.sublistView(wavBytes);
  int? sampleRate;
  int? numChannels;
  int? bitsPerSample;
  int? byteRate;
  int? blockAlign;
  int? dataSizeOffset;
  int? dataOffset;
  int? dataSize;

  var offset = 12;
  while (offset + 8 <= wavBytes.length) {
    final chunkSize = view.getUint32(offset + 4, Endian.little);
    final payloadStart = offset + 8;

    if (_matchesChunkId(wavBytes, offset, 0x66, 0x6D, 0x74, 0x20)) {
      // 'fmt '
      if (chunkSize < 16 || payloadStart + 16 > wavBytes.length) {
        return null;
      }
      numChannels = view.getUint16(payloadStart + 2, Endian.little);
      sampleRate = view.getUint32(payloadStart + 4, Endian.little);
      byteRate = view.getUint32(payloadStart + 8, Endian.little);
      blockAlign = view.getUint16(payloadStart + 12, Endian.little);
      bitsPerSample = view.getUint16(payloadStart + 14, Endian.little);
    } else if (_matchesChunkId(wavBytes, offset, 0x64, 0x61, 0x74, 0x61)) {
      // 'data'
      dataSizeOffset = offset + 4;
      dataOffset = payloadStart;
      final available = wavBytes.length - payloadStart;
      dataSize = chunkSize <= available ? chunkSize : available;
      if (sampleRate != null && numChannels != null && bitsPerSample != null) {
        break;
      }
    }

    // Subchunks are word-aligned (padded with 1 byte if chunkSize is odd).
    final paddedSize = chunkSize.isOdd ? chunkSize + 1 : chunkSize;
    final nextOffset = payloadStart + paddedSize;
    if (nextOffset <= offset || nextOffset > wavBytes.length) {
      break;
    }
    offset = nextOffset;
  }

  if (sampleRate == null ||
      sampleRate <= 0 ||
      numChannels == null ||
      numChannels <= 0 ||
      bitsPerSample == null ||
      bitsPerSample <= 0 ||
      byteRate == null ||
      blockAlign == null ||
      blockAlign <= 0 ||
      dataSizeOffset == null ||
      dataOffset == null ||
      dataSize == null) {
    return null;
  }

  final effectiveByteRate =
      byteRate > 0 ? byteRate : sampleRate * blockAlign;
  return _WavChunkLayout(
    sampleRate: sampleRate,
    numChannels: numChannels,
    bitsPerSample: bitsPerSample,
    byteRate: effectiveByteRate,
    blockAlign: blockAlign,
    dataSizeOffset: dataSizeOffset,
    dataOffset: dataOffset,
    dataSize: dataSize,
  );
}

/// Appends [trailingSilenceMs] milliseconds of PCM silence to the `'data'`
/// subchunk of an existing RIFF/WAVE buffer, updating RIFF and `'data'` sizes.
///
/// Scans RIFF subchunks dynamically instead of assuming a fixed 44-byte header,
/// preserving any extra chunks (e.g. `LIST`/`INFO`/`JUNK`) before or after `'data'`.
/// Returns [wavBytes] unchanged if [trailingSilenceMs] <= 0 or the header is invalid.
Uint8List appendSilenceToWav(
  Uint8List wavBytes, {
  required int trailingSilenceMs,
}) {
  if (trailingSilenceMs <= 0) return wavBytes;
  final layout = _parseWavLayout(wavBytes);
  if (layout == null) return wavBytes;

  final silenceFrames = (layout.sampleRate * trailingSilenceMs / 1000).round();
  final silenceBytes = silenceFrames * layout.blockAlign;
  if (silenceBytes <= 0) return wavBytes;

  final dataEnd = layout.dataOffset + layout.dataSize;
  final trailingBytesLength = wavBytes.length - dataEnd;
  final out = Uint8List(wavBytes.length + silenceBytes);

  // Copy everything up to the end of the original 'data' payload.
  out.setRange(0, dataEnd, wavBytes, 0);

  // For 8-bit unsigned PCM, silence is 0x80; for 16/24/32-bit PCM, it is 0x00 (default).
  if (layout.bitsPerSample == 8) {
    out.fillRange(dataEnd, dataEnd + silenceBytes, 0x80);
  }

  // Preserve any trailing chunks that followed the 'data' subchunk.
  if (trailingBytesLength > 0) {
    out.setRange(
      dataEnd + silenceBytes,
      out.length,
      wavBytes,
      dataEnd,
    );
  }

  final outView = ByteData.sublistView(out);
  outView.setUint32(4, out.length - 8, Endian.little);
  outView.setUint32(
    layout.dataSizeOffset,
    layout.dataSize + silenceBytes,
    Endian.little,
  );
  return out;
}

/// Estimates the duration in milliseconds of a RIFF/WAVE PCM buffer by
/// scanning its `'fmt '` and `'data'` subchunks dynamically.
/// Returns `0` if the buffer is invalid or empty.
int estimateWavDurationMs(Uint8List wavBytes) {
  final layout = _parseWavLayout(wavBytes);
  if (layout == null || layout.byteRate <= 0 || layout.dataSize <= 0) {
    return 0;
  }
  return ((layout.dataSize / layout.byteRate) * 1000).round();
}
