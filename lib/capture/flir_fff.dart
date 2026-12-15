/// FLIR radiometric JPEG writer.
///
/// Wraps a rendered JPEG so that it carries the per-pixel temperatures of
/// the frame, in the same format FLIR cameras use: "FFF" data in APP1
/// segments. Free tools (for example SousVision, see
/// https://github.com/CNCKitchen/SousVision, whose parser this follows, and
/// ExifTool with its FLIR tag table) can then read exact temperatures from
/// the saved picture.
///
/// The stored signal is the app's own temperature mapped through the Planck
/// model written into the camera record, so the tool's inverse reproduces
/// the displayed value exactly at the stored emissivity and reflected
/// temperature.
///
/// Layout (all offsets relative to the structure being described):
///   APP1 segment: FF E1 len "FLIR\0" 0x01 index last payload...
///   FFF blob:     "FFF\0", creator[16], u32 version @20 (big-endian),
///                 u32 index offset @24, u32 record count @28,
///                 then 32-byte index entries:
///                 u16 type, u16 subtype, u32 version, u32 id,
///                 u32 offset, u32 length
///   Record 0x01:  u16 2 (byte-order mark, little-endian), u16 width @2,
///                 u16 height @4, then a 16-bit greyscale PNG whose samples
///                 are stored little-endian (byte-swapped per the PNG spec)
///                 as FLIR does, then a 32-byte trailer.
///   Record 0x20:  camera calibration, little-endian; the fields SousVision
///                 reads are at the offsets used in [buildCameraRecord].
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Planck model written into the camera record:
/// `signal = r1 / (r2 * (exp(b / T) - f)) - o` with T in kelvin. Reading
/// tools invert it to get back the temperature. The defaults are chosen so
/// that the whole measurable range (-20 ... 450 °C) fits into 16-bit
/// signals with better than 0.05 °C resolution near room temperature.
class FlirPlanck {
  const FlirPlanck({
    this.r1 = 5000.0,
    this.r2 = 0.0125,
    this.b = 1435.0,
    this.f = 1.0,
    this.o = 0,
  });

  final double r1, r2, b, f;
  final int o;

  double signal(double tK) => r1 / (r2 * (math.exp(b / tK) - f)) - o;
}

/// Description of the camera and measurement conditions for record 0x20.
class FlirPhotoInfo {
  const FlirPhotoInfo({
    required this.model,
    required this.serial,
    required this.software,
    required this.emissivity,
    required this.reflectedK,
    required this.atmK,
    required this.humidity,
    required this.rangeMinK,
    required this.rangeMaxK,
  });

  final String model, serial, software;
  final double emissivity, reflectedK, atmK, humidity, rangeMinK, rangeMaxK;
}

const double _kZeroK = 273.15;

/// Converts a temperature grid in 1/50 °C (`-32768` = no value) to 16-bit
/// FLIR signals such that the FLIR conversion at [info]'s emissivity and
/// reflected temperature reproduces the grid values.
Uint16List flirSignalForGrid(
  Int16List gridTenthDegC,
  FlirPhotoInfo info, {
  FlirPlanck planck = const FlirPlanck(),
}) {
  final double refl = planck.signal(info.reflectedK);
  final Uint16List out = Uint16List(gridTenthDegC.length);
  for (int i = 0; i < gridTenthDegC.length; i++) {
    if (gridTenthDegC[i] == -32768) {
      out[i] = refl.round().clamp(0, 65535);
      continue;
    }
    final double tK = gridTenthDegC[i] / 50.0 + _kZeroK;
    final double s =
        info.emissivity * planck.signal(tK) + (1.0 - info.emissivity) * refl;
    out[i] = s.round().clamp(0, 65535);
  }
  return out;
}

/// Rotates a sensor-orientation temperature grid by [quarterTurns] clockwise
/// quarter turns and then mirrors it horizontally when [mirror], exactly like
/// the scene rendering does, so the radiometric data lines up with the saved
/// picture.
({Int16List grid, int width, int height}) orientGrid(
  Int16List grid,
  int width,
  int height,
  int quarterTurns,
  bool mirror,
) {
  final int turns = quarterTurns % 4;
  if (turns == 0 && !mirror) {
    return (grid: grid, width: width, height: height);
  }
  final int ow = turns.isOdd ? height : width;
  final int oh = turns.isOdd ? width : height;
  final Int16List out = Int16List(ow * oh);
  for (int y = 0; y < oh; y++) {
    for (int x = 0; x < ow; x++) {
      final int xm = mirror ? ow - 1 - x : x;
      final int sx, sy;
      switch (turns) {
        case 1:
          sx = y;
          sy = height - 1 - xm;
        case 2:
          sx = width - 1 - xm;
          sy = height - 1 - y;
        case 3:
          sx = width - 1 - y;
          sy = xm;
        default:
          sx = xm;
          sy = y;
      }
      out[y * ow + x] = grid[sy * width + sx];
    }
  }
  return (grid: out, width: ow, height: oh);
}

