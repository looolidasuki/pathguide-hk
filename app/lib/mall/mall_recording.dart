import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../route_memory/route_landmark_client.dart';
import '../route_memory/route_media.dart';
import '../route_memory/route_observation_source.dart';
import '../route_memory/route_token.dart';
import 'mall_map.dart';

class MallCapture {
  MallCapture(this.frame, this.analysis, {DateTime? capturedAt})
    : capturedAt = (capturedAt ?? DateTime.now()).toUtc();
  final RouteKeyframe frame;
  final LandmarkAnalysis analysis;
  final DateTime capturedAt;

  late final List<String> recognizedLabels = List.unmodifiable(
    analysis.text.map((line) => line.trim()).where(MallMap.validLabel).toSet(),
  );

  CapturedRouteView reference(String ownerId, String viewId) =>
      CapturedRouteView(
        nodeId: ownerId,
        viewId: viewId,
        imageSha: analysis.imageSha,
        imageBytes: frame.bytes.length,
        width: frame.width,
        height: frame.height,
        savedAtUtc: capturedAt.toIso8601String(),
        observation: frame.observation,
        featureSha: sha256.convert(analysis.feature).toString(),
        featureBytes: analysis.feature.length,
      );
}

class MallDoorDetails {
  const MallDoorDetails({
    required this.name,
    required this.side,
    this.detail = '',
    this.aliases = const [],
    this.existingShopId,
  });
  final String name, detail;
  final List<String> aliases;
  final MallSide side;
  final String? existingShopId;
}

class MallSignDraft {
  MallSignDraft._(this.id, this.nodeId, this.capture);
  final String id, nodeId;
  final MallCapture capture;
  String? _segmentId;
  int? _order;
  String? _confirmedName;

  String? get confirmedName => _confirmedName;
  String get suggestion =>
      _confirmedName ?? capture.recognizedLabels.firstOrNull ?? '';
}

class MallSavedMap {
  MallSavedMap(
    this.map,
    this.version,
    this.revision,
    Iterable<CapturedRouteView> views,
    Map<String, Uint8List> media,
  ) : views = List.unmodifiable(views),
      media = Map.unmodifiable(media);

  final MallMap map;
  final int version, revision;
  final List<CapturedRouteView> views;
  final Map<String, Uint8List> media;
}

/// Unverified elevator ride draft. Never participates in routing or saved maps
/// until the companion verifies the actual destination floor and exit landmark.
class MallElevatorDraft {
  const MallElevatorDraft({
    required this.sourceIncomingId,
    required this.sourceNodeId,
    required this.sourceFloorId,
    required this.direction,
    required this.lift,
    this.plannedFloorLabel,
  });

  final String sourceIncomingId, sourceNodeId, sourceFloorId;
  final MallDirection direction;
  final MallLift lift;
  final String? plannedFloorLabel;
}

/// A companion explicitly checks each pose, direction, arrival and connection.
class MallRecording {
  MallRecording({
    required this.id,
    required this.name,
    required MallFloor floor,
    MallSavedMap? existing,
  }) : _floor = floor,
       baseRevision = existing?.revision ?? 0,
       _floors = {...?existing?.map.floors, floor.id: floor},
       _nodes = {...?existing?.map.nodes},
       _starts = {...?existing?.map.starts},
       _segments = {...?existing?.map.segments},
       _turns = {...?existing?.map.turns},
       _shops = {...?existing?.map.shops},
       _signs = {...?existing?.map.signs},
       _lifts = {...?existing?.map.lifts},
       _connectors = {...?existing?.map.connectors},
       _views = [...?existing?.views],
       _media = {...?existing?.media} {
    if ((existing != null &&
            (existing.map.id != id || existing.map.name != name)) ||
        !MallMap.validLabel(name) ||
        !MallMap.validLabel(floor.label)) {
      throw const FormatException('Invalid mall recording');
    }
  }

