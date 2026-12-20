import '../route_memory/route_localizer.dart';
import 'mall_map.dart';

enum MallCueKind {
  seeking,
  alignmentHelp,
  recovered,
  cameraPaused,
  located,
  checking,
  prepareTurn,
  turn,
  enterLift,
  inLift,
  exitLiftChecking,
  rerouted,
  unmapped,
  lost,
  passageClosed,
  arrived,
  checkingEntrance,
  ended,
}

typedef MallCue = ({
  MallCueKind kind,
  String? landmark,
  MallDirection? direction,
  MallSide? side,
});

/// Emitted for a single `observe()` call when a landmark view is positively
/// confirmed (anchor, lift exit, door arrival, or approach). Cleared at the
/// start of every `observe()` call and on invalidation.
typedef MallConfirmationEvent = ({
  String viewId,
  double distance,
  String? completedSegmentId,
  int? segmentSteps,
});

class MallObservation {
  const MallObservation({
    required this.sequence,
    required this.capturedAt,
    required this.distances,
    this.walkingSteps,
    this.stationarySample,
    this.alignedEntranceView,
    this.text = const [],
  });
  final int sequence;
  final Duration capturedAt;
  final Map<String, double> distances;
  final int? walkingSteps;
  final double? stationarySample;
  final String? alignedEntranceView;
  final List<String> text;
}

typedef _Approach = ({MallSegment edge, Duration time, int? steps});

/// Shared by live iPhone observations and deterministic replays. Only the
/// recorded start pose and direction-specific sequences can establish position.
class MallNavigation {
  MallNavigation(
    MallMap map, {
    required this.startId,
    required this.shopId,
    Map<String, int> segmentStepWeights = const {},
  }) : _map = map,
       _segmentStepWeights = Map.unmodifiable(segmentStepWeights) {
    final floor = map.anchorNode(startId)?.floorId;
    final shop = map.shops[shopId];
    if (!map.startingApproaches.contains(startId) ||
        floor == null ||
        shop == null ||
        (shop.floorId != floor &&
            map.planRoute(startId, shopId, includeBlocked: true) == null)) {
      throw ArgumentError(
        'Mall routing needs a recorded start and reachable shop',
      );
    }
    allReferenceIds = List.unmodifiable([
      for (final f in map.floors.keys) ...map.localizationViews(f),
    ]);
    _loadFloor(floor);
    _routePlan = map.planRoute(
      startId,
      shopId,
      segmentStepWeights: _segmentStepWeights,
    );
    _set(_routePlan == null ? MallCueKind.unmapped : MallCueKind.seeking);
  }

  static const alignmentDelay = Duration(seconds: 12);
  static const maximumFrameAge = Duration(seconds: 2);
  static const positionValidity = Duration(seconds: 5);
  static const _approachValidity = Duration(seconds: 8);
  static const _minimumSteps = 2;

  MallMap _map;
  Map<String, int> _segmentStepWeights;
  final String startId, shopId;
  late final List<String> allReferenceIds;
  late String _currentFloorId;
  late List<String> _referenceIds;
  late List<String> _poseViews;
  final _approaches = <String, String>{}, _ends = <String, String>{};
  final _signs = <String, MallSign>{};
  ({MallSign sign, Duration time, int? steps})? _signCandidate;
  String? _visibleSign;
  String? get visibleSign => _visibleSign;
  bool get hasSigns => _signs.isNotEmpty;
  String get currentFloorId => _currentFloorId;
  List<String> get referenceIds => _referenceIds;
  String? _incomingId;
  int _lastSequence = 0;
  Duration? _seekingSince;
  Duration? _lastFrameAt, _lastSeenAt, _anchorCandidateAt;
  Duration? _evidenceAfter, _signSeenAt;
  String? _lastMatchedView;
  int? _anchorSteps;
  bool _requiresAnchor = true, _ended = false;
  _Approach? _approach;
  String? _pendingDoor;
  MallObservation? _doorCandidate;
  bool _atDoor = false;
  int? _doorSteps;
  MallConnector? _pendingLift;
  MallConnector? _inLift;
  MallConnector? _exitingLift;
  String? _confirmedExitFloorId;
  bool _exitFloorOcrMatched = false;
  bool _exitWasWrongFloor = false;
  List<MallRouteStep>? _routePlan;
  MallConfirmationEvent? _lastConfirmation;
  MallConfirmationEvent? get lastConfirmation => _lastConfirmation;
  late MallCue _cue;
  MallCue get cue => _cue;

