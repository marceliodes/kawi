import 'dart:typed_data';

abstract final class BmpEncoder {
  static Uint8List _allocateBmpBuffer(int width, int height) {
    final rowSize = width * 4;
    final pixelArraySize = rowSize * height;
    final fileSize = 54 + pixelArraySize;

    final data = ByteData(fileSize);

    // 14-byte BMP Header
    data.setUint8(0, 0x42); // 'B'
    data.setUint8(1, 0x4D); // 'M'
    data.setUint32(2, fileSize, Endian.little);
    data.setUint32(6, 0, Endian.little); // Reserved
    data.setUint32(10, 54, Endian.little); // Offset to pixel data

    // 40-byte DIB Header (BITMAPINFOHEADER)
    data.setUint32(14, 40, Endian.little); // Header size
    data.setInt32(18, width, Endian.little);
    data.setInt32(22, -height, Endian.little); // Negative height = top-down
    data.setUint16(26, 1, Endian.little); // Color planes
    data.setUint16(28, 32, Endian.little); // Bits per pixel (32-bit BGRA)
    data.setUint32(30, 0, Endian.little); // Compression BI_RGB (uncompressed)
    data.setUint32(34, pixelArraySize, Endian.little);
    data.setInt32(38, 2835, Endian.little); // ~72 DPI horizontal
    data.setInt32(42, 2835, Endian.little); // ~72 DPI vertical
    data.setUint32(46, 0, Endian.little); // Colors in color table
    data.setUint32(50, 0, Endian.little); // Important color count

    return data.buffer.asUint8List();
  }

  /// Encodes tightly packed 3-channel RGB bytes to an opaque 32-bit BMP file
  /// with top-down row order.
  static Uint8List encodeRgb(Uint8List rgb, int width, int height) {
    final bytes = _allocateBmpBuffer(width, height);
    var dest = 54;
    final limit = width * height * 3;
    for (var i = 0; i + 2 < limit && i + 2 < rgb.length; i += 3) {
      bytes[dest++] = rgb[i + 2]; // B
      bytes[dest++] = rgb[i + 1]; // G
      bytes[dest++] = rgb[i]; // R
      bytes[dest++] = 255; // Opaque A
    }
    return bytes;
  }

  /// Encodes raw RGBA bytes to an uncompressed 32-bit BMP file with top-down
  /// row order, compositing any non-opaque pixels onto white paper so
  /// BITMAPINFOHEADER decoders never drop alpha onto black.
  static Uint8List encodeRgba(Uint8List rgba, int width, int height) {
    final bytes = _allocateBmpBuffer(width, height);
    var dest = 54;
    final limit = width * height * 4;
    for (var i = 0; i + 3 < limit && i + 3 < rgba.length; i += 4) {
      final r = rgba[i];
      final g = rgba[i + 1];
      final b = rgba[i + 2];
      final a = rgba[i + 3];
      if (a == 255) {
        bytes[dest++] = b;
        bytes[dest++] = g;
        bytes[dest++] = r;
        bytes[dest++] = 255;
      } else if (a == 0) {
        bytes[dest++] = 255;
        bytes[dest++] = 255;
        bytes[dest++] = 255;
        bytes[dest++] = 255;
      } else {
        final invA = 255 - a;
        bytes[dest++] = (b * a + 255 * invA + 127) ~/ 255;
        bytes[dest++] = (g * a + 255 * invA + 127) ~/ 255;
        bytes[dest++] = (r * a + 255 * invA + 127) ~/ 255;
        bytes[dest++] = 255;
      }
    }

    return bytes;
  }
}
