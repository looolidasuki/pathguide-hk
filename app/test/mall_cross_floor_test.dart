import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_map.dart';
import 'package:pathguide/mall/mall_navigation.dart';
import 'package:pathguide/mall/mall_recording.dart';
import 'package:pathguide/mall/mall_store.dart';
import 'package:pathguide/route_memory/route_localizer.dart';
import 'package:pathguide/route_memory/route_package.dart';

import 'captured_route_store_test.dart' show TestVault;
import 'support/mall_fixture.dart';

class _CrossFloorFixture {
  _CrossFloorFixture() {
    start = recording.recordStart(
      name: '地下入口',
      facing: '面向大堂',
      capture: mallCapture(id, 1),
    );
    recording.beginSegment(MallDirection.straight);
    recording.recordApproach(mallCapture(id, 2));
    toLift = recording.finishSegment(
      name: '升降機大堂',
      capture: mallCapture(id, 3),
    );
    recording.beginElevator(
      direction: MallDirection.right,
      newLiftName: '升降機 A',
      plannedFloorLabel: '3/F',
    );
    connector = recording.finishElevator(
      actualFloor: floor3,
      exitNodeName: '三樓升降機出口',
      exitFacing: '出𨋢正前方',
      exitCapture: mallCapture(id, 4),
      floorMarkers: const ['3/F', '3F'],
    );
    recording.beginSegment(MallDirection.straight);
    recording.recordApproach(mallCapture(id, 5));
    shared3f = recording.finishSegment(
      name: '三樓走廊分叉',
      capture: mallCapture(id, 6),
    );
    recording.beginSegment(MallDirection.left);
    recording.recordApproach(mallCapture(id, 7));
    toShopA = recording.finishSegment(
      name: '店 A 門外',
      capture: mallCapture(id, 8),
      door: const MallDoorDetails(name: '店 A', side: MallSide.left),
    );
    // Reuse the same lift + shared 3/F corridor for Shop B without re-recording.
    recording.continueFrom(shared3f.id);
    recording.beginSegment(MallDirection.right);
    recording.recordApproach(mallCapture(id, 9));
    toShopB = recording.finishSegment(
      name: '店 B 門外',
      capture: mallCapture(id, 10),
      door: const MallDoorDetails(name: '店 B', side: MallSide.right),
    );
    map = recording.build();
    shopA = map.search('店 A').single;
    shopB = map.search('店 B').single;
  }

  final id = 'mall-cf2';
  final floorG = const MallFloor('gf', 'G/F');
  final floor3 = const MallFloor('f3', '3/F');
  late final recording = MallRecording(
    id: id,
    name: '測試商場',
    floor: floorG,
  );
  late final MallStart start;
  late final MallSegment toLift, shared3f, toShopA, toShopB;
  late final MallConnector connector;
  late final MallMap map;
  late final MallShop shopA, shopB;
}

