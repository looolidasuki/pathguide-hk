import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:path_provider/path_provider.dart';

import '../route_memory/encrypted_route_store.dart';
import '../route_memory/route_localizer.dart';
import '../route_memory/route_package.dart';
import '../serial_queue.dart';

/// Policy bounds for pure on-device silent multi-view adaptation and segment
/// step-count learning (Framework 1). Stores only numeric feature vectors and
/// integer step counts—never raw JPEGs.
abstract final class MallAdaptationPolicy {
  /// Maximum adapted templates retained per landmark view (the companion's
  /// original enrolled view is kept separately and never evicted).
  static const int maxExtraViewsPerLandmark = 3;
  static const int maxStepSamplesPerSegment = 10;
  static const int maxFeatureBytes = 65536;
  static const int minValidSegmentSteps = 1;
  static const int maxValidSegmentSteps = 2000;

  /// Admits a live confirmed embedding only when it is confident enough to be
  /// trusted (`<= maxDistance`), distinct enough to add viewpoint/lighting
  /// diversity (`>= minGap * 0.5`), within feature size limits, and not yet
  /// admitted during this guidance session.
  static bool shouldAdmitView({
    required double distance,
    required int featureLength,
    required bool alreadyAdmittedInSession,
  }) =>
      !alreadyAdmittedInSession &&
      featureLength > 0 &&
      featureLength <= maxFeatureBytes &&
      distance.isFinite &&
      distance >= RouteLocalizer.minGap * 0.5 &&
      distance <= RouteLocalizer.maxDistance;
}

class MallAdaptationSnapshot {
  MallAdaptationSnapshot({
    required this.mallId,
    required this.featureRevision,
    required this.preprocessRevision,
    Map<String, List<Uint8List>> extraViews = const {},
    Map<String, List<int>> segmentSteps = const {},
  }) : extraViews = Map.unmodifiable({
         for (final entry in extraViews.entries)
           entry.key: List<Uint8List>.unmodifiable(
             entry.value.map((bytes) => Uint8List.fromList(bytes)),
           ),
       }),
       segmentSteps = Map.unmodifiable({
         for (final entry in segmentSteps.entries)
           entry.key: List<int>.unmodifiable(entry.value),
       });

  factory MallAdaptationSnapshot.empty(String mallId) => MallAdaptationSnapshot(
    mallId: mallId,
    featureRevision: RouteLocalizer.featureRevision,
    preprocessRevision: RouteLocalizer.preprocessRevision,
  );

  final String mallId;
  final String featureRevision;
  final String preprocessRevision;
  final Map<String, List<Uint8List>> extraViews;
  final Map<String, List<int>> segmentSteps;

  /// Integer median of recorded step counts for [segmentId], or `null` if no
  /// valid walk sample exists yet.
  int? medianSteps(String segmentId) {
    final samples = segmentSteps[segmentId];
    if (samples == null || samples.isEmpty) return null;
    final sorted = List<int>.from(samples)..sort();
    final mid = sorted.length ~/ 2;
    if (sorted.length.isOdd) return sorted[mid];
    return (sorted[mid - 1] + sorted[mid]) ~/ 2;
  }

  /// Combines immutable base enrolled references with adapted templates. The
  /// base template always remains at index 0.
  Map<String, List<Uint8List>> mergeWithBase(
    Map<String, Uint8List> baseReferences,
  ) => {
    for (final entry in baseReferences.entries)
      entry.key: [entry.value, ...?extraViews[entry.key]],
  };
}

/// Encrypted, device-local store (`mall_adaptation_v1`) isolated from
/// `mall_routes_v1` so mall map schema 10/11 stays unchanged and any adaptation
/// error degrades cleanly without disrupting guidance.
class MallAdaptationStore {
  MallAdaptationStore._(this._root, this._vault);

  static const _schema = 1;
  static const _dirName = 'mall_adaptation_v1';