  final String id, name;
  MallFloor _floor;
  final int baseRevision;
  final Map<String, MallFloor> _floors;
  final Map<String, MallNode> _nodes;
  final Map<String, MallStart> _starts;
  final Map<String, MallSegment> _segments;
  final Map<MallPassage, MallDirection> _turns;
  final Map<String, MallShop> _shops;
  final Map<String, MallSign> _signs;
  final Map<String, MallLift> _lifts;
  final Map<String, MallConnector> _connectors;
  final List<CapturedRouteView> _views;
  final Map<String, Uint8List> _media;
  final _pendingSigns = <String, MallSignDraft>{};
  final _segmentSigns = <MallSignDraft>[];
  String? _incomingId;
  MallDirection? _direction;
  MallCapture? _approach;
  MallElevatorDraft? _pendingElevator;

  MallFloor get floor => _floor;
  Iterable<MallFloor> get floors => _floors.values;
  Iterable<MallLift> get lifts => _lifts.values;
  Iterable<MallConnector> get connectors => _connectors.values;
  MallElevatorDraft? get pendingElevator => _pendingElevator;
  bool get inElevator => _pendingElevator != null;
  String? get incomingId => _incomingId;
  MallDirection? get direction => _direction;
  bool get hasApproach => _approach != null;
  bool get hasStart => _starts.isNotEmpty;
  Iterable<MallNode> get floorNodes =>
      _nodes.values.where((node) => node.floorId == floor.id);
  Iterable<MallShop> get floorShops =>
      _shops.values.where((shop) => shop.floorId == floor.id);
  Iterable<MallSignDraft> get pendingSigns => _pendingSigns.values;
  Iterable<String> get currentPassageSignLabels => _segmentSigns.reversed
      .map((sign) => sign.suggestion)
      .where((label) => label.isNotEmpty);
  Iterable<CapturedRouteView> get views => List.unmodifiable(_views);
  Map<String, Uint8List> get media => Map.unmodifiable(_media);

  MallNode? node(String incomingId) =>
      _nodes[_starts[incomingId]?.nodeId ??
          _segments[incomingId]?.toId ??
          _connectors[incomingId]?.toNodeId];

  Map<String, ({String label, bool isStart})> get approaches => {
    for (final start in _starts.values)
      if (node(start.id)?.floorId == floor.id)
        start.id: (label: start.facing, isStart: true),
    for (final segment in _segments.values)
      if (!segment.blocked && node(segment.id)?.floorId == floor.id)
        segment.id: (label: _nodes[segment.fromId]!.name, isStart: false),
    for (final connector in _connectors.values)
      if (!connector.blocked && node(connector.id)?.floorId == floor.id)
        connector.id: (
          label: '${_lifts[connector.liftId]!.name} · ${connector.exitFacing}',
          isStart: true,
        ),
  };

  static String newId() => newRouteToken();

  MallNode _checkedNode(String name, String? existingId) {
    if (existingId != null) {
      final node = _nodes[existingId];
      if (node == null || node.floorId != floor.id) {
        throw const FormatException('Invalid connection');
      }
      return node;
    }
    if (!MallMap.validLabel(name)) {
      throw const FormatException('Invalid position');
    }
    return MallNode(newId(), floor.id, name);
  }

  void _ensureRoom(int captureCount) {
    if (_views.length + _pendingSigns.length + captureCount >
        RouteMediaBounds.viewsPerRoute) {
      throw const FormatException('Mall reference limit');
    }
  }

  void _ensureDistinct(CapturedRouteView reference) {
    if (_views.any(
      (view) =>
          !_signs.containsKey(view.nodeId) &&
          (view.imageSha == reference.imageSha ||
              view.featureSha == reference.featureSha),
    )) {
      throw const FormatException('Repeated position image');
    }
  }

  void _attach(CapturedRouteView view, MallCapture capture) {
    _views.add(view);
    _media[view.imageSha] = Uint8List.fromList(capture.frame.bytes)
        .asUnmodifiableView();
    _media[view.featureSha!] = capture.analysis.feature;
  }

  MallStart recordStart({
    required String name,
    required String facing,
    required MallCapture capture,
    String? existingNodeId,
  }) {
    if (_direction != null || _pendingElevator != null || !MallMap.validLabel(facing)) {
      throw const FormatException('Invalid start');
    }
    _ensureRoom(1);
    final node = _checkedNode(name, existingNodeId);
    final start = MallStart(newId(), node.id, facing, newId());
    final view = capture.reference(start.id, start.viewId);
    _ensureDistinct(view);
    _nodes[node.id] = node;
    _starts[start.id] = start;
    _attach(view, capture);
    _incomingId = start.id;
    return start;
  }

