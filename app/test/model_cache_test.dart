import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/vision/model_cache.dart';
import 'package:pathguide/vision/model_manifest.dart';

class _Assets extends CachingAssetBundle {
  final bytes = Uint8List.fromList([0, 1, 2, 3, 4, 5]);
  @override
  Future<ByteData> load(String key) async => ByteData.sublistView(bytes, 1, 5);
}

void main() {
  late Directory dir;
  late File cache;
  late _Assets assets;
  const expected = [1, 2, 3, 4];
  final hash = sha256.convert(expected).toString();

  setUp(() async {
    assets = _Assets();
    dir = await Directory.systemTemp.createTemp('pg-identity-');
    cache = File('${dir.path}/detector.tflite');
  });
  tearDown(() => dir.delete(recursive: true));

  Future<String> prepare({
    String name = 'detector.tflite',
    int size = 4,
    bool missingDigest = false,
  }) => prepareVisionModel(
    directory: dir.path,
    assetKey: 'assets/models/detector.tflite',
    manifest: ModelManifest(
      format: 1,
      file: name,
      inputSize: 640,
      version: 'fixture',
      bytes: size,
      sha256: missingDigest ? null : hash,
      modelClassCount: 1,
      modelClassIds: const [7],
    ),
    bundle: assets,
  );

  test(
    'repairs same-sized stale model and reuses only verified bytes',
    () async {
      await cache.writeAsBytes([1, 2, 3, 0]);
      expect(await prepare(), cache.path);
      expect(await cache.readAsBytes(), expected);
      final stamp = DateTime.utc(2025);
      await cache.setLastModified(stamp);
      expect(await prepare(), cache.path);
      expect((await cache.lastModified()).toUtc(), stamp);
      expect(await dir.list().length, 1);
    },
  );
  test('corrupt bundle cannot load or replace a valid cached model', () async {
    await cache.writeAsBytes(expected);
    assets.bytes[1] = 0;
    await expectLater(prepare(), throwsStateError);
    expect(await cache.readAsBytes(), expected);
  });
  test('model file, byte count and digest are mandatory', () async {
    await expectLater(prepare(name: 'wrong.tflite'), throwsStateError);
    await expectLater(prepare(size: 5), throwsStateError);
    await expectLater(prepare(missingDigest: true), throwsStateError);
    expect(await dir.list().isEmpty, isTrue);
  });
  test(
    'a failed replacement cleans up its private staging directory',
    () async {
      await Directory(cache.path).create();
      await expectLater(prepare(), throwsA(isA<FileSystemException>()));
      expect(await dir.list().length, 1);
      expect(await Directory(cache.path).exists(), isTrue);
    },
  );
}
