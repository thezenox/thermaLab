import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:t2s_thermal/capture/flir_fff.dart';

/// The FLIR conversion SousVision applies: grey-body reflection removed,
/// Planck inverted. Atmosphere and window are neutral here (distance 0).
double flirKelvin(num signal, FlirPlanck p, double emissivity, double reflK) {
  final double obj =
      (signal.toDouble() - (1 - emissivity) * p.signal(reflK)) / emissivity;
  return p.b / math.log(p.r1 / (p.r2 * (obj + p.o)) + p.f);
}

FlirPhotoInfo testInfo() => FlirPhotoInfo(
  model: 'Test Cam',
  serial: '12345',
  software: 'thermaLab',
  emissivity: 0.95,
  reflectedK: 23 + 273.15,
  atmK: 20 + 273.15,
  humidity: 0.5,
  rangeMinK: 253.15,
  rangeMaxK: 423.15,
);

/// Extracts the samples of the little-endian 16-bit grey PNG inside the
/// raw record, decoding the chunk framing and zlib stream by hand.
Uint16List decodeEmbeddedPng(Uint8List png, int width, int height) {
  expect(png.sublist(0, 8), <int>[
    0x89,
    0x50,
    0x4e,
    0x47,
    0x0d,
    0x0a,
    0x1a,
    0x0a,
  ]);
  final BytesBuilder idat = BytesBuilder();
  int pos = 8;
  while (pos < png.length) {
    final ByteData v = png.buffer.asByteData(pos, 8);
    final int len = v.getUint32(0);
    final String type = String.fromCharCodes(png.sublist(pos + 4, pos + 8));
    if (type == 'IDAT') {
      idat.add(png.sublist(pos + 8, pos + 8 + len));
    }
    pos += 12 + len;
  }
  final Uint8List raw = Uint8List.fromList(
    ZLibDecoder().convert(idat.toBytes()),
  );
  final ByteData view = ByteData.sublistView(raw);
  final Uint16List out = Uint16List(width * height);
  for (int y = 0; y < height; y++) {
    expect(raw[y * (1 + width * 2)], 0); // filter: none
    for (int x = 0; x < width; x++) {
      out[y * width + x] = view.getUint16(
        y * (1 + width * 2) + 1 + x * 2,
        Endian.little,
      );
    }
  }
  return out;
}