  MallConnector? get activeLiftConnector =>
      _inLift ?? _exitingLift ?? _pendingLift;
  String? get plannedFloorLabel {
    final connector = activeLiftConnector;
    if (connector == null) return null;
    final toFloor = _map.nodes[connector.toNodeId]?.floorId;
    return toFloor == null ? null : _map.floors[toFloor]?.label;
  }

  MallNode? get lastConfirmed =>
      _incomingId == null ? null : _map.anchorNode(_incomingId!);
  List<MallRouteStep>? get routePlan =>
      _routePlan == null ? null : List.unmodifiable(_routePlan!);
  List<MallSegment>? get plan => _routePlan == null
      ? null
      : List.unmodifiable([
          for (final step in _routePlan!)
            if (step is MallWalkStep) step.segment,
        ]);
  String? get passageToReport {
    if (_ended ||
        _atDoor ||
        _requiresAnchor ||
        _inLift != null ||
        _exitingLift != null ||
        _lastSeenAt == null) {
      return null;
    }
    if (_approach != null) return _approach!.edge.id;
    final first = _routePlan?.firstOrNull;
    return first is MallWalkStep ? first.segment.id : null;
  }

  void _loadFloor(String floorId) {
    _currentFloorId = floorId;
    _referenceIds = List.unmodifiable(_map.localizationViews(floorId));
    _approaches.clear();
    _ends.clear();
    _signs.clear();
    for (final edge in _map.segments.values.where(
      (e) => _map.nodes[e.fromId]?.floorId == floorId,
    )) {
      _approaches[edge.approachViewId] = edge.id;
      _ends[edge.endViewId] = edge.id;
    }
    for (final sign in _map.signs.values.where(
      (s) => _map.nodes[s.nodeId]?.floorId == floorId,
    )) {
      _signs[sign.viewId] = sign;
    }
    _poseViews = [
      for (final id in _referenceIds)
        if (!_signs.containsKey(id)) id,
    ];
  }

  void _set(
    MallCueKind kind, {
    String? landmark,
    MallDirection? direction,
    MallSide? side,
  }) {
    _cue = (kind: kind, landmark: landmark, direction: direction, side: side);
  }

  void tick(Duration now) {
    if (_ended || _inLift != null) return;
    if (cue.kind == MallCueKind.seeking ||
        cue.kind == MallCueKind.exitLiftChecking) {
      final started = _seekingSince ??= now;
      if (now - started >= alignmentDelay) {
        if (_exitingLift != null) {
          _anchorCandidateAt = null;
          _exitFloorOcrMatched = false;
          _evidenceAfter = now;
        }
        _set(
          _incomingId == null && _exitingLift == null
              ? MallCueKind.alignmentHelp
              : MallCueKind.lost,
          landmark:
              lastConfirmed?.name ??
              (_exitingLift == null
                  ? null
                  : _map.nodes[_exitingLift!.toNodeId]?.name),
        );
      }
    }
    if (_signSeenAt case final seen? when now - seen > positionValidity) {
      _visibleSign = null;
    }
    if (_approach case final approach?
        when now - approach.time > _approachValidity) {
      _clearApproach();
    }
    final last = _lastSeenAt;
    if (last == null || now - last <= positionValidity) return;
    _evidenceAfter = last + positionValidity;
    _requireNewAnchor();
    if (cue.kind != MallCueKind.unmapped &&
        cue.kind != MallCueKind.passageClosed) {
      _set(MallCueKind.lost, landmark: lastConfirmed?.name);
    }
  }