  final Directory _root;
  final RouteKeyVault _vault;
  final _cipher = AesGcm.with256bits();
  final _queue = SerialQueue();
  SecretKey? _cachedKey;

  static Future<MallAdaptationStore> open({
    Directory? root,
    RouteKeyVault? vault,
  }) async {
    final dir =
        root ??
        Directory(
          '${(await getApplicationSupportDirectory()).path}'
          '${Platform.pathSeparator}$_dirName',
        );
    await dir.create(recursive: true);
    return MallAdaptationStore._(dir, vault ?? DeviceRouteKeyVault.mall());
  }

  Future<SecretKey> _key() async {
    final cached = _cachedKey;
    if (cached != null) return cached;
    final existing = await _vault.read();
    if (existing != null && existing.length == 32) {
      return _cachedKey = SecretKey(existing);
    }
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    await _vault.write(bytes);
    return _cachedKey = SecretKey(bytes);
  }

  File _fileFor(String mallId) {
    if (!RouteDocument.validId(mallId)) {
      throw ArgumentError('Invalid mall ID');
    }
    return File('${_root.path}${Platform.pathSeparator}$mallId.enc');
  }

  Future<MallAdaptationSnapshot> load(String mallId) async {
    if (!RouteDocument.validId(mallId)) {
      return MallAdaptationSnapshot.empty(mallId);
    }
    try {
      return await _loadUnlocked(mallId);
    } catch (_) {
      return MallAdaptationSnapshot.empty(mallId);
    }
  }

  Future<MallAdaptationSnapshot> _loadUnlocked(String mallId) async {
    final file = _fileFor(mallId);
    if (!await file.exists()) {
      return MallAdaptationSnapshot.empty(mallId);
    }
    final raw = await file.readAsBytes();
    if (raw.length < 28) {
      return MallAdaptationSnapshot.empty(mallId);
    }
    final key = await _key();
    final box = SecretBox.fromConcatenation(
      raw,
      nonceLength: 12,
      macLength: 16,
    );
    final clear = await _cipher.decrypt(box, secretKey: key);
    final decoded = jsonDecode(utf8.decode(clear));
    if (decoded is! Map<String, dynamic>) {
      return MallAdaptationSnapshot.empty(mallId);
    }
    if (decoded['schema'] != _schema ||
        decoded['mallId'] != mallId ||
        decoded['featureRevision'] != RouteLocalizer.featureRevision ||
        decoded['preprocessRevision'] != RouteLocalizer.preprocessRevision) {
      return MallAdaptationSnapshot.empty(mallId);
    }

    final extraViews = <String, List<Uint8List>>{};
    final rawViews = decoded['extraViews'];
    if (rawViews is Map) {
      for (final entry in rawViews.entries) {
        final keyId = entry.key;
        final list = entry.value;
        if (keyId is! String || !RouteDocument.validId(keyId) || list is! List) {
          continue;
        }
        final parsed = <Uint8List>[];
        for (final item in list) {
          if (item is! String) continue;
          final bytes = base64Decode(item);
          if (bytes.isEmpty || bytes.length > MallAdaptationPolicy.maxFeatureBytes) {
            continue;
          }
          parsed.add(bytes);
        }
        if (parsed.isNotEmpty) {
          final start = max(
            0,
            parsed.length - MallAdaptationPolicy.maxExtraViewsPerLandmark,
          );
          extraViews[keyId] = parsed.sublist(start);
        }
      }
    }

    final segmentSteps = <String, List<int>>{};
    final rawSteps = decoded['segmentSteps'];
    if (rawSteps is Map) {
      for (final entry in rawSteps.entries) {
        final segId = entry.key;
        final list = entry.value;
        if (segId is! String || !RouteDocument.validId(segId) || list is! List) {
          continue;
        }
        final parsed = <int>[];
        for (final item in list) {
          if (item is int &&
              item >= MallAdaptationPolicy.minValidSegmentSteps &&
              item <= MallAdaptationPolicy.maxValidSegmentSteps) {
            parsed.add(item);
          }
        }
        if (parsed.isNotEmpty) {
          final start = max(
            0,
            parsed.length - MallAdaptationPolicy.maxStepSamplesPerSegment,
          );
          segmentSteps[segId] = parsed.sublist(start);
        }
      }
    }

    return MallAdaptationSnapshot(
      mallId: mallId,
      featureRevision: decoded['featureRevision'] as String,
      preprocessRevision: decoded['preprocessRevision'] as String,
      extraViews: extraViews,
      segmentSteps: segmentSteps,
    );
  }

