import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// A directional check of the upright, unmirrored view at the recorded stop.
/// Both sides must retain their spatial layout under the same small translation.
/// A symmetric or low-detail entrance cannot establish the recorded facing.
class MallEntranceAlignment {
  MallEntranceAlignment._(this._luma, this._aspect);
  static const _size = 32;
  final Uint8List _luma;
  final double _aspect;

  static Future<MallEntranceAlignment> decode(Uint8List jpeg) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(jpeg);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final codec = await descriptor.instantiateCodec(
          targetWidth: _size,
          targetHeight: _size,
        );
        try {
          final image = (await codec.getNextFrame()).image;
          try {
            final bytes = (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            final gray = Uint8List(_size * _size);
            for (var i = 0; i < gray.length; i++) {
              final pos = i * 4;
              gray[i] =
                  (3 * bytes.getUint8(pos) +
                      6 * bytes.getUint8(pos + 1) +
                      bytes.getUint8(pos + 2)) ~/
                  10;
            }
            return MallEntranceAlignment._(
              gray,
              descriptor.width / descriptor.height,
            );
          } finally {
            image.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  double _correlation(
    MallEntranceAlignment live,
    int from,
    int to,
    int dx,
    int dy,
    bool mirrored,
  ) {
    var a = 0, b = 0, aa = 0, bb = 0, ab = 0;
    for (var y = 2; y < _size - 2; y++) {
      for (var x = from; x < to; x++) {
        final av = _luma[y * _size + x];
        final bx = mirrored ? _size - 1 - x : x;
        final bv = live._luma[(y + dy) * _size + bx + dx];
        a += av;
        b += bv;
        aa += av * av;
        bb += bv * bv;
        ab += av * bv;
      }
    }
    final n = (to - from) * (_size - 4);
    final varA = aa / n - (a / n) * (a / n), varB = bb / n - (b / n) * (b / n);
    if (varA < 49 || varB < 49) return -1;
    return (ab / n - (a / n) * (b / n)) / math.sqrt(varA * varB);
  }

  bool matches(MallEntranceAlignment live) {
    if ((live._aspect / _aspect - 1).abs() > 0.1) return false;
    var aligned = -1.0, mirrored = -1.0;
    for (var dx = -1; dx <= 1; dx++) {
      for (var dy = -1; dy <= 1; dy++) {
        double score(bool flip) => math.min(
          _correlation(live, 2, _size ~/ 2, dx, dy, flip),
          _correlation(live, _size ~/ 2, _size - 2, dx, dy, flip),
        );
        aligned = math.max(aligned, score(false));
        mirrored = math.max(mirrored, score(true));
      }
    }
    return aligned >= 0.72 && aligned - mirrored >= 0.10;
  }
}