  /// User confirmed boarding the lift at the entrance. Immediately invalidates
  /// source-floor position and pauses walking guidance until exit verification.
  void boardLift({required Duration now}) {
    final connector = _pendingLift;
    if (_ended || connector == null) return;
    _inLift = connector;
    _pendingLift = null;
    _exitingLift = null;
    _confirmedExitFloorId = null;
    _exitFloorOcrMatched = false;
    _exitWasWrongFloor = false;
    _incomingId = null;
    _requireNewAnchor();
    _evidenceAfter = now;
    _seekingSince = null;
    _set(MallCueKind.inLift, landmark: _map.lifts[connector.liftId]!.name);
  }

  /// User exited the lift. Requires fresh post-exit floor evidence AND visual
  /// match to the recorded exit landmark before resuming walking directions.
  void exitLift({required Duration now, String? confirmedFloorId}) {
    final connector = _inLift;
    if (_ended || connector == null) return;
    _inLift = null;
    _exitingLift = connector;
    _confirmedExitFloorId = confirmedFloorId;
    _exitFloorOcrMatched = false;
    _exitWasWrongFloor = false;
    _requireNewAnchor();
    _evidenceAfter = now;
    _seekingSince = now;
    final plannedFloorId = _map.nodes[connector.toNodeId]!.floorId;
    if (confirmedFloorId != null && confirmedFloorId != plannedFloorId) {
      // Wrong floor: switch active floor views if known; check whether this
      // lift has any verified exit on the confirmed actual floor.
      if (_map.floors.containsKey(confirmedFloorId)) {
        _loadFloor(confirmedFloorId);
      }
      final altExit = _map.connectors.values
          .where(
            (c) =>
                !c.blocked &&
                c.liftId == connector.liftId &&
                _map.nodes[c.toNodeId]?.floorId == confirmedFloorId,
          )
          .firstOrNull;
      if (altExit != null) {
        _exitingLift = altExit;
        _exitWasWrongFloor = true;
        _set(
          MallCueKind.exitLiftChecking,
          landmark: _map.nodes[altExit.toNodeId]!.name,
        );
      } else {
        _exitingLift = null;
        _confirmedExitFloorId = null;
        _exitFloorOcrMatched = false;
        _exitWasWrongFloor = false;
        _set(
          MallCueKind.lost,
          landmark: _map.floors[confirmedFloorId]?.label ?? confirmedFloorId,
        );
      }
      return;
    }
    _loadFloor(plannedFloorId);
    _set(
      MallCueKind.exitLiftChecking,
      landmark: _map.nodes[connector.toNodeId]!.name,
    );
  }

  /// Supply explicit user/companion actual floor confirmation while verifying
  /// the lift exit. Passing `null` reports an unknown/unrecorded floor and
  /// immediately invalidates guidance. Never confirms position without fresh
  /// visual exit match.
  void confirmExitFloor(String? floorId, {required Duration now}) {
    final exiting = _exitingLift;
    if (_ended || exiting == null) return;
    if (floorId == null) {
      _exitingLift = null;
      _confirmedExitFloorId = null;
      _exitFloorOcrMatched = false;
      _exitWasWrongFloor = false;
      _requireNewAnchor();
      _evidenceAfter = now;
      _seekingSince = null;
      _set(MallCueKind.lost);
      return;
    }
    final targetFloorId = _map.nodes[exiting.toNodeId]!.floorId;
    if (floorId != targetFloorId) {
      _inLift = exiting;
      _exitingLift = null;
      exitLift(now: now, confirmedFloorId: floorId);
      return;
    }
    _confirmedExitFloorId = floorId;
  }

  bool _matchesFloorEvidence(MallConnector connector, List<String> ocrText) {
    final targetFloorId = _map.nodes[connector.toNodeId]!.floorId;
    if (_confirmedExitFloorId == targetFloorId) return true;
    String norm(String s) => s.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final words = ocrText.map(norm).where((w) => w.isNotEmpty).toSet();
    if (words.isEmpty) return false;
    final expected = <String>{
      norm(_map.floors[targetFloorId]!.label),
      for (final m in connector.floorMarkers) norm(m),
    };
    return words.any(expected.contains);
  }