/// Assembles the complete FFF blob (header, index, camera and raw records).
Uint8List buildFffBlob({
  required Uint16List signal,
  required int width,
  required int height,
  required FlirPhotoInfo info,
  FlirPlanck planck = const FlirPlanck(),
}) {
  final Uint8List camera = _buildCameraRecord(info, planck);
  final Uint8List rawRecord = _buildRawRecord(signal, width, height);

  const int headerLen = 64;
  const int indexLen = 2 * 32;
  final Uint8List blob = Uint8List(
    headerLen + indexLen + camera.length + rawRecord.length,
  );
  final ByteData head = blob.buffer.asByteData();
  blob.setRange(0, 3, 'FFF'.codeUnits);
  _setAscii(blob, 4, 'thermaLab', 16);
  head.setUint32(20, 101); // big-endian: version 100..199 is the marker
  head.setUint32(24, headerLen);
  head.setUint32(28, 2);

  void entry(int i, int type, int offset, int length) {
    final int e = headerLen + i * 32;
    head.setUint16(e, type);
    head.setUint16(e + 2, 1);
    head.setUint32(e + 4, 100);
    head.setUint32(e + 8, i + 1);
    head.setUint32(e + 12, offset);
    head.setUint32(e + 16, length);
  }

  final int cameraOff = headerLen + indexLen;
  entry(0, 0x20, cameraOff, camera.length);
  entry(1, 0x01, cameraOff + camera.length, rawRecord.length);
  blob.setRange(cameraOff, cameraOff + camera.length, camera);
  blob.setRange(
    cameraOff + camera.length,
    cameraOff + camera.length + rawRecord.length,
    rawRecord,
  );
  return blob;
}

/// Splits the blob into `FF E1` APP1 segments as a camera would write them.
Uint8List buildFlirSegments(Uint8List fff) {
  const int maxPayload = 65535 - 2 - 8;
  final int count = (fff.length + maxPayload - 1) ~/ maxPayload;
  assert(count <= 255); // index and last are single bytes
  final BytesBuilder out = BytesBuilder(copy: false);
  for (int i = 0; i < count; i++) {
    final Uint8List part = fff.sublist(
      i * maxPayload,
      math.min(fff.length, (i + 1) * maxPayload),
    );
    final int segLen = part.length + 8 + 2;
    final Uint8List seg = Uint8List(4 + part.length + 8);
    seg[0] = 0xff;
    seg[1] = 0xe1;
    seg[2] = segLen >> 8;
    seg[3] = segLen & 0xff;
    seg.setRange(4, 8, 'FLIR'.codeUnits);
    seg[8] = 0x00;
    seg[9] = 0x01;
    seg[10] = i;
    seg[11] = count - 1;
    seg.setRange(12, seg.length, part);
    out.add(seg);
  }
  return out.toBytes();
}

/// Inserts the APP1 segments after the JPEG's leading APPn segments so
/// that decoders find them where FLIR cameras put them.
Uint8List insertFlirSegments(Uint8List jpeg, Uint8List segments) {
  if (jpeg.length < 4 || jpeg[0] != 0xff || jpeg[1] != 0xd8) {
    throw ArgumentError('not a JPEG');
  }
  int pos = 2;
  while (pos + 4 <= jpeg.length &&
      jpeg[pos] == 0xff &&
      jpeg[pos + 1] >= 0xe0 &&
      jpeg[pos + 1] <= 0xef) {
    final int len = (jpeg[pos + 2] << 8) | jpeg[pos + 3];
    pos += 2 + len;
  }
  final BytesBuilder out = BytesBuilder(copy: false);
  out.add(jpeg.sublist(0, pos));
  out.add(segments);
  out.add(jpeg.sublist(pos));
  return out.toBytes();
}

// ---------------------------------------------------------------------
// Records
// ---------------------------------------------------------------------

