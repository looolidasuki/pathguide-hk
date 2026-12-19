import 'detection.dart';

/// Image coordinates only. Never infer a walking direction from a box.
enum FrameRegion {
  left('畫面左邊，', 'Left of frame, '),
  center('畫面中央，', 'Center of frame, '),
  right('畫面右邊，', 'Right of frame, '),
  unknown('', '');

  const FrameRegion(this.zh, this.en);
  final String zh, en;

  static FrameRegion of(Detection detection) {
    final box = detection.normalizedRect;
    if (!box.isFinite ||
        box.isEmpty ||
        box.left < 0 ||
        box.right > 1 ||
        box.top < 0 ||
        box.bottom > 1) {
      return unknown;
    }
    if (box.right <= 1 / 3) return left;
    if (box.left >= 2 / 3) return right;
    if (box.left >= 1 / 3 && box.right <= 2 / 3) return center;
    return unknown;
  }
}