  void observe(MallObservation frame, {required Duration now}) {
    _lastConfirmation = null;
    tick(now);
    final lastFrame = _lastFrameAt;
    if (_ended ||
        _inLift != null ||
        cue.kind == MallCueKind.cameraPaused ||
        frame.sequence <= _lastSequence ||
        frame.capturedAt.isNegative ||
        frame.capturedAt > now ||
        (_evidenceAfter != null && frame.capturedAt <= _evidenceAfter!) ||
        now - frame.capturedAt > maximumFrameAge ||
        (lastFrame != null && frame.capturedAt <= lastFrame)) {
      return;
    }
    _lastSequence = frame.sequence;
    _lastFrameAt = frame.capturedAt;
    final (match, ambiguous) = _matchPoseViews(frame.distances);
    final sign = _matchedSign(frame);
    if (_exitingLift case final exiting?) {
      if (ambiguous) {
        _anchorCandidateAt = null;
        _exitFloorOcrMatched = false;
        _evidenceAfter = frame.capturedAt;
        _set(MallCueKind.lost, landmark: _map.nodes[exiting.toNodeId]!.name);
        return;
      }
      if (_matchesFloorEvidence(exiting, frame.text)) {
        _exitFloorOcrMatched = true;
      }
      if (match != exiting.exitViewId) {
        _anchorCandidateAt = null;
        return;
      }
      final prior = _anchorCandidateAt;
      if (prior == null || frame.capturedAt - prior > positionValidity) {
        _anchorCandidateAt = frame.capturedAt;
        return;
      }
      final targetFloorId = _map.nodes[exiting.toNodeId]!.floorId;
      final floorConfirmed =
          _confirmedExitFloorId == targetFloorId || _exitFloorOcrMatched;
      if (!floorConfirmed) return;
      final rerouted = _exitWasWrongFloor;
      _exitingLift = null;
      _confirmedExitFloorId = null;
      _exitFloorOcrMatched = false;
      _exitWasWrongFloor = false;
      _accept(exiting.id, frame, rerouted: rerouted);
      return;
    }
    final anchor = _incomingId ?? startId;
    final anchorView = _map.anchorView(anchor)!;
    _visibleSign = null;
    if (ambiguous) {
      _requireNewAnchor();
      if (_incomingId != null) {
        _set(MallCueKind.lost, landmark: lastConfirmed?.name);
      }
      return;
    }
    final signDistance = frame.distances[sign?.viewId];
    if (match == null ||
        (sign != null &&
            signDistance != null &&
            signDistance <= RouteLocalizer.maxDistance &&
            signDistance < frame.distances[match]! + RouteLocalizer.minGap)) {
      _doorCandidate = null;
      _anchorCandidateAt = null;
      if (_atDoor &&
          (frame.stationarySample == null ||
              _stepsChanged(_doorSteps, frame.walkingSteps))) {
        _losePosition();
      }
      if (sign != null) _seeSign(sign, frame);
      return;
    }

    if (_pendingDoor case final door?) {
      final edge = _map.segments[door]!;
      if (!edge.blocked && match == edge.endViewId) {
        _checkDoorStop(edge, frame);
        return;
      }
      _clearApproach();
    }

    final differentView = match != _lastMatchedView;
    _lastMatchedView = match;
    final doorSide = _map.shops[shopId]!.entrances[anchor];
    if (match == anchorView) {
      _approach = null;
      _signCandidate = null;
      if (doorSide != null && _map.segments[anchor]?.blocked == false) {
        if (_atDoor &&
            _validDoorFrame(anchorView, frame) &&
            !_stepsChanged(_doorSteps, frame.walkingSteps)) {
          _lastSeenAt = frame.capturedAt;
          return;
        }
        _atDoor = false;
        if (_doorConfirmed(anchorView, frame)) {
          _accept(anchor, frame, side: doorSide);
        }
      } else if (_requiresAnchor) {
        _confirmAnchor(anchor, frame);
      } else {
        _lastSeenAt = frame.capturedAt;
        _anchorSteps = frame.walkingSteps;
        if (cue.kind == MallCueKind.checking) _atAnchor();
      }
      return;
    }
    _anchorCandidateAt = null;
    if (_atDoor) {
      _losePosition();
      return;
    }
    final approaching = _approaches[match];
    final edge = _map.segments[approaching ?? _ends[match]];
    if (edge == null || !_eligible(edge, anchor)) {
      if (!_requiresAnchor) _losePosition();
      return;
    }
    if (edge.blocked) {
      _requireNewAnchor();
      _set(MallCueKind.passageClosed, landmark: lastConfirmed?.name);
      return;
    }
    if (approaching != null) {
      _seeApproach(edge, frame, differentView: differentView);
    } else {
      _seeEnd(edge, frame);
    }
  }