Uint8List _buildCameraRecord(FlirPhotoInfo info, FlirPlanck planck) {
  final Uint8List cam = Uint8List(0x400);
  final ByteData v = cam.buffer.asByteData(0, cam.length);
  v.setUint16(0, 2, Endian.little); // byte-order mark, little-endian
  v.setFloat32(0x20, info.emissivity, Endian.little);
  v.setFloat32(
    0x24,
    0.0,
    Endian.little,
  ); // distance: atmosphere is not modelled
  v.setFloat32(0x28, info.reflectedK, Endian.little);
  v.setFloat32(0x2c, info.atmK, Endian.little);
  v.setFloat32(0x30, info.atmK, Endian.little); // no IR window
  v.setFloat32(0x34, 1.0, Endian.little);
  v.setFloat32(0x3c, info.humidity, Endian.little);
  v.setFloat32(0x58, planck.r1, Endian.little);
  v.setFloat32(0x5c, planck.b, Endian.little);
  v.setFloat32(0x60, planck.f, Endian.little);
  // Standard atmospheric-transmission constants; unused with distance 0.
  v.setFloat32(0x70, 0.006569, Endian.little);
  v.setFloat32(0x74, 0.01262, Endian.little);
  v.setFloat32(0x78, -0.002276, Endian.little);
  v.setFloat32(0x7c, -0.00667, Endian.little);
  v.setFloat32(0x80, 1.9, Endian.little);
  v.setFloat32(0x90, info.rangeMaxK, Endian.little);
  v.setFloat32(0x94, info.rangeMinK, Endian.little);
  _setAscii(cam, 0xd4, info.model, 32);
  _setAscii(cam, 0x104, info.serial, 16);
  _setAscii(cam, 0x114, info.software, 16);
  v.setInt32(0x308, planck.o, Endian.little);
  v.setFloat32(0x30c, planck.r2, Endian.little);
  return cam;
}

Uint8List _buildRawRecord(Uint16List signal, int width, int height) {
  final Uint8List head = Uint8List(32);
  final ByteData v = head.buffer.asByteData(0, 32);
  v.setUint16(0, 2, Endian.little);
  v.setUint16(2, width, Endian.little);
  v.setUint16(4, height, Endian.little);
  final BytesBuilder out = BytesBuilder(copy: false);
  out.add(head);
  out.add(_greyPng16(signal, width, height));
  out.add(Uint8List(32)); // trailer, stripped by parsers like the header
  return out.toBytes();
}

/// 16-bit greyscale PNG with little-endian samples (FLIR's byte swap).
Uint8List _greyPng16(Uint16List samples, int width, int height) {
  final Uint8List raw = Uint8List(height * (1 + width * 2));
  final ByteData rawView = raw.buffer.asByteData();
  int o = 0;
  for (int y = 0; y < height; y++) {
    raw[o++] = 0; // filter: none
    for (int x = 0; x < width; x++) {
      rawView.setUint16(o, samples[y * width + x], Endian.little);
      o += 2;
    }
  }

  final BytesBuilder out = BytesBuilder(copy: false);
  out.add(<int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  final Uint8List ihdr = Uint8List(13);
  final ByteData ihdrView = ihdr.buffer.asByteData();
  ihdrView.setUint32(0, width);
  ihdrView.setUint32(4, height);
  ihdr[8] = 16; // bit depth
  ihdr[9] = 0; // colour type: greyscale
  out.add(_pngChunk('IHDR', ihdr));
  out.add(_pngChunk('IDAT', Uint8List.fromList(ZLibEncoder().convert(raw))));
  out.add(_pngChunk('IEND', Uint8List(0)));
  return out.toBytes();
}

Uint8List _pngChunk(String type, Uint8List data) {
  final Uint8List chunk = Uint8List(12 + data.length);
  final ByteData v = chunk.buffer.asByteData();
  v.setUint32(0, data.length);
  for (int i = 0; i < 4; i++) {
    chunk[4 + i] = type.codeUnitAt(i);
  }
  chunk.setRange(8, 8 + data.length, data);
  v.setUint32(8 + data.length, _crc32(chunk, 4, 4 + data.length));
  return chunk;
}

int _crc32(Uint8List data, int start, int end) {
  int crc = 0xFFFFFFFF;
  for (int i = start; i < end; i++) {
    crc ^= data[i];
    for (int bit = 0; bit < 8; bit++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

void _setAscii(Uint8List target, int offset, String value, int length) {
  final List<int> bytes = value.codeUnits;
  for (int i = 0; i < length; i++) {
    target[offset + i] = i < bytes.length ? bytes[i] & 0x7f : 0;
  }
}
