import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:t2s_thermal/render/scene_painter.dart';

void main() {
  test('a fully opaque frame passes', () {
    final Uint8List rgba = Uint8List(4 * 6)..fillRange(0, 24, 255);
    expect(isOpaque(rgba), isTrue);
  });

  test('one transparent pixel marks a bad read-back', () {
    final Uint8List rgba = Uint8List(4 * 6)..fillRange(0, 24, 255);
    rgba[4 * 5 + 3] = 0;
    expect(isOpaque(rgba), isFalse);
  });
}
