import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_entrance_alignment.dart';

Future<MallEntranceAlignment> scene({
  bool mirror = false,
  bool symmetric = false,
  bool detail = true,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  for (var y = 0; y < 16; y++) {
    for (var x = 0; x < 16; x++) {
      var index = mirror ? 15 - x : x;
      if (symmetric && index >= 8) index = 15 - index;
      final gray = detail ? (index * 47 + y * 93 + index * y * 17) % 256 : 130;
      canvas.drawRect(
        ui.Rect.fromLTWH(x * 4.0, y * 4.0, 4, 4),
        ui.Paint()..color = ui.Color.fromARGB(255, gray, gray, gray),
      );
    }
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(64, 64);
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return await MallEntranceAlignment.decode(png.buffer.asUint8List());
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('door facing needs detail on both sides and rejects a reflected or symmetric view', () async {
    final recorded = await scene();
    expect(recorded.matches(await scene()), isTrue);
    expect(recorded.matches(await scene(mirror: true)), isFalse);
    final symmetric = await scene(symmetric: true);
    expect(symmetric.matches(symmetric), isFalse);
    final blank = await scene(detail: false);
    expect(blank.matches(blank), isFalse);
  });
}