  /// The companion returns to the physical point and aligns with this arrival
  /// before selecting it. Returning there never creates a reverse segment.
  void continueFrom(String incomingId) {
    if (_direction != null ||
        _pendingElevator != null ||
        !approaches.containsKey(incomingId)) {
      throw const FormatException('Invalid arrival');
    }
    _incomingId = incomingId;
  }

  Iterable<MallSegment> get connectionsToVerify => _segments.values.where(
    (edge) =>
        _direction == null &&
        _pendingElevator == null &&
        !edge.blocked &&
        _incomingId != null &&
        edge.fromId == node(_incomingId!)?.id &&
        !_turns.containsKey((incomingId: _incomingId!, outgoingId: edge.id)),
  );

  void verifyConnection(String outgoingId, MallDirection direction) {
    if (!connectionsToVerify.any((edge) => edge.id == outgoingId)) {
      throw const FormatException('Invalid connection');
    }
    _turns[(incomingId: _incomingId!, outgoingId: outgoingId)] = direction;
  }

  Iterable<MallConnector> get liftConnectionsToVerify =>
      _connectors.values.where(
        (connector) =>
            _direction == null &&
            _pendingElevator == null &&
            !connector.blocked &&
            _incomingId != null &&
            !_connectors.containsKey(_incomingId) &&
            connector.fromNodeId == node(_incomingId!)?.id &&
            !_turns.containsKey((
              incomingId: _incomingId!,
              outgoingId: connector.id,
            )),
      );

  void verifyLiftConnection(String connectorId, MallDirection direction) {
    if (!liftConnectionsToVerify.any((c) => c.id == connectorId)) {
      throw const FormatException('Invalid lift connection');
    }
    _turns[(incomingId: _incomingId!, outgoingId: connectorId)] = direction;
  }

  /// Begin recording a directed elevator transition from the current verified
  /// position. Normal walking capture is suspended and source-floor live
  /// arrival is cleared until the actual exit floor and landmark are verified.
  MallElevatorDraft beginElevator({
    required MallDirection direction,
    String? existingLiftId,
    String? newLiftName,
    String? plannedFloorLabel,
  }) {
    final incoming = _incomingId;
    if (incoming == null ||
        _direction != null ||
        _pendingElevator != null ||
        _connectors.containsKey(incoming)) {
      throw const FormatException('Choose a verified position before lift');
    }
    final from = node(incoming)!;
    final MallLift lift;
    if (existingLiftId != null) {
      final found = _lifts[existingLiftId];
      if (found == null) throw const FormatException('Unknown lift');
      lift = found;
    } else {
      final trimmed = newLiftName?.trim() ?? '';
      if (!MallMap.validLabel(trimmed)) {
        throw const FormatException('Invalid lift name');
      }
      lift = MallLift(newId(), trimmed);
    }
    if (plannedFloorLabel != null &&
        plannedFloorLabel.isNotEmpty &&
        !MallMap.validLabel(plannedFloorLabel)) {
      throw const FormatException('Invalid planned floor');
    }
    _ensureRoom(1);
    final draft = MallElevatorDraft(
      sourceIncomingId: incoming,
      sourceNodeId: from.id,
      sourceFloorId: from.floorId,
      direction: direction,
      lift: lift,
      plannedFloorLabel: plannedFloorLabel,
    );
    _pendingElevator = draft;
    _incomingId = null;
    return draft;
  }

