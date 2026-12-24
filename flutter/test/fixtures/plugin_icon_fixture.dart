import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

Uint8List pluginIconFixture({
  int red = 220,
  int width = 1,
  bool animated = false,
}) {
  final png = BytesBuilder()..add([137, 80, 78, 71, 13, 10, 26, 10]);
  void chunk(String name, List<int> data) {
    final size = ByteData(4)..setUint32(0, data.length);
    final type = ascii.encode(name);
    final checksum = ByteData(4)..setUint32(0, getCrc32(data, getCrc32(type)));
    png.add(size.buffer.asUint8List());
    png.add(type);
    png.add(data);
    png.add(checksum.buffer.asUint8List());
  }

  final header =
      ByteData(13)
        ..setUint32(0, width)
        ..setUint32(4, 1)
        ..setUint8(8, 8)
        ..setUint8(9, 6);
  chunk('IHDR', header.buffer.asUint8List());
  if (animated) chunk('acTL', [0, 0, 0, 1, 0, 0, 0, 0]);
  chunk('IDAT', ZLibCodec().encode([0, red, 64, 112, 128]));
  chunk('IEND', []);
  return png.takeBytes();
}