  Future<void> _writeUnlocked(MallAdaptationSnapshot snapshot) async {
    final file = _fileFor(snapshot.mallId);
    final tmp = File('${file.path}.tmp');
    final payload = jsonEncode({
      'schema': _schema,
      'mallId': snapshot.mallId,
      'featureRevision': snapshot.featureRevision,
      'preprocessRevision': snapshot.preprocessRevision,
      'extraViews': {
        for (final entry in snapshot.extraViews.entries)
          entry.key: [for (final bytes in entry.value) base64Encode(bytes)],
      },
      'segmentSteps': snapshot.segmentSteps,
    });
    final key = await _key();
    final box = await _cipher.encrypt(utf8.encode(payload), secretKey: key);
    await tmp.writeAsBytes(box.concatenation(), flush: true);
    if (await file.exists()) {
      await file.delete();
    }
    await tmp.rename(file.path);
  }

  Future<MallAdaptationSnapshot> recordConfirmation({
    required String mallId,
    required String viewId,
    required Uint8List feature,
    required double distance,
    String? completedSegmentId,
    int? segmentSteps,
    required Set<String> sessionAdmittedViews,
  }) => _queue.run(() async {
    final current = await load(mallId);
    final nextViews = <String, List<Uint8List>>{
      for (final entry in current.extraViews.entries)
        entry.key: List<Uint8List>.from(entry.value),
    };
    final nextSteps = <String, List<int>>{
      for (final entry in current.segmentSteps.entries)
        entry.key: List<int>.from(entry.value),
    };
    var mutated = false;

    if (RouteDocument.validId(viewId) &&
        MallAdaptationPolicy.shouldAdmitView(
          distance: distance,
          featureLength: feature.length,
          alreadyAdmittedInSession: sessionAdmittedViews.contains(viewId),
        )) {
      final list = nextViews.putIfAbsent(viewId, () => <Uint8List>[]);
      if (list.length >= MallAdaptationPolicy.maxExtraViewsPerLandmark) {
        list.removeAt(0);
      }
      list.add(Uint8List.fromList(feature));
      sessionAdmittedViews.add(viewId);
      mutated = true;
    }

    if (completedSegmentId != null &&
        RouteDocument.validId(completedSegmentId) &&
        segmentSteps != null &&
        segmentSteps >= MallAdaptationPolicy.minValidSegmentSteps &&
        segmentSteps <= MallAdaptationPolicy.maxValidSegmentSteps) {
      final list = nextSteps.putIfAbsent(completedSegmentId, () => <int>[]);
      if (list.length >= MallAdaptationPolicy.maxStepSamplesPerSegment) {
        list.removeAt(0);
      }
      list.add(segmentSteps);
      mutated = true;
    }

    if (!mutated) return current;
    final updated = MallAdaptationSnapshot(
      mallId: mallId,
      featureRevision: RouteLocalizer.featureRevision,
      preprocessRevision: RouteLocalizer.preprocessRevision,
      extraViews: nextViews,
      segmentSteps: nextSteps,
    );
    await _writeUnlocked(updated);
    return updated;
  });

  Future<void> clear(String mallId) => _queue.run(() async {
    if (!RouteDocument.validId(mallId)) return;
    final file = _fileFor(mallId);
    if (await file.exists()) {
      await file.delete();
    }
    final tmp = File('${file.path}.tmp');
    if (await tmp.exists()) {
      await tmp.delete();
    }
  });
}
