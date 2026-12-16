import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/utils/wav_encoder.dart';

void main() {
  group('WavEncoder Tests', () {
    test('encodes empty samples list to valid 44-byte WAV header', () {
      final wav = encodeWav(samples: const [], sampleRate: 24000);
      expect(wav.length, equals(44));

      // RIFF header
      expect(String.fromCharCodes(wav.sublist(0, 4)), equals('RIFF'));
      expect(String.fromCharCodes(wav.sublist(8, 12)), equals('WAVE'));
      expect(String.fromCharCodes(wav.sublist(12, 16)), equals('fmt '));
      expect(String.fromCharCodes(wav.sublist(36, 40)), equals('data'));

      final byteData = ByteData.sublistView(wav);
      expect(byteData.getUint16(20, Endian.little), equals(1)); // AudioFormat = PCM
      expect(byteData.getUint16(22, Endian.little), equals(1)); // Mono
      expect(byteData.getUint32(24, Endian.little), equals(24000)); // Sample rate
      expect(byteData.getUint16(34, Endian.little), equals(16)); // Bits per sample
      expect(byteData.getUint32(40, Endian.little), equals(0)); // Subchunk2Size (data size)
    });

    test('encodes normalized float samples to 16-bit PCM correctly', () {
      // 0.0 -> 0
      // 1.0 -> 32767
      // -1.0 -> -32768
      final samples = [0.0, 1.0, -1.0, 0.5, -0.5];
      final wav = encodeWav(samples: samples, sampleRate: 22050);

      expect(wav.length, equals(44 + samples.length * 2));

      final byteData = ByteData.sublistView(wav);
      expect(byteData.getUint32(24, Endian.little), equals(22050));
      expect(byteData.getUint32(40, Endian.little), equals(10));

      expect(byteData.getInt16(44, Endian.little), equals(0));
      expect(byteData.getInt16(46, Endian.little), equals(32767));
      expect(byteData.getInt16(48, Endian.little), equals(-32768));
      expect(byteData.getInt16(50, Endian.little), inInclusiveRange(16380, 16385));
      expect(byteData.getInt16(52, Endian.little), inInclusiveRange(-16385, -16380));
    });

    test('clamps out-of-range float values and NaN safely', () {
      final samples = [2.5, -3.0, double.nan];
      final wav = encodeWav(samples: samples, sampleRate: 24000);

      final byteData = ByteData.sublistView(wav);
      expect(byteData.getInt16(44, Endian.little), equals(32767));
      expect(byteData.getInt16(46, Endian.little), equals(-32768));
      expect(byteData.getInt16(48, Endian.little), equals(0));
    });

    test('produces byte-exact RIFF/WAVE output matching reference ByteData encoder', () {
      final samples = Float32List.fromList([
        0.0,
        1.0,
        -1.0,
        0.12345,
        -0.6789,
        0.99999,
        -0.99999,
        1.75,
        -2.25,
      ]);
      final wav = encodeWav(
        samples: samples,
        sampleRate: 24000,
        numChannels: 2,
      );

      final subchunk2Size = samples.length * 2;
      final expected = ByteData(44 + subchunk2Size)
        ..setUint8(0, 0x52)
        ..setUint8(1, 0x49)
        ..setUint8(2, 0x46)
        ..setUint8(3, 0x46)
        ..setUint32(4, 36 + subchunk2Size, Endian.little)
        ..setUint8(8, 0x57)
        ..setUint8(9, 0x41)
        ..setUint8(10, 0x56)
        ..setUint8(11, 0x45)
        ..setUint8(12, 0x66)
        ..setUint8(13, 0x6D)
        ..setUint8(14, 0x74)
        ..setUint8(15, 0x20)
        ..setUint32(16, 16, Endian.little)
        ..setUint16(20, 1, Endian.little)
        ..setUint16(22, 2, Endian.little)
        ..setUint32(24, 24000, Endian.little)
        ..setUint32(28, 24000 * 2 * 2, Endian.little)
        ..setUint16(32, 4, Endian.little)
        ..setUint16(34, 16, Endian.little)
        ..setUint8(36, 0x64)
        ..setUint8(37, 0x61)
        ..setUint8(38, 0x74)
        ..setUint8(39, 0x61)
        ..setUint32(40, subchunk2Size, Endian.little);
      for (var i = 0; i < samples.length; i++) {
        final s = samples[i].clamp(-1.0, 1.0);
        final pcm16 = s < 0
            ? (s * 32768.0).round().clamp(-32768, 32767)
            : (s * 32767.0).round().clamp(-32768, 32767);
        expected.setInt16(44 + i * 2, pcm16, Endian.little);
      }

      expect(wav, equals(expected.buffer.asUint8List()));
    });
  });
}
