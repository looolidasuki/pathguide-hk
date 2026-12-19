import 'dart:math';

/// An opaque 128-bit identifier, not an encryption key.
String newSecureId() {
  final random = Random.secure();
  return [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}
