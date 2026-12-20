import 'dart:collection';

enum MallDirection { left, right, straight }

enum MallSide { left, right, ahead }

typedef MallPassage = ({String incomingId, String outgoingId});

class MallFloor {
  const MallFloor(this.id, this.label);
  final String id, label;

  Map<String, Object> toMap() => {'id': id, 'label': label};
  factory MallFloor.fromMap(Map value) =>
      MallFloor(value['id'] as String, value['label'] as String);
}

class MallNode {
  const MallNode(this.id, this.floorId, this.name);
  final String id, floorId, name;

  Map<String, Object> toMap() => {'id': id, 'floor': floorId, 'name': name};
  factory MallNode.fromMap(Map value) => MallNode(
    value['id'] as String,
    value['floor'] as String,
    value['name'] as String,
  );
}

/// A recorded stationary start pose. Its ID is the approach for the first turn.
class MallStart {
  const MallStart(this.id, this.nodeId, this.facing, this.viewId);
  final String id, nodeId, facing, viewId;

  Map<String, Object> toMap() => {
    'id': id,
    'node': nodeId,
    'facing': facing,
    'view': viewId,
  };
  factory MallStart.fromMap(Map value) => MallStart(
    value['id'] as String,
    value['node'] as String,
    value['facing'] as String,
    value['view'] as String,
  );
}

/// Each segment was walked and checked in this direction. Positions along it
/// are represented by two views, in the order they are encountered.
class MallSegment {
  const MallSegment(
    this.id,
    this.fromId,
    this.toId,
    this.approachViewId,
    this.endViewId, {
    this.blocked = false,
  });
  final String id, fromId, toId, approachViewId, endViewId;
  final bool blocked;

  Map<String, Object> toMap() => {
    'id': id,
    'from': fromId,
    'to': toId,
    'approachView': approachViewId,
    'endView': endViewId,
    'blocked': blocked,
  };
  factory MallSegment.fromMap(Map value) => MallSegment(
    value['id'] as String,
    value['from'] as String,
    value['to'] as String,
    value['approachView'] as String,
    value['endView'] as String,
    blocked: value['blocked'] as bool,
  );
}

class MallShop {
  MallShop(
    this.id,
    this.floorId,
    this.name,
    this.detail,
    Iterable<String> aliases,
    Map<String, MallSide> entrances,
  ) : aliases = List.unmodifiable(aliases),
      entrances = Map.unmodifiable(entrances);

  final String id, floorId, name, detail;
  final List<String> aliases;
  // Each key is the directed segment whose end is at the actual entrance.
  final Map<String, MallSide> entrances;

  Map<String, Object> toMap() => {
    'id': id,
    'floor': floorId,
    'name': name,
    'detail': detail,
    'aliases': aliases,
    'entrances': entrances.map((segment, side) => MapEntry(segment, side.name)),
  };
  factory MallShop.fromMap(Map value) => MallShop(
    value['id'] as String,
    value['floor'] as String,
    value['name'] as String,
    value['detail'] as String,
    (value['aliases'] as List).cast<String>(),
    (value['entrances'] as Map).map(
      (id, side) =>
          MapEntry(id as String, MallSide.values.byName(side as String)),
    ),
  );
}

/// Only signs assigned to a walked segment have an order and direction.
class MallSign {
  const MallSign(
    this.id,
    this.nodeId,
    this.name,
    this.viewId, {
    this.shopId,
    this.segmentId,
    this.order,
  });
  final String id, nodeId, name, viewId;
  final String? shopId, segmentId;
  final int? order;

  Map<String, Object?> toMap() => {
    'id': id,
    'nearNode': nodeId,
    'name': name,
    'view': viewId,
    if (shopId != null) 'shop': shopId,
    if (segmentId != null) 'segment': segmentId,
    if (order != null) 'order': order,
  };
  factory MallSign.fromMap(Map value) => MallSign(
    value['id'] as String,
    value['nearNode'] as String,
    value['name'] as String,
    value['view'] as String,
    shopId: value['shop'] as String?,
    segmentId: value['segment'] as String?,
    order: value['order'] as int?,
  );
}

/// A named elevator device inside a mall. Distinct lifts are identified by ID
/// and never merged by display name alone.
class MallLift {
  const MallLift(this.id, this.name);
  final String id, name;

  Map<String, Object> toMap() => {'id': id, 'name': name};
  factory MallLift.fromMap(Map value) =>
      MallLift(value['id'] as String, value['name'] as String);
}

