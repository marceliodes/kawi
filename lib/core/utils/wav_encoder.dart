import 'dart:typed_data';

/// Encodes raw PCM audio samples into a standard RIFF/WAVE file format byte array.
///
/// [samples] contains floating point audio samples normalized to the range [-1.0, 1.0].
/// [sampleRate] is the audio sample rate in Hz (e.g. 24000 for Kokoro, 22050 for Piper).
/// [numChannels] is 1 for mono (default), 2 for stereo.
/// Output is a standard 16-bit signed PCM WAV buffer (AudioFormat = 1).
Uint8List encodeWav({
  required List<double> samples,
  required int sampleRate,
  int numChannels = 1,
}) {
  final numSamples = samples.length;
  const bitsPerSample = 16;
  const bytesPerSample = bitsPerSample ~/ 8;
  final subchunk2Size = numSamples * bytesPerSample;
  final chunkSize = 36 + subchunk2Size;
  final byteRate = sampleRate * numChannels * bytesPerSample;
  final blockAlign = numChannels * bytesPerSample;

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