  /// Complete the elevator transition after exiting and verifying the actual
  /// destination floor, exit fixed landmark photo, and facing direction.
  MallConnector finishElevator({
    required MallFloor actualFloor,
    required String exitNodeName,
    String? existingExitNodeId,
    required String exitFacing,
    required MallCapture exitCapture,
    Iterable<String> floorMarkers = const [],
  }) {
    final pending = _pendingElevator;
    if (pending == null) {
      throw const FormatException('No pending elevator connection');
    }
    if (!MallMap.validLabel(actualFloor.label) ||
        actualFloor.id == pending.sourceFloorId ||
        !MallMap.validLabel(exitFacing)) {
      throw const FormatException('Invalid elevator exit');
    }
    final markers = floorMarkers
        .map((m) => m.trim())
        .where((m) => m.isNotEmpty)
        .toSet()
        .toList();
    if (markers.length > 8 || markers.any((m) => !MallMap.validLabel(m))) {
      throw const FormatException('Invalid floor markers');
    }
    _ensureRoom(1);
    final MallNode exitNode;
    if (existingExitNodeId != null) {
      final found = _nodes[existingExitNodeId];
      if (found == null || found.floorId != actualFloor.id) {
        throw const FormatException('Invalid elevator exit node');
      }
      exitNode = found;
    } else {
      if (!MallMap.validLabel(exitNodeName)) {
        throw const FormatException('Invalid position');
      }
      exitNode = MallNode(newId(), actualFloor.id, exitNodeName);
    }
    final connector = MallConnector(
      newId(),
      pending.lift.id,
      pending.sourceNodeId,
      exitNode.id,
      exitFacing,
      newId(),
      floorMarkers: markers,
    );
    final exitView = exitCapture.reference(connector.id, connector.exitViewId);
    _ensureDistinct(exitView);

    _floors[actualFloor.id] = actualFloor;
    _lifts[pending.lift.id] = pending.lift;
    _nodes[exitNode.id] = exitNode;
    _connectors[connector.id] = connector;
    _turns[(incomingId: pending.sourceIncomingId, outgoingId: connector.id)] =
        pending.direction;
    _attach(exitView, exitCapture);
    _floor = actualFloor;
    _incomingId = connector.id;
    _pendingElevator = null;
    return connector;
  }

  /// Discard an unverified or interrupted elevator ride draft.
  void cancelElevator() {
    _pendingElevator = null;
  }

  /// Remove a recorded elevator connector before saving (e.g. undo mistake).
  void removeConnector(String connectorId) {
    final removed = _connectors.remove(connectorId);
    if (removed == null) return;
    _turns.removeWhere(
      (key, _) => key.incomingId == connectorId || key.outgoingId == connectorId,
    );
    _views.removeWhere((view) => view.viewId == removed.exitViewId);
    if (_incomingId == connectorId) _incomingId = null;
  }

  void switchFloor(MallFloor targetFloor) {
    if (_direction != null ||
        _pendingElevator != null ||
        !MallMap.validLabel(targetFloor.label)) {
      throw const FormatException('Finish pending step before switching floor');
    }
    _floors[targetFloor.id] = targetFloor;
    _floor = targetFloor;
    _incomingId = null;
  }

  void interruptCapture() {
    cancelSegment();
    cancelElevator();
    _incomingId = null;
  }

  void beginSegment(MallDirection direction) {
    if (_incomingId == null || _direction != null || _pendingElevator != null) {
      throw const FormatException('Choose a verified start or arrival');
    }
    _ensureRoom(2);
    _direction = direction;
  }

  void recordApproach(MallCapture capture) {
    if (_direction == null) throw const FormatException('Choose a direction');
    _ensureRoom(2);
    _ensureDistinct(capture.reference(id, id));
    _approach = capture;
  }

  void cancelSegment() {
    _direction = null;
    _approach = null;
    _segmentSigns.clear();
  }