/// A verified directed elevator transition from an entry node on one floor to
/// an exit landmark and facing on another floor. Reverse transitions must be
/// recorded and verified separately.
class MallConnector {
  MallConnector(
    this.id,
    this.liftId,
    this.fromNodeId,
    this.toNodeId,
    this.exitFacing,
    this.exitViewId, {
    Iterable<String> floorMarkers = const [],
    this.blocked = false,
  }) : floorMarkers = List.unmodifiable(floorMarkers);

  final String id, liftId, fromNodeId, toNodeId, exitFacing, exitViewId;
  final List<String> floorMarkers;
  final bool blocked;

  Map<String, Object> toMap() => {
    'id': id,
    'lift': liftId,
    'from': fromNodeId,
    'to': toNodeId,
    'exitFacing': exitFacing,
    'exitView': exitViewId,
    if (floorMarkers.isNotEmpty) 'floorMarkers': floorMarkers,
    'blocked': blocked,
  };

  factory MallConnector.fromMap(Map value) => MallConnector(
    value['id'] as String,
    value['lift'] as String,
    value['from'] as String,
    value['to'] as String,
    value['exitFacing'] as String,
    value['exitView'] as String,
    floorMarkers:
        (value['floorMarkers'] as List?)?.cast<String>() ?? const [],
    blocked: value['blocked'] as bool? ?? false,
  );
}

sealed class MallRouteStep {
  const MallRouteStep();
  String get id;
  String get fromNodeId;
  String get toNodeId;
}

class MallWalkStep extends MallRouteStep {
  const MallWalkStep(this.segment);
  final MallSegment segment;
  @override
  String get id => segment.id;
  @override
  String get fromNodeId => segment.fromId;
  @override
  String get toNodeId => segment.toId;
}

class MallLiftStep extends MallRouteStep {
  const MallLiftStep(this.connector);
  final MallConnector connector;
  @override
  String get id => connector.id;
  @override
  String get fromNodeId => connector.fromNodeId;
  @override
  String get toNodeId => connector.toNodeId;
}

class MallMap {
  MallMap({
    required this.id,
    required this.name,
    required Iterable<MallFloor> floors,
    required Iterable<MallNode> nodes,
    required Iterable<MallStart> starts,
    required Iterable<MallSegment> segments,
    required Map<MallPassage, MallDirection> turns,
    required Iterable<MallShop> shops,
    required Iterable<MallSign> signs,
    Iterable<MallLift> lifts = const [],
    Iterable<MallConnector> connectors = const [],
  }) : floors = _index(floors, (floor) => floor.id),
       nodes = _index(nodes, (node) => node.id),
       starts = _index(starts, (start) => start.id),
       segments = _index(segments, (segment) => segment.id),
       turns = Map.unmodifiable(turns),
       shops = _index(shops, (shop) => shop.id),
       signs = _index(signs, (sign) => sign.id),
       lifts = _index(lifts, (lift) => lift.id),
       connectors = _index(connectors, (connector) => connector.id) {
    _validate();
  }

  final String id, name;
  final Map<String, MallFloor> floors;
  final Map<String, MallNode> nodes;
  final Map<String, MallStart> starts;
  final Map<String, MallSegment> segments;
  final Map<MallPassage, MallDirection> turns;
  final Map<String, MallShop> shops;
  final Map<String, MallSign> signs;
  final Map<String, MallLift> lifts;
  final Map<String, MallConnector> connectors;

  bool get hasCrossFloor => lifts.isNotEmpty || connectors.isNotEmpty;

  static Map<String, T> _index<T>(Iterable<T> values, String Function(T) id) {
    final indexed = <String, T>{};
    for (final value in values) {
      final key = id(value);
      if (indexed.containsKey(key)) {
        throw const FormatException('Duplicate mall ID');
      }
      indexed[key] = value;
    }
    return Map.unmodifiable(indexed);
  }

  Map<String, String> _viewOwners() {
    final owners = <String, String>{};
    void add(String view, String owner) {
      if (!_validId(view) || owners.containsKey(view)) {
        throw const FormatException('Invalid mall reference');
      }
      owners[view] = owner;
    }

    for (final start in starts.values) {
      add(start.viewId, start.id);
    }
    for (final segment in segments.values) {
      add(segment.approachViewId, segment.id);
      add(segment.endViewId, segment.id);
    }
    for (final sign in signs.values) {
      add(sign.viewId, sign.id);
    }
    for (final connector in connectors.values) {
      add(connector.exitViewId, connector.id);
    }
    return Map.unmodifiable(owners);
  }

  late final Map<String, String> viewOwners = _viewOwners();