  bool _eligible(MallSegment edge, String anchor) => _requiresAnchor
      ? _incomingId != null
      : _map.turn(anchor, edge.id) != null;

  void _losePosition() {
    _requireNewAnchor();
    _set(MallCueKind.lost, landmark: lastConfirmed?.name);
  }

  MallSign? _matchedSign(MallObservation frame) {
    final (view, ambiguous) = matchViews(frame.distances, _signs.keys);
    if (ambiguous) return null;
    final visual = _signs[view];
    String normalize(String s) =>
        s.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final words = frame.text.map(normalize).toSet();
    final names = _signs.values
        .where((s) => words.contains(normalize(s.name)))
        .toList();
    if (visual != null) {
      return names.isEmpty || names.contains(visual) ? visual : null;
    }
    return names.length == 1 ? names.single : null;
  }

  void _seeSign(MallSign sign, MallObservation frame) {
    _visibleSign = sign.name;
    _signSeenAt = frame.capturedAt;
    final edge = _map.segments[sign.segmentId];
    if (edge == null ||
        edge.blocked ||
        !_eligible(edge, _incomingId ?? startId)) {
      _signCandidate = null;
      return;
    }
    final prior = _signCandidate;
    if (prior?.sign.id == sign.id) return;
    _signCandidate = (
      sign: sign,
      time: frame.capturedAt,
      steps: frame.walkingSteps,
    );
    if (_approach != null && _approach!.edge.id != edge.id) _clearApproach();
    if (prior == null || prior.sign.segmentId != edge.id) return;
    if (prior.sign.order! >= sign.order!) {
      _clearApproach();
      return;
    }
    if (frame.capturedAt - prior.time > _approachValidity ||
        !_motionSince(prior.steps, frame.walkingSteps)) {
      return;
    }
    _approach = (edge: edge, time: frame.capturedAt, steps: frame.walkingSteps);
    if (!_requiresAnchor) _lastSeenAt = frame.capturedAt;
  }

  void _confirmAnchor(String anchor, MallObservation frame) {
    final prior = _anchorCandidateAt;
    if (prior == null || frame.capturedAt - prior > positionValidity) {
      _anchorCandidateAt = frame.capturedAt;
      return;
    }
    _accept(anchor, frame, first: _incomingId == null);
  }

  /// Updates learned median step weights for Dijkstra planning without
  /// resetting the current anchor or interrupting an active cue.
  void updateSegmentWeights(Map<String, int> weights) {
    _segmentStepWeights = Map.unmodifiable(weights);
    _routePlan = _map.planRoute(
      _incomingId ?? startId,
      shopId,
      segmentStepWeights: _segmentStepWeights,
    );
  }