MallObservation _obs(
  MallNavigation nav,
  int seq,
  int sec, {
  String? matchView,
  int? steps,
  double? stationary,
  String? alignedEntrance,
  List<String> text = const [],
}) {
  final distances = <String, double>{
    for (final id in nav.referenceIds) id: id == matchView ? 0.1 : 25.0,
  };
  return MallObservation(
    sequence: seq,
    capturedAt: Duration(seconds: sec),
    distances: distances,
    walkingSteps: steps,
    stationarySample: stationary,
    alignedEntranceView: alignedEntrance,
    text: text,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late TestVault vault;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pathguide-mall-cf2-');
    vault = TestVault();
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'cross-floor map persists as schema 11, reopens intact, and shares one lift for two destinations',
    () async {
      final f = _CrossFloorFixture();
      final store = await MallStore.open(root: root, vault: vault);
      final saved = await store.saveRecording(f.recording);

      // Verify schema 11 is used for cross-floor while schema 10 remains for same-floor.
      final doc = RouteDocument(
        id: saved.map.id,
        name: saved.map.name,
        buildingId: saved.map.id,
        nodes: const [],
        edges: const [],
        source: RouteContentSource.mall,
        mall: saved.map,
        views: saved.views,
        featureRevision: RouteLocalizer.featureRevision,
        preprocessRevision: RouteLocalizer.preprocessRevision,
      );
      final encoded = doc.toMap();
      expect(encoded['schemaVersion'], 11);

      // Schema 10 must reject a payload that smuggles cross-floor data.
      expect(
        () => RouteDocument.fromMap({...encoded, 'schemaVersion': 10}),
        throwsA(isA<RouteStoreFailure>()),
      );

      // Reopen from encrypted store and verify both Shop A and Shop B reuse
      // the single recorded lift connector and shared 3/F corridor.
      final reopened = await MallStore.open(root: root, vault: vault);
      final loaded = await reopened.read((await reopened.list()).single);
      final map = loaded.map;
      expect(map.lifts, hasLength(1));
      expect(map.connectors, hasLength(1));

      final routeA = map.planRoute(f.start.id, f.shopA.id);
      final routeB = map.planRoute(f.start.id, f.shopB.id);
      expect(routeA?.map((s) => s.id), [
        f.toLift.id,
        f.connector.id,
        f.shared3f.id,
        f.toShopA.id,
      ]);
      expect(routeB?.map((s) => s.id), [
        f.toLift.id,
        f.connector.id,
        f.shared3f.id,
        f.toShopB.id,
      ]);
      // Reverse direction (3/F -> G/F) is never auto-generated.
      expect(map.outgoingConnectors(f.connector.id), isEmpty);
      // Same-floor helper returns null for cross-floor targets.
      expect(map.route(f.start.id, f.shopA.id), isNull);
    },
  );

  test(
    'same-floor maps without lifts stay schema 10 for backward compatibility',
    () {
      final fork = MallFork();
      final map = fork.recording.build();
      final doc = RouteDocument(
        id: map.id,
        name: map.name,
        buildingId: map.id,
        nodes: const [],
        edges: const [],
        source: RouteContentSource.mall,
        mall: map,
        views: fork.recording.views.toList(),
        featureRevision: RouteLocalizer.featureRevision,
        preprocessRevision: RouteLocalizer.preprocessRevision,
      );
      final encoded = doc.toMap();
      expect(encoded['schemaVersion'], 10);
      final decoded = RouteDocument.fromMap(encoded);
      expect(decoded.mall!.lifts, isEmpty);
      expect(decoded.mall!.connectors, isEmpty);
    },
  );

  test(
    'rejects invalid elevator connections: same floor, pending draft, and duplicate lift merge by name',
    () {
      final floorG = const MallFloor('gf', 'G/F');
      final floor3 = const MallFloor('f3', '3/F');
      final rec = MallRecording(id: 'mall-bad', name: '商場', floor: floorG);
      final start = rec.recordStart(
        name: '入口',
        facing: '向前',
        capture: mallCapture('mall-bad', 1),
      );

      // Begin elevator -> cannot build while unverified draft is pending.
      final ride1 = rec.beginElevator(
        direction: MallDirection.straight,
        newLiftName: '升降機 1',
      );
      expect(rec.inElevator, isTrue);
      expect(rec.incomingId, isNull);
      expect(() => rec.build(), throwsFormatException);

      // Same-floor exit must be rejected.
      expect(
        () => rec.finishElevator(
          actualFloor: floorG,
          exitNodeName: '同層出口',
          exitFacing: '正前',
          exitCapture: mallCapture('mall-bad', 2),
        ),
        throwsFormatException,
      );

      // Interrupting capture discards the unverified elevator draft cleanly.
      rec.interruptCapture();
      expect(rec.inElevator, isFalse);
      expect(rec.connectors, isEmpty);

      // Creating a second lift with the same display name gets a distinct ID.
      rec.continueFrom(start.id);
      final ride2 = rec.beginElevator(
        direction: MallDirection.left,
        newLiftName: '升降機 1',
      );
      expect(ride2.lift.id, isNot(ride1.lift.id));
      final conn = rec.finishElevator(
        actualFloor: floor3,
        exitNodeName: '三樓出口',
        exitFacing: '出𨋢正前',
        exitCapture: mallCapture('mall-bad', 3),
      );
      expect(rec.connectors, hasLength(1));

      // Undo removes connector and its exit view cleanly.
      rec.removeConnector(conn.id);
      expect(rec.connectors, isEmpty);
      expect(rec.build().connectors, isEmpty);
    },
  );

  test(
    'CF2/CF3 navigation: boarding lift clears previous floor, exit requires both visual landmark and floor evidence, and routes Shop A vs Shop B distinctly',
    () {
      final f = _CrossFloorFixture();

      // Run Journey A (G/F -> Lift A -> 3/F -> left to Shop A)
      final navA = MallNavigation(
        f.map,
        startId: f.start.id,
        shopId: f.shopA.id,
      );
      expect(navA.cue.kind, MallCueKind.seeking);

      // Confirm start pose on G/F (2 fresh frames).
      navA.observe(
        _obs(navA, 1, 1, matchView: f.start.viewId, steps: 0),
        now: const Duration(seconds: 1),
      );
      navA.observe(
        _obs(navA, 2, 2, matchView: f.start.viewId, steps: 0),
        now: const Duration(seconds: 2),
      );
      expect(navA.cue.kind, MallCueKind.located);

      // Walk to lift entrance on G/F.
      navA.observe(
        _obs(navA, 3, 4, matchView: f.toLift.approachViewId, steps: 3),
        now: const Duration(seconds: 4),
      );
      expect(navA.cue.kind, MallCueKind.prepareTurn);
      expect(navA.cue.direction, MallDirection.right);

      navA.observe(
        _obs(navA, 4, 6, matchView: f.toLift.endViewId, steps: 6),
        now: const Duration(seconds: 6),
      );
      expect(navA.cue.kind, MallCueKind.enterLift);
      expect(navA.cue.landmark, '升降機 A');
      expect(navA.cue.direction, MallDirection.right);
      expect(navA.plannedFloorLabel, '3/F');

      // Board lift -> source-floor position & walking guidance cleared immediately!
      navA.boardLift(now: const Duration(seconds: 8));
      expect(navA.cue.kind, MallCueKind.inLift);
      expect(navA.lastConfirmed, isNull);
      expect(navA.passageToReport, isNull);

      // Frames observed while inside the lift are ignored.
      navA.observe(
        _obs(navA, 5, 10, matchView: f.toLift.endViewId, steps: 8),
        now: const Duration(seconds: 10),
      );
      expect(navA.cue.kind, MallCueKind.inLift);
      expect(navA.lastConfirmed, isNull);

      // Exit lift -> enters exitLiftChecking, never assumes planned floor!
      navA.exitLift(now: const Duration(seconds: 15));
      expect(navA.cue.kind, MallCueKind.exitLiftChecking);
      expect(navA.currentFloorId, f.floor3.id);

      // Stale frame captured before exitLift is rejected.
      navA.observe(
        _obs(navA, 6, 14, matchView: f.connector.exitViewId, text: ['3/F']),
        now: const Duration(seconds: 16),
      );
      expect(navA.cue.kind, MallCueKind.exitLiftChecking);

      // Visual exit match ALONE (without floor OCR or explicit floor confirmation)
      // must NOT resume walking directions.
      navA.observe(
        _obs(navA, 7, 17, matchView: f.connector.exitViewId, steps: 10),
        now: const Duration(seconds: 17),
      );
      navA.observe(
        _obs(navA, 8, 18, matchView: f.connector.exitViewId, steps: 10),
        now: const Duration(seconds: 18),
      );
      expect(navA.cue.kind, MallCueKind.exitLiftChecking);

      // Supply fresh OCR floor evidence + fresh visual exit match -> confirmed!
      navA.observe(
        _obs(
          navA,
          9,
          19,
          matchView: f.connector.exitViewId,
          steps: 10,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 19),
      );
      expect(navA.lastConfirmed?.id, f.connector.toNodeId);

      // Walk along shared 3/F corridor to junction -> Shop A gets LEFT turn!
      navA.observe(
        _obs(navA, 10, 21, matchView: f.shared3f.approachViewId, steps: 13),
        now: const Duration(seconds: 21),
      );
      expect(navA.cue.kind, MallCueKind.prepareTurn);
      expect(navA.cue.direction, MallDirection.left);

      navA.observe(
        _obs(navA, 11, 23, matchView: f.shared3f.endViewId, steps: 16),
        now: const Duration(seconds: 23),
      );
      expect(navA.cue.kind, MallCueKind.turn);
      expect(navA.cue.direction, MallDirection.left);

      // Now verify Journey B (same start, same lift, same 3/F corridor -> RIGHT to Shop B).
      final navB = MallNavigation(
        f.map,
        startId: f.start.id,
        shopId: f.shopB.id,
      );
      navB.observe(
        _obs(navB, 1, 1, matchView: f.start.viewId, steps: 0),
        now: const Duration(seconds: 1),
      );
      navB.observe(
        _obs(navB, 2, 2, matchView: f.start.viewId, steps: 0),
        now: const Duration(seconds: 2),
      );
      navB.observe(
        _obs(navB, 3, 4, matchView: f.toLift.approachViewId, steps: 3),
        now: const Duration(seconds: 4),
      );
      navB.observe(
        _obs(navB, 4, 6, matchView: f.toLift.endViewId, steps: 6),
        now: const Duration(seconds: 6),
      );
      expect(navB.cue.kind, MallCueKind.enterLift);
      navB.boardLift(now: const Duration(seconds: 8));
      navB.exitLift(now: const Duration(seconds: 12));
      // Explicit floor confirmation ALONE must not resume without visual exit match.
      navB.confirmExitFloor(f.floor3.id, now: const Duration(seconds: 13));
      expect(navB.cue.kind, MallCueKind.exitLiftChecking);

      // Two fresh visual exit frames confirm exit on 3/F.
      navB.observe(
        _obs(navB, 5, 14, matchView: f.connector.exitViewId, steps: 10),
        now: const Duration(seconds: 14),
      );
      navB.observe(
        _obs(navB, 6, 15, matchView: f.connector.exitViewId, steps: 10),
        now: const Duration(seconds: 15),
      );
      expect(navB.lastConfirmed?.id, f.connector.toNodeId);

      // Shared 3/F corridor -> Shop B gets RIGHT turn (not Shop A's left!).
      navB.observe(
        _obs(navB, 7, 17, matchView: f.shared3f.approachViewId, steps: 13),
        now: const Duration(seconds: 17),
      );
      expect(navB.cue.kind, MallCueKind.prepareTurn);
      expect(navB.cue.direction, MallDirection.right);
    },
  );

  test(
    'wrong exit floor or blocked lift pauses directions and never guesses',
    () {
      final f = _CrossFloorFixture();
      final nav = MallNavigation(
        f.map,
        startId: f.start.id,
        shopId: f.shopA.id,
      );
      nav.observe(
        _obs(nav, 1, 1, matchView: f.start.viewId, steps: 0),
        now: const Duration(seconds: 1),
      );
      nav.observe(
        _obs(nav, 2, 2, matchView: f.start.viewId, steps: 0),
        now: const Duration(seconds: 2),
      );
      nav.observe(
        _obs(nav, 3, 4, matchView: f.toLift.approachViewId, steps: 3),
        now: const Duration(seconds: 4),
      );
      nav.observe(
        _obs(nav, 4, 6, matchView: f.toLift.endViewId, steps: 6),
        now: const Duration(seconds: 6),
      );
      nav.boardLift(now: const Duration(seconds: 8));

      // Exited on wrong floor (G/F instead of 3/F) -> immediately lost, no direction.
      nav.exitLift(now: const Duration(seconds: 12), confirmedFloorId: f.floorG.id);
      expect(nav.cue.kind, MallCueKind.lost);
      expect(nav.cue.direction, isNull);

      // Blocking the lift connector removes cross-floor route.
      final blocked = f.map.withConnectorStatus(f.connector.id, blocked: true);
      expect(blocked.planRoute(f.start.id, f.shopA.id), isNull);
    },
  );
}