  static final _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,80}$');
  static bool _validId(String value) => _idPattern.hasMatch(value);
  static bool validLabel(String value) =>
      value.isNotEmpty && value.length <= 120 && value == value.trim();

  void _validate() {
    final signPositions = <(String, int)>{};
    final ids = [
      ...floors.keys,
      ...nodes.keys,
      ...starts.keys,
      ...segments.keys,
      ...shops.keys,
      ...signs.keys,
      ...lifts.keys,
      ...connectors.keys,
    ];
    if (!_validId(id) ||
        !validLabel(name) ||
        floors.isEmpty ||
        starts.isEmpty ||
        ids.any((value) => !_validId(value)) ||
        ids.toSet().length != ids.length ||
        floors.values.any((floor) => !validLabel(floor.label)) ||
        nodes.values.any(
          (node) => !validLabel(node.name) || !floors.containsKey(node.floorId),
        ) ||
        starts.values.any(
          (start) =>
              !nodes.containsKey(start.nodeId) || !validLabel(start.facing),
        ) ||
        segments.values.any(
          (edge) =>
              edge.fromId == edge.toId ||
              !nodes.containsKey(edge.fromId) ||
              nodes[edge.fromId]?.floorId != nodes[edge.toId]?.floorId,
        ) ||
        lifts.values.any((lift) => !validLabel(lift.name)) ||
        connectors.values.any(
          (connector) =>
              !lifts.containsKey(connector.liftId) ||
              !nodes.containsKey(connector.fromNodeId) ||
              !nodes.containsKey(connector.toNodeId) ||
              nodes[connector.fromNodeId]?.floorId ==
                  nodes[connector.toNodeId]?.floorId ||
              !validLabel(connector.exitFacing) ||
              connector.floorMarkers.length > 8 ||
              connector.floorMarkers.any((label) => !validLabel(label)),
        ) ||
        turns.keys.any(
          (turn) =>
              anchorNode(turn.incomingId) == null ||
              _outgoingOrigin(turn.outgoingId) == null ||
              anchorNode(turn.incomingId)?.id !=
                  _outgoingOrigin(turn.outgoingId) ||
              (connectors.containsKey(turn.incomingId) &&
                  connectors.containsKey(turn.outgoingId)),
        ) ||
        shops.values.any(
          (shop) =>
              !validLabel(shop.name) ||
              (shop.detail.isNotEmpty && !validLabel(shop.detail)) ||
              shop.aliases.length > 8 ||
              shop.aliases.any((name) => !validLabel(name)) ||
              shop.entrances.isEmpty ||
              !floors.containsKey(shop.floorId) ||
              shop.entrances.keys.any(
                (id) => nodes[segments[id]?.toId]?.floorId != shop.floorId,
              ),
        ) ||
        signs.values.any(
          (sign) =>
              !nodes.containsKey(sign.nodeId) ||
              !validLabel(sign.name) ||
              (sign.segmentId == null) != (sign.order == null) ||
              (sign.segmentId != null &&
                  (segments[sign.segmentId]?.fromId != sign.nodeId ||
                      sign.order! < 0 ||
                      !signPositions.add((sign.segmentId!, sign.order!)))) ||
              (sign.shopId != null &&
                  shops[sign.shopId]?.floorId != nodes[sign.nodeId]?.floorId),
        )) {
      throw const FormatException('Invalid mall map');
    }
    if (viewOwners.length > 64) {
      throw const FormatException('Too many mall references');
    }
  }

  String? _outgoingOrigin(String outgoingId) =>
      segments[outgoingId]?.fromId ?? connectors[outgoingId]?.fromNodeId;

  MallNode? anchorNode(String incomingId) =>
      nodes[starts[incomingId]?.nodeId ??
          segments[incomingId]?.toId ??
          connectors[incomingId]?.toNodeId];

  String? anchorView(String incomingId) =>
      starts[incomingId]?.viewId ??
      segments[incomingId]?.endViewId ??
      connectors[incomingId]?.exitViewId;

  Iterable<String> get startingApproaches sync* {
    yield* starts.keys;
    for (final segment in segments.values) {
      if (!segment.blocked) yield segment.id;
    }
    for (final connector in connectors.values) {
      if (!connector.blocked) yield connector.id;
    }
  }

  MallDirection? turn(String incomingId, String outgoingId) =>
      turns[(incomingId: incomingId, outgoingId: outgoingId)];

  Iterable<MallSegment> outgoing(
    String incomingId, {
    bool includeBlocked = false,
  }) => segments.values.where(
    (segment) =>
        (includeBlocked || !segment.blocked) &&
        turn(incomingId, segment.id) != null,
  );

  Iterable<MallConnector> outgoingConnectors(
    String incomingId, {
    bool includeBlocked = false,
  }) => connectors.values.where(
    (connector) =>
        (includeBlocked || !connector.blocked) &&
        turn(incomingId, connector.id) != null,
  );

  List<String> localizationViews(String floorId) => [
    for (final start in starts.values)
      if (nodes[start.nodeId]?.floorId == floorId) start.viewId,
    for (final edge in segments.values)
      if (nodes[edge.fromId]?.floorId == floorId) ...[
        edge.approachViewId,
        edge.endViewId,
      ],
    for (final sign in signs.values)
      if (nodes[sign.nodeId]?.floorId == floorId) sign.viewId,
    for (final connector in connectors.values)
      if (nodes[connector.toNodeId]?.floorId == floorId) connector.exitViewId,
  ];

  List<MallShop> search(String query) {
    final text = query.trim().toLowerCase();
    return shops.values
        .where(
          (shop) => [
            shop.name,
            shop.detail,
            ...shop.aliases,
          ].any((label) => label.toLowerCase().contains(text)),
        )
        .toList();
  }

  /// Plans a route over verified arrivals, supporting both same-floor corridors
  /// and directed cross-floor elevator connectors.
  ///
  /// Uses unweighted BFS when [segmentStepWeights] is empty, or weighted
  /// Dijkstra using learned real-world median step counts otherwise.
  List<MallRouteStep>? planRoute(
    String incomingId,
    String shopId, {
    bool includeBlocked = false,
    Map<String, int> segmentStepWeights = const {},
  }) {
    final shop = shops[shopId];
    if (shop == null || anchorNode(incomingId) == null) {
      return null;
    }
    if (segmentStepWeights.isNotEmpty) {
      const defaultSegmentCost = 30;
      const defaultLiftCost = 40;
      final previous = <String, String?>{incomingId: null};
      final bestCost = <String, int>{incomingId: 0};
      final frontier = <String>{incomingId};
      while (frontier.isNotEmpty) {
        String? current;
        var currentCost = 1 << 30;
        for (final candidate in frontier) {
          final c = bestCost[candidate]!;
          if (c < currentCost) {
            currentCost = c;
            current = candidate;
          }
        }
        frontier.remove(current);
        final id = current!;
        if (shop.entrances.containsKey(id) &&
            (includeBlocked || segments[id]?.blocked == false)) {
          final steps = <MallRouteStep>[];
          for (String? step = id; previous[step] != null; step = previous[step]) {
            if (segments[step] case final segment?) {
              steps.add(MallWalkStep(segment));
            } else if (connectors[step] case final connector?) {
              steps.add(MallLiftStep(connector));
            }
          }
          return steps.reversed.toList(growable: false);
        }
        for (final segment in outgoing(id, includeBlocked: includeBlocked)) {
          final learned = segmentStepWeights[segment.id];
          final edgeCost = (learned != null && learned > 0)
              ? learned
              : defaultSegmentCost;
          final nextCost = currentCost + edgeCost;
          if (nextCost < (bestCost[segment.id] ?? (1 << 30))) {
            bestCost[segment.id] = nextCost;
            previous[segment.id] = id;
            frontier.add(segment.id);
          }
        }
        for (final connector in outgoingConnectors(
          id,
          includeBlocked: includeBlocked,
        )) {
          final nextCost = currentCost + defaultLiftCost;
          if (nextCost < (bestCost[connector.id] ?? (1 << 30))) {
            bestCost[connector.id] = nextCost;
            previous[connector.id] = id;
            frontier.add(connector.id);
          }
        }
      }
      return null;
    }
    final previous = <String, String?>{incomingId: null};
    final queue = Queue<String>()..add(incomingId);
    while (queue.isNotEmpty) {
      final current = queue.removeFirst();
      if (shop.entrances.containsKey(current) &&
          (includeBlocked || segments[current]?.blocked == false)) {
        final steps = <MallRouteStep>[];
        for (
          String? step = current;
          previous[step] != null;
          step = previous[step]
        ) {
          if (segments[step] case final segment?) {
            steps.add(MallWalkStep(segment));
          } else if (connectors[step] case final connector?) {
            steps.add(MallLiftStep(connector));
          }
        }
        return steps.reversed.toList(growable: false);
      }
      for (final segment in outgoing(current, includeBlocked: includeBlocked)) {
        if (previous.containsKey(segment.id)) continue;
        previous[segment.id] = current;
        queue.add(segment.id);
      }
      for (final connector in outgoingConnectors(
        current,
        includeBlocked: includeBlocked,
      )) {
        if (previous.containsKey(connector.id)) continue;
        previous[connector.id] = current;
        queue.add(connector.id);
      }
    }
    return null;
  }

  /// Same-floor BFS helper preserved for existing callers and tests.
  List<MallSegment>? route(
    String incomingId,
    String shopId, {
    bool includeBlocked = false,
  }) {
    final shop = shops[shopId];
    if (shop == null || anchorNode(incomingId)?.floorId != shop.floorId) {
      return null;
    }
    final steps = planRoute(
      incomingId,
      shopId,
      includeBlocked: includeBlocked,
    );
    if (steps == null || steps.any((s) => s is! MallWalkStep)) return null;
    return [for (final s in steps) (s as MallWalkStep).segment];
  }

  MallMap withPassageStatus(String segmentId, {required bool blocked}) {
    final segment = segments[segmentId];
    if (segment == null) throw ArgumentError.value(segmentId, 'segmentId');
    return MallMap(
      id: id,
      name: name,
      floors: floors.values,
      nodes: nodes.values,
      starts: starts.values,
      segments: [
        for (final edge in segments.values)
          if (edge.id == segmentId)
            MallSegment(
              edge.id,
              edge.fromId,
              edge.toId,
              edge.approachViewId,
              edge.endViewId,
              blocked: blocked,
            )
          else
            edge,
      ],
      turns: turns,
      shops: shops.values,
      signs: signs.values,
      lifts: lifts.values,
      connectors: connectors.values,
    );
  }

  MallMap withConnectorStatus(String connectorId, {required bool blocked}) {
    final connector = connectors[connectorId];
    if (connector == null) {
      throw ArgumentError.value(connectorId, 'connectorId');
    }
    return MallMap(
      id: id,
      name: name,
      floors: floors.values,
      nodes: nodes.values,
      starts: starts.values,
      segments: segments.values,
      turns: turns,
      shops: shops.values,
      signs: signs.values,
      lifts: lifts.values,
      connectors: [
        for (final item in connectors.values)
          if (item.id == connectorId)
            MallConnector(
              item.id,
              item.liftId,
              item.fromNodeId,
              item.toNodeId,
              item.exitFacing,
              item.exitViewId,
              floorMarkers: item.floorMarkers,
              blocked: blocked,
            )
          else
            item,
      ],
    );
  }

  Map<String, Object> toMap() => {
    'floors': floors.values.map((floor) => floor.toMap()).toList(),
    'nodes': nodes.values.map((node) => node.toMap()).toList(),
    'starts': starts.values.map((start) => start.toMap()).toList(),
    'segments': segments.values.map((segment) => segment.toMap()).toList(),
    'turns': [
      for (final turn in turns.entries)
        {
          'incoming': turn.key.incomingId,
          'outgoing': turn.key.outgoingId,
          'direction': turn.value.name,
        },
    ],
    'shops': shops.values.map((shop) => shop.toMap()).toList(),
    'signs': signs.values.map((sign) => sign.toMap()).toList(),
    if (lifts.isNotEmpty)
      'lifts': lifts.values.map((lift) => lift.toMap()).toList(),
    if (connectors.isNotEmpty)
      'connectors': connectors.values
          .map((connector) => connector.toMap())
          .toList(),
  };

  factory MallMap.fromMap(String id, String name, Map value) {
    final turns = <MallPassage, MallDirection>{};
    for (final turn in value['turns'] as List) {
      final key = (
        incomingId: turn['incoming'] as String,
        outgoingId: turn['outgoing'] as String,
      );
      if (turns.containsKey(key)) {
        throw const FormatException('Duplicate mall turn');
      }
      turns[key] = MallDirection.values.byName(turn['direction'] as String);
    }
    return MallMap(
      id: id,
      name: name,
      floors: (value['floors'] as List).cast<Map>().map(MallFloor.fromMap),
      nodes: (value['nodes'] as List).cast<Map>().map(MallNode.fromMap),
      starts: (value['starts'] as List).cast<Map>().map(MallStart.fromMap),
      segments: (value['segments'] as List).cast<Map>().map(
        MallSegment.fromMap,
      ),
      turns: turns,
      shops: (value['shops'] as List).cast<Map>().map(MallShop.fromMap),
      signs: (value['signs'] as List).cast<Map>().map(MallSign.fromMap),
      lifts:
          (value['lifts'] as List?)?.cast<Map>().map(MallLift.fromMap) ??
          const [],
      connectors:
          (value['connectors'] as List?)
              ?.cast<Map>()
              .map(MallConnector.fromMap) ??
          const [],
    );
  }
}