  void _accept(
    String anchor,
    MallObservation frame, {
    bool first = false,
    bool rerouted = false,
    MallSide? side,
  }) {
    _clearApproach();
    _signCandidate = null;
    final recovered = _requiresAnchor && _incomingId != null;
    final priorSteps = _anchorSteps;
    _incomingId = anchor;
    _anchorSteps = frame.walkingSteps;
    _lastSeenAt = frame.capturedAt;
    _requiresAnchor = false;
    _anchorCandidateAt = null;
    _pendingLift = null;
    _routePlan = _map.planRoute(
      anchor,
      shopId,
      segmentStepWeights: _segmentStepWeights,
    );
    final viewId = _map.anchorView(anchor);
    final dist = viewId == null ? null : frame.distances[viewId];
    if (viewId != null && dist != null && dist.isFinite) {
      final isSegment = _map.segments.containsKey(anchor);
      final deltaSteps =
          (isSegment &&
              priorSteps != null &&
              frame.walkingSteps != null &&
              frame.walkingSteps! > priorSteps)
          ? frame.walkingSteps! - priorSteps
          : null;
      _lastConfirmation = (
        viewId: viewId,
        distance: dist,
        completedSegmentId: isSegment ? anchor : null,
        segmentSteps: deltaSteps,
      );
    }
    if (side != null) {
      _atDoor = true;
      _doorSteps = frame.walkingSteps;
      _set(MallCueKind.arrived, landmark: lastConfirmed?.name, side: side);
    } else {
      _atAnchor(first: first, rerouted: rerouted, recovered: recovered);
    }
  }

  bool _announceDirection(String anchor, MallDirection direction) =>
      direction != MallDirection.straight ||
      _map.outgoing(anchor, includeBlocked: true).length +
              _map.outgoingConnectors(anchor, includeBlocked: true).length >
          1;

  void _atAnchor({
    bool first = false,
    bool rerouted = false,
    bool recovered = false,
  }) {
    final next = _routePlan?.firstOrNull;
    final node = lastConfirmed?.name;
    if (next == null) {
      final blocked =
          _routePlan == null &&
          _map.planRoute(_incomingId!, shopId, includeBlocked: true) != null;
      _set(
        blocked ? MallCueKind.passageClosed : MallCueKind.unmapped,
        landmark: node,
      );
      return;
    }
    if (next is MallLiftStep) {
      _pendingLift = next.connector;
      _set(
        MallCueKind.enterLift,
        landmark: _map.lifts[next.connector.liftId]!.name,
        direction: _map.turn(_incomingId!, next.connector.id),
      );
      return;
    }
    final nextSegment = (next as MallWalkStep).segment;
    final direction = _map.turn(_incomingId!, nextSegment.id);
    final turn =
        direction != null && _announceDirection(_incomingId!, direction)
        ? direction
        : null;
    if (rerouted) {
      _set(MallCueKind.rerouted, landmark: node, direction: direction);
    } else if (turn != null) {
      _set(MallCueKind.turn, landmark: node, direction: turn);
    } else if (recovered) {
      _set(MallCueKind.recovered, landmark: node);
    } else {
      _set(first ? MallCueKind.located : MallCueKind.checking, landmark: node);
    }
  }

  void _seeApproach(
    MallSegment edge,
    MallObservation frame, {
    required bool differentView,
  }) {
    _doorCandidate = null;
    _signCandidate = null;
    final previous = _approach;
    if (!differentView && previous == null) return;
    if (previous?.edge.id != edge.id ||
        (previous?.steps == null && frame.walkingSteps != null)) {
      _approach = (
        edge: edge,
        time: frame.capturedAt,
        steps: frame.walkingSteps,
      );
    }
    // Repeated matches at the same view cannot create or extend a preview
    // just because the step count has changed.
    if (!differentView || _requiresAnchor) return;
    final approachDist = frame.distances[edge.approachViewId];
    if (approachDist != null && approachDist.isFinite) {
      _lastConfirmation = (
        viewId: edge.approachViewId,
        distance: approachDist,
        completedSegmentId: null,
        segmentSteps: null,
      );
    }
    final firstStep = _routePlan?.firstOrNull;
    final approachesPlanned =
        firstStep is MallWalkStep && firstStep.segment.id == edge.id;
    final moved = _motionSince(_anchorSteps, frame.walkingSteps);
    final upcoming = (_routePlan?.length ?? 0) > 1 ? _routePlan![1] : null;
    final direction = upcoming == null ? null : _map.turn(edge.id, upcoming.id);
    if (moved) _lastSeenAt = frame.capturedAt;
    if (approachesPlanned &&
        moved &&
        direction != null &&
        _announceDirection(edge.id, direction)) {
      _set(
        MallCueKind.prepareTurn,
        landmark: _map.nodes[edge.toId]!.name,
        direction: direction,
      );
    } else if (cue.kind != MallCueKind.unmapped) {
      _set(MallCueKind.checking, landmark: lastConfirmed?.name);
    }
  }