void main() {
  test('signal round-trips through the FLIR Planck model', () {
    const FlirPlanck planck = FlirPlanck();
    final FlirPhotoInfo info = testInfo();
    for (final double c in <double>[-19, 0, 20.4, 25, 100, 149]) {
      final Uint16List s = flirSignalForGrid(
        Int16List(1)..[0] = (c * 50).round(),
        info,
        planck: planck,
      );
      final double back =
          flirKelvin(s[0], planck, info.emissivity, info.reflectedK) - 273.15;
      expect(back, closeTo(c, 0.05));
    }
  });

  test('missing values map to the reflected temperature', () {
    final Uint16List s = flirSignalForGrid(
      Int16List(1)..[0] = -32768,
      testInfo(),
    );
    final double back =
        flirKelvin(s[0], const FlirPlanck(), 0.95, 296.15) - 273.15;
    expect(back, closeTo(23, 0.05));
  });

  test('orientGrid rotates and mirrors like the scene', () {
    // 2x3 grid with distinct values.
    final Int16List g = Int16List.fromList(<int>[1, 2, 3, 4, 5, 6]);
    final r1 = orientGrid(g, 2, 3, 1, false);
    expect((r1.width, r1.height), (3, 2));
    expect(r1.grid, Int16List.fromList(<int>[5, 3, 1, 6, 4, 2]));
    final r2 = orientGrid(g, 2, 3, 2, false);
    expect(r2.grid, Int16List.fromList(<int>[6, 5, 4, 3, 2, 1]));
    final r3 = orientGrid(g, 2, 3, 3, false);
    expect(r3.grid, Int16List.fromList(<int>[2, 4, 6, 1, 3, 5]));
    final m = orientGrid(g, 2, 3, 0, true);
    expect(m.grid, Int16List.fromList(<int>[2, 1, 4, 3, 6, 5]));
    // Round trip: rotate + counter-rotate is the identity.
    final back = orientGrid(orientGrid(g, 2, 3, 1, false).grid, 3, 2, 3, false);
    expect(back.grid, g);
  });

  test('FFF blob carries camera and raw records that decode back', () {
    const int w = 8, h = 4;
    final Uint16List signal = Uint16List.fromList(
      List<int>.generate(w * h, (int i) => 5000 + i),
    );
    final Uint8List fff = buildFffBlob(
      signal: signal,
      width: w,
      height: h,
      info: testInfo(),
    );
    final ByteData v = ByteData.sublistView(fff);
    expect(String.fromCharCodes(fff.sublist(0, 4)), 'FFF\u0000');
    expect(v.getUint32(20), 101); // big-endian version marker
    final int indexOff = v.getUint32(24);
    expect(v.getUint32(28), 2);
    int? cameraOff, rawOff, rawLen;
    for (int i = 0; i < 2; i++) {
      final int e = indexOff + i * 32;
      final int type = v.getUint16(e);
      final int off = v.getUint32(e + 12);
      final int len = v.getUint32(e + 16);
      if (type == 0x20) cameraOff = off;
      if (type == 0x01) {
        rawOff = off;
        rawLen = len;
      }
    }
    expect(cameraOff, isNotNull);
    // Camera record: little-endian fields where the parser reads them.
    expect(v.getUint16(cameraOff!, Endian.little), 2);
    expect(v.getFloat32(cameraOff + 0x20, Endian.little), closeTo(0.95, 1e-6));
    expect(v.getFloat32(cameraOff + 0x58, Endian.little), closeTo(5000, 1e-2));
    expect(v.getFloat32(cameraOff + 0x30c, Endian.little), greaterThan(0));
    // Raw record: header, embedded PNG, trailer.
    expect(v.getUint16(rawOff!, Endian.little), 2);
    expect(v.getUint16(rawOff + 2, Endian.little), w);
    expect(v.getUint16(rawOff + 4, Endian.little), h);
    final Uint8List png = fff.sublist(rawOff + 32, rawOff + rawLen! - 32);
    expect(decodeEmbeddedPng(png, w, h), signal);
  });

  test('APP1 segments split and reassemble and sit after the APPn run', () {
    final Uint8List fff = Uint8List.fromList(
      List<int>.generate(200000, (int i) => i & 0xff),
    );
    final Uint8List segments = buildFlirSegments(fff);
    // Reassemble: strip the 12-byte headers of each FF E1 segment.
    final BytesBuilder joined = BytesBuilder();
    int pos = 0;
    int count = 0;
    while (pos < segments.length) {
      final int segLen = (segments[pos + 2] << 8) | segments[pos + 3];
      expect(segments.sublist(pos + 4, pos + 9), 'FLIR\u0000'.codeUnits);
      expect(segments[pos + 9], 0x01);
      expect(segments[pos + 10], count);
      joined.add(segments.sublist(pos + 12, pos + 2 + segLen));
      pos += 2 + segLen;
      count++;
    }
    expect(count, greaterThan(1));
    expect(joined.toBytes(), fff);

    // Insertion goes after the leading APP0, before the rest.
    final Uint8List jpeg = Uint8List.fromList(<int>[
      0xff, 0xd8, // SOI
      0xff, 0xe0, 0x00, 0x04, 0xaa, 0xbb, // APP0, length 4
      0xff, 0xdb, 0x00, 0x02, // DQT
      0xff, 0xd9,
    ]);
    final Uint8List out = insertFlirSegments(jpeg, segments);
    expect(out.sublist(0, 6), jpeg.sublist(0, 6));
    expect(out.sublist(8, 10), <int>[0xff, 0xe1]);
    expect(out.sublist(12, 17), 'FLIR\u0000'.codeUnits);
    expect(out.sublist(out.length - 4), jpeg.sublist(jpeg.length - 4));
  });
}
