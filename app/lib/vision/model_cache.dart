import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'model_manifest.dart';

/// Keep hashing and disk access off the UI isolate. Only the bundled asset
/// and its own manifest can populate the private native model directory.
Future<String> prepareVisionModel({
  required String directory,
  required String assetKey,
  required ModelManifest manifest,
  required AssetBundle bundle,
}) async {
  final name = assetKey.split('/').last;
  final digest = manifest.sha256;
  final size = manifest.bytes;
  if (manifest.file != name ||
      !name.endsWith('.tflite') ||
      digest == null ||
      size == null ||
      size <= 0) {
    throw StateError('Invalid model identity');
  }
  final data = await bundle.load(assetKey);
  if (data.lengthInBytes != size) throw StateError('Invalid model size');
  final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  return Isolate.run(() => _install(directory, name, digest, bytes));
}

String _install(String directory, String name, String digest, Uint8List bytes) {
  if (sha256.convert(bytes).toString() != digest) {
    throw StateError('Model checksum mismatch');
  }
  bool matches(File file) =>
      file.existsSync() &&
      file.lengthSync() == bytes.length &&
      sha256.convert(file.readAsBytesSync()).toString() == digest;

  final target = File('$directory/$name');
  if (matches(target)) return target.path;

  // Rename a verified file on the same volume. A failed or interrupted write
  // must leave the previous file intact for the next launch.
  final staging = Directory(directory).createTempSync('model-');
  try {
    final next = File('${staging.path}/$name')
      ..writeAsBytesSync(bytes, flush: true);
    if (!matches(next)) throw StateError('Model write verification failed');
    next.renameSync(target.path);
    return target.path;
  } finally {
    staging.deleteSync(recursive: true);
  }
}
