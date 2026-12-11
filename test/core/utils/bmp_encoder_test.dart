import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/utils/bmp_encoder.dart';
import 'package:kawi/features/library/services/document_ingestion_service.dart';

void main() {
  test('BmpEncoder.encodeRgba produces valid BMP decoded by dart:ui', () async {
    const width = 16;
    const height = 16;
    final rgba = Uint8List(width * height * 4);
    // Fill with solid red (R=255, G=0, B=0, A=255)
    for (var i = 0; i < rgba.length; i += 4) {
      rgba[i] = 255;
      rgba[i + 1] = 0;
      rgba[i + 2] = 0;
      rgba[i + 3] = 255;
    }

    final bmp = BmpEncoder.encodeRgba(rgba, width, height);
    expect(bmp.length, 54 + (width * height * 4));

    final codec = await ui.instantiateImageCodec(bmp);
    final frame = await codec.getNextFrame();
    expect(frame.image.width, width);
    expect(frame.image.height, height);
  });

  test('BmpEncoder.encodeRgb produces opaque white and colored BMP pixels', () async {
    const width = 2;
    const height = 1;
    // Pixel 0: white (255, 255, 255), Pixel 1: black (0, 0, 0)
    final rgb = Uint8List.fromList([255, 255, 255, 0, 0, 0]);
    final bmp = BmpEncoder.encodeRgb(rgb, width, height);
    expect(bmp.length, 54 + 8);

    // BGRA byte order in pixel array
    expect(bmp.sublist(54, 58), [255, 255, 255, 255]);
    expect(bmp.sublist(58, 62), [0, 0, 0, 255]);

    final codec = await ui.instantiateImageCodec(bmp);
    final frame = await codec.getNextFrame();
    final decoded = await frame.image.toByteData(
      format: ui.ImageByteFormat.rawRgba,
    );
    expect(decoded!.getUint32(0), 0xFFFFFFFF);
    expect(decoded.getUint32(4), 0x000000FF);
  });

  test('BmpEncoder.encodeRgba composites transparent pixels onto white paper', () {
    const width = 3;
    const height = 1;
    final rgba = Uint8List.fromList([
      0, 0, 0, 0, // Transparent black -> opaque white
      0, 0, 0, 128, // 50% black -> mid-gray on white
      10, 20, 30, 255, // Opaque dark pixel -> unchanged
    ]);
    final bmp = BmpEncoder.encodeRgba(rgba, width, height);

    expect(bmp.sublist(54, 58), [255, 255, 255, 255]);
    expect(bmp.sublist(58, 62), [127, 127, 127, 255]);
    expect(bmp.sublist(62, 66), [30, 20, 10, 255]);
  });

  test('DocumentIngestionService.hasTransparentBmpAlpha detects legacy alpha:1 BMPs', () {
    // Construct a legacy 32-bit BMP with transparent-black background (A=0)
    // and one opaque black pixel (simulating MuPDF alpha:1 output before fix).
    final rgba = Uint8List.fromList([
      0, 0, 0, 255,
      255, 255, 255, 255,
    ]);
    final opaqueBmp = BmpEncoder.encodeRgba(rgba, 2, 1);
    expect(DocumentIngestionService.hasTransparentBmpAlpha(opaqueBmp), isFalse);

    final legacyTransparentBmp = Uint8List.fromList(opaqueBmp);
    legacyTransparentBmp[57] = 0; // Set first pixel alpha byte to 0
    expect(
      DocumentIngestionService.hasTransparentBmpAlpha(legacyTransparentBmp),
      isTrue,
    );
  });
}
