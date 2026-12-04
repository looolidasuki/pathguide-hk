import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../route_memory/encrypted_route_store.dart';
import '../route_memory/route_localizer.dart';
import '../route_memory/route_package.dart';
import 'mall_map.dart';
import 'mall_recording.dart';

class MallStore {
  MallStore._(this._store);
  final EncryptedRouteStore _store;

  static Future<MallStore> open({
    Directory? root,
    RouteKeyVault? vault,
    Future<void> Function(String)? checkpoint,
  }) async => MallStore._(
    await EncryptedRouteStore.open(
      root: root,
      vault: vault,
      mall: true,
      checkpoint: checkpoint,
    ),
  );

  Future<List<RouteLibraryEntry>> list() async => (await _store.list()).routes;

  Future<MallSavedMap> read(RouteLibraryEntry entry) => _read(entry.id);

  Future<MallSavedMap> _read(String id) async {
    final state = await _store.readActiveMall(id);
    final snapshot = state.snapshot;
    var map = snapshot.document.mall!;
    for (final passage in state.passages.entries) {
      map = map.withPassageStatus(passage.key, blocked: passage.value);
    }
    return MallSavedMap(
      map,
      snapshot.version,
      state.revision,
      snapshot.document.views,
      state.media,
    );
  }

  Future<MallSavedMap> saveRecording(MallRecording draft) =>
      _save(draft.build(), draft.baseRevision, draft.views, draft.media);

  Future<MallSavedMap> setPassageStatus(
    MallSavedMap saved,
    String segmentId, {
    required bool blocked,
  }) async {
    try {
      await _store.setMallPassageStatus(
        saved.map.id,
        segmentId,
        version: saved.version,
        expectedRevision: saved.revision,
        blocked: blocked,
      );
    } on RouteStoreFailure catch (error) {
      if (error.problem != RouteProblem.outcomeUnknown) rethrow;
      final latest = await _read(saved.map.id);
      if (latest.version != saved.version ||
          latest.map.segments[segmentId]?.blocked != blocked) {
        rethrow;
      }
      return latest;
    }
    return _read(saved.map.id);
  }

  Future<MallSavedMap> _save(
    MallMap map,
    int revision,
    Iterable<CapturedRouteView> views,
    Map<String, Uint8List> media,
  ) async {
    final document = RouteDocument(
      id: map.id,
      name: map.name,
      buildingId: map.id,
      nodes: const [],
      edges: const [],
      source: RouteContentSource.mall,
      mall: map,
      views: views.toList(),
      featureRevision: RouteLocalizer.featureRevision,
      preprocessRevision: RouteLocalizer.preprocessRevision,
    );
    try {
      final snapshot = await _store.save(
        document,
        token: _store.capture(map.id),
        expectedRevision: revision,
        activate: true,
        media: media,
      );
      return MallSavedMap(map, snapshot.version, revision + 1, views, media);
    } on RouteStoreFailure catch (error) {
      if (error.problem != RouteProblem.outcomeUnknown &&
          error.problem != RouteProblem.conflict) {
        rethrow;
      }
      // Retrying the same recording must not add another version if the first
      // transaction committed but its acknowledgement was interrupted.
      final current = (await list())
          .where((entry) => entry.id == map.id)
          .firstOrNull;
      if (current == null || current.revision != revision + 1) rethrow;
      final persisted = await _store.read(
        map.id,
        version: current.activeVersion,
      );
      if (jsonEncode(persisted.document.toMap()) !=
          jsonEncode(document.toMap())) {
        rethrow;
      }
      return MallSavedMap(
        map,
        persisted.version,
        current.revision,
        views,
        media,
      );
    }
  }
}