  void _seeEnd(MallSegment edge, MallObservation frame) {
    final approach = _approach;
    if (edge.blocked ||
        approach?.edge.id != edge.id ||
        !_motionSince(approach?.steps, frame.walkingSteps)) {
      // If the end was already visible while stationary, further counts
      // against that same view cannot make the observed sequence a walk.
      _clearApproach();
      if (!_requiresAnchor && cue.kind != MallCueKind.unmapped) {
        _set(MallCueKind.checking, landmark: lastConfirmed?.name);
      }
      return;
    }
    final side = _map.shops[shopId]!.entrances[edge.id];
    if (side != null) {
      _checkDoorStop(edge, frame);
      return;
    }
    final firstStep = _routePlan?.firstOrNull;
    final onPlan = firstStep is MallWalkStep && firstStep.segment.id == edge.id;
    _accept(edge.id, frame, rerouted: !onPlan);
  }

  void _checkDoorStop(MallSegment edge, MallObservation frame) {
    // The approach and movement established the door candidate. Once stopped,
    // the pedometer may go quiet while fresh images and inertial samples continue.
    _pendingDoor = edge.id;
    _approach = null;
    _lastSeenAt = frame.capturedAt;
    if (_doorConfirmed(edge.endViewId, frame)) {
      _accept(edge.id, frame, side: _map.shops[shopId]!.entrances[edge.id]);
    }
  }

  // The pedometer may stop reporting when the user stands still at a door.
  static bool _stepsChanged(int? earlier, int? current) =>
      earlier != null && current != null && earlier != current;

  bool _validDoorFrame(String view, MallObservation frame) =>
      frame.alignedEntranceView == view &&
      frame.stationarySample?.isFinite == true;

  bool _doorConfirmed(String view, MallObservation frame) {
    _set(MallCueKind.checkingEntrance, landmark: _map.shops[shopId]!.name);
    if (!_validDoorFrame(view, frame)) {
      _doorCandidate = null;
      return false;
    }
    final previous = _doorCandidate;
    _doorCandidate = frame;
    return previous != null &&
        previous.alignedEntranceView == view &&
        frame.capturedAt - previous.capturedAt <= maximumFrameAge &&
        frame.stationarySample! > previous.stationarySample! &&
        !_stepsChanged(previous.walkingSteps, frame.walkingSteps);
  }

  void recheckEntrance(Duration now) {
    tick(now);
    if (!_atDoor) return;
    _atDoor = false;
    _evidenceAfter = now;
    _doorCandidate = null;
    _set(MallCueKind.checkingEntrance, landmark: _map.shops[shopId]!.name);
  }

  void cameraPaused({Duration? now}) {
    _requireNewAnchor();
    if (now != null || _lastFrameAt != null) {
      _evidenceAfter = now ?? _lastFrameAt;
    }
    _set(
      MallCueKind.cameraPaused,
      landmark:
          lastConfirmed?.name ??
          (_exitingLift == null
              ? null
              : _map.nodes[_exitingLift!.toNodeId]?.name),
    );
  }

  void blockPassage(String segmentId, {Duration? now}) {
    updatePassages(_map.withPassageStatus(segmentId, blocked: true), now: now);
  }

  void updatePassages(MallMap map, {Duration? now}) {
    if (!map.segments.values.any(
          (edge) => edge.blocked != _map.segments[edge.id]?.blocked,
        ) &&
        !map.connectors.values.any(
          (c) => c.blocked != _map.connectors[c.id]?.blocked,
        )) {
      return;
    }
    _map = map;
    _evidenceAfter = now ?? _lastFrameAt;
    _routePlan = _map.planRoute(
      _incomingId ?? startId,
      shopId,
      segmentStepWeights: _segmentStepWeights,
    );
    _requireNewAnchor();
    _set(MallCueKind.passageClosed, landmark: lastConfirmed?.name);
  }