  MallSegment finishSegment({
    required String name,
    required MallCapture capture,
    String? existingNodeId,
    MallDoorDetails? door,
  }) {
    final incoming = _incomingId;
    final direction = _direction;
    final approach = _approach;
    if (incoming == null || direction == null || approach == null) {
      throw const FormatException('Missing direction or approach');
    }
    final before = approach.frame.observation,
        after = capture.frame.observation;
    if ([
          'session',
          'generation',
          'clockEpoch',
          'routeId',
          'routeVersion',
        ].any((key) => before[key] == null || before[key] != after[key]) ||
        (after['sequence'] as int) <= (before['sequence'] as int) ||
        (after['capturedHostSeconds'] as num) <=
            (before['capturedHostSeconds'] as num)) {
      throw const FormatException('Interrupted segment');
    }
    _ensureRoom(2);
    final from = node(incoming)!;
    final end = _checkedNode(name, existingNodeId);
    if (from.id == end.id) throw const FormatException('Same position');
    final edge = MallSegment(newId(), from.id, end.id, newId(), newId());
    final mid = approach.reference(edge.id, edge.approachViewId);
    final finish = capture.reference(edge.id, edge.endViewId);
    _ensureDistinct(finish);
    if (mid.imageSha == finish.imageSha ||
        mid.featureSha == finish.featureSha) {
      throw const FormatException('Approach and arrival need different views');
    }

    MallShop? shop;
    if (door != null) {
      final existing = _shops[door.existingShopId];
      if (!MallMap.validLabel(door.name) ||
          (door.detail.isNotEmpty && !MallMap.validLabel(door.detail)) ||
          door.aliases.length > 8 ||
          door.aliases.any((name) => !MallMap.validLabel(name)) ||
          (door.existingShopId != null && existing?.floorId != floor.id) ||
          (existing == null &&
              _shops.values.any(
                (shop) =>
                    shop.floorId == floor.id &&
                    shop.name.toLowerCase() == door.name.toLowerCase() &&
                    shop.detail.toLowerCase() == door.detail.toLowerCase(),
              ))) {
        throw const FormatException('Check the shop name and unit');
      }
      shop = MallShop(
        existing?.id ?? newId(),
        floor.id,
        door.name,
        door.detail,
        door.aliases,
        {...?existing?.entrances, edge.id: door.side},
      );
    }

    _nodes[end.id] = end;
    _segments[edge.id] = edge;
    _turns[(incomingId: incoming, outgoingId: edge.id)] = direction;
    if (shop != null) _shops[shop.id] = shop;
    _attach(mid, approach);
    _attach(finish, capture);
    for (var i = 0; i < _segmentSigns.length; i++) {
      _segmentSigns[i]._segmentId = edge.id;
      _segmentSigns[i]._order = i;
    }
    _incomingId = edge.id;
    cancelSegment();
    return edge;
  }

  MallSignDraft recordSign(MallCapture capture) {
    final near = _incomingId == null ? null : node(_incomingId!);
    if (near == null) throw const FormatException('Record the start first');
    _ensureRoom(_direction == null ? 1 : 3);
    final sign = MallSignDraft._(newId(), near.id, capture);
    _pendingSigns[sign.id] = sign;
    if (_direction != null) _segmentSigns.add(sign);
    return sign;
  }

  void confirmSignName(String signId, String name) {
    final sign = _pendingSigns[signId];
    if (sign == null || !MallMap.validLabel(name)) {
      throw const FormatException('Check the sign name');
    }
    sign._confirmedName = name;
  }

  void reviewSign(String signId, String? name) {
    final draft = _pendingSigns[signId];
    if (draft == null ||
        _segmentSigns.contains(draft) ||
        (name != null && !MallMap.validLabel(name))) {
      throw const FormatException('Check the sign name');
    }
    if (name != null) {
      final sameName = _shops.values
          .where(
            (shop) =>
                shop.floorId == floor.id &&
                [
                  shop.name,
                  ...shop.aliases,
                ].any((label) => label.toLowerCase() == name.toLowerCase()),
          )
          .toList();
      final sign = MallSign(
        draft.id,
        draft.nodeId,
        name,
        newId(),
        shopId: sameName.length == 1 ? sameName.single.id : null,
        segmentId: draft._segmentId,
        order: draft._order,
      );
      _signs[sign.id] = sign;
      _attach(draft.capture.reference(sign.id, sign.viewId), draft.capture);
    }
    _pendingSigns.remove(signId);
  }

  MallMap build() {
    if (_direction != null ||
        _pendingElevator != null ||
        _pendingSigns.isNotEmpty) {
      throw const FormatException(
        'Finish or discard the pending segment and review signs',
      );
    }
    return MallMap(
      id: id,
      name: name,
      floors: _floors.values,
      nodes: _nodes.values,
      starts: _starts.values,
      segments: _segments.values,
      turns: _turns,
      shops: _shops.values,
      signs: _signs.values,
      lifts: _lifts.values,
      connectors: _connectors.values,
    );
  }
}