  void seekPosition({bool restartCamera = false, Duration? now}) {
    _requireNewAnchor();
    _evidenceAfter = now ?? _lastFrameAt;
    _seekingSince = now;
    if (restartCamera) {
      _lastFrameAt = null;
      _lastSequence = 0;
    }
    if (_exitingLift case final exiting?) {
      _set(
        MallCueKind.exitLiftChecking,
        landmark: _map.nodes[exiting.toNodeId]!.name,
      );
      return;
    }
    _set(MallCueKind.seeking, landmark: lastConfirmed?.name);
  }

  void end() {
    _ended = true;
    _pendingLift = null;
    _inLift = null;
    _exitingLift = null;
    _confirmedExitFloorId = null;
    _exitFloorOcrMatched = false;
    _exitWasWrongFloor = false;
    _requireNewAnchor();
    _set(MallCueKind.ended);
  }

  void _requireNewAnchor() {
    _lastSeenAt = _anchorCandidateAt = null;
    _lastMatchedView = null;
    _anchorSteps = null;
    _requiresAnchor = true;
    _pendingLift = null;
    _exitFloorOcrMatched = false;
    _atDoor = false;
    _visibleSign = null;
    _signCandidate = null;
    _lastConfirmation = null;
    _clearApproach();
  }

  void _clearApproach() {
    _approach = null;
    _doorCandidate = null;
    _pendingDoor = null;
  }

  static bool _motionSince(int? earlier, int? now) =>
      earlier != null &&
      earlier >= 0 &&
      now != null &&
      now - earlier >= _minimumSteps;

  Set<String> _scopedPoseViews() {
    if (_requiresAnchor || _incomingId == null || _exitingLift != null) {
      return const {};
    }
    final anchor = _incomingId!;
    final views = <String>{};
    final anchorView = _map.anchorView(anchor);
    if (anchorView != null) views.add(anchorView);
    for (final edge in _map.outgoing(anchor, includeBlocked: true)) {
      views.add(edge.approachViewId);
      views.add(edge.endViewId);
    }
    if (_pendingDoor case final door?) {
      final edge = _map.segments[door];
      if (edge != null) views.add(edge.endViewId);
    }
    return views;
  }

  /// Applies graph-prior disambiguation while anchored: if a graph-adjacent
  /// view is strictly the #1 closest view on the floor and clears [minGap]
  /// against all other graph-adjacent views (anchor + fork branches), distant
  /// non-adjacent lookalikes do not falsely trigger ambiguity.
  (String?, bool) _matchPoseViews(Map<String, double> distances) {
    final global = matchViews(distances, _poseViews);
    if (!global.$2) return global;
    final scoped = _scopedPoseViews();
    if (scoped.isEmpty) return global;
    String? globalBest;
    var globalLowest = double.infinity;
    for (final ref in _poseViews) {
      final d = distances[ref];
      if (d == null || !d.isFinite || d < 0) return (null, false);
      if (d < globalLowest) {
        globalLowest = d;
        globalBest = ref;
      }
    }
    if (globalBest == null || !scoped.contains(globalBest)) return global;
    final local = matchViews(distances, scoped);
    return local.$1 == globalBest && !local.$2 ? local : global;
  }

  static (String?, bool) matchViews(
    Map<String, double> distances,
    Iterable<String> references,
  ) {
    String? best;
    var lowest = double.infinity, second = double.infinity;
    for (final ref in references) {
      final distance = distances[ref];
      if (distance == null || !distance.isFinite || distance < 0) {
        return (null, false);
      }
      if (distance < lowest) {
        second = lowest;
        lowest = distance;
        best = ref;
      } else if (distance < second) {
        second = distance;
      }
    }
    if (lowest > RouteLocalizer.maxDistance) return (null, false);
    if (second - lowest < RouteLocalizer.minGap) return (null, true);
    return (best, false);
  }
}
