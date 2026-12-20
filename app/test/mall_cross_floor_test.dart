import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_guidance_page.dart';
import 'package:pathguide/mall/mall_map.dart';
import 'package:pathguide/mall/mall_navigation.dart';
import 'package:pathguide/mall/mall_recording.dart';
import 'package:pathguide/mall/mall_store.dart';
import 'package:pathguide/route_memory/route_localizer.dart';
import 'package:pathguide/route_memory/route_package.dart';
import 'package:pathguide/settings/app_settings.dart';

import 'captured_route_store_test.dart' show TestVault;
import 'route_camera_fixture.dart';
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

  test(
    'CF3 wrong floor with verified alternative exit reroutes when a route exists, or reports unmapped when none exists',
    () {
      final floorG = const MallFloor('gf', 'G/F');
      final floor1 = const MallFloor('f1', '1/F');
      final floor2 = const MallFloor('f2', '2/F');
      final floor3 = const MallFloor('f3', '3/F');
      const id = 'mall-cf3-wrong';
      final rec = MallRecording(id: id, name: '跨層測試商場', floor: floorG);
      final start = rec.recordStart(
        name: '地下入口',
        facing: '面向大堂',
        capture: mallCapture(id, 1),
      );
      rec.beginSegment(MallDirection.straight);
      rec.recordApproach(mallCapture(id, 2));
      final toLift = rec.finishSegment(
        name: '升降機大堂',
        capture: mallCapture(id, 3),
      );
      // Primary path: Lift A -> 3/F -> Shop A.
      rec.beginElevator(
        direction: MallDirection.right,
        newLiftName: '升降機 A',
        plannedFloorLabel: '3/F',
      );
      final conn3f = rec.finishElevator(
        actualFloor: floor3,
        exitNodeName: '三樓升降機出口',
        exitFacing: '出𨋢正前',
        exitCapture: mallCapture(id, 4),
        floorMarkers: const ['3/F'],
      );
      rec.beginSegment(MallDirection.straight);
      rec.recordApproach(mallCapture(id, 5));
      final toShopA = rec.finishSegment(
        name: '店 A 門外',
        capture: mallCapture(id, 6),
        door: const MallDoorDetails(name: '店 A', side: MallSide.left),
      );

      // Alternative verified exit on 2/F with a reroute via Lift B -> 3/F -> Shop A.
      rec.switchFloor(floorG);
      rec.continueFrom(toLift.id);
      rec.beginElevator(
        direction: MallDirection.right,
        existingLiftId: conn3f.liftId,
        plannedFloorLabel: '2/F',
      );
      final conn2f = rec.finishElevator(
        actualFloor: floor2,
        exitNodeName: '二樓升降機出口',
        exitFacing: '出𨋢正前',
        exitCapture: mallCapture(id, 7),
        floorMarkers: const ['2/F'],
      );
      rec.beginSegment(MallDirection.left);
      rec.recordApproach(mallCapture(id, 8));
      final corridor2f = rec.finishSegment(
        name: '二樓轉乘升降機大堂',
        capture: mallCapture(id, 9),
      );
      rec.beginElevator(
        direction: MallDirection.straight,
        newLiftName: '升降機 B',
        plannedFloorLabel: '3/F',
      );
      rec.finishElevator(
        actualFloor: floor3,
        exitNodeName: '三樓 B 𨋢出口',
        exitFacing: '出𨋢正前',
        exitCapture: mallCapture(id, 10),
        floorMarkers: const ['3/F'],
      );
      final shopAId = rec.build().search('店 A').single.id;
      rec.beginSegment(MallDirection.right);
      rec.recordApproach(mallCapture(id, 11));
      rec.finishSegment(
        name: '店 A 側門外',
        capture: mallCapture(id, 12),
        door: MallDoorDetails(
          name: '店 A',
          side: MallSide.right,
          existingShopId: shopAId,
        ),
      );

      // Alternative verified exit on 1/F with NO route to Shop A.
      rec.switchFloor(floorG);
      rec.continueFrom(toLift.id);
      rec.beginElevator(
        direction: MallDirection.right,
        existingLiftId: conn3f.liftId,
        plannedFloorLabel: '1/F',
      );
      final conn1f = rec.finishElevator(
        actualFloor: floor1,
        exitNodeName: '一樓升降機出口',
        exitFacing: '出𨋢正前',
        exitCapture: mallCapture(id, 13),
        floorMarkers: const ['1/F'],
      );

      final map = rec.build();
      expect(toShopA.id, isNotEmpty);

      // Helper to board Lift A and start exit verification.
      MallNavigation rideToExitChecking() {
        final nav = MallNavigation(map, startId: start.id, shopId: shopAId);
        nav.observe(
          _obs(nav, 1, 1, matchView: start.viewId, steps: 0),
          now: const Duration(seconds: 1),
        );
        nav.observe(
          _obs(nav, 2, 2, matchView: start.viewId, steps: 0),
          now: const Duration(seconds: 2),
        );
        nav.observe(
          _obs(nav, 3, 4, matchView: toLift.approachViewId, steps: 3),
          now: const Duration(seconds: 4),
        );
        nav.observe(
          _obs(nav, 4, 6, matchView: toLift.endViewId, steps: 6),
          now: const Duration(seconds: 6),
        );
        expect(nav.cue.kind, MallCueKind.enterLift);
        nav.boardLift(now: const Duration(seconds: 8));
        nav.exitLift(now: const Duration(seconds: 12));
        expect(nav.cue.kind, MallCueKind.exitLiftChecking);
        return nav;
      }

      // Case A: User exited on 2/F (verified altExit WITH a route to Shop A).
      final navReroute = rideToExitChecking();
      navReroute.confirmExitFloor(floor2.id, now: const Duration(seconds: 13));
      expect(navReroute.cue.kind, MallCueKind.exitLiftChecking);
      expect(navReroute.cue.direction, isNull);
      expect(navReroute.currentFloorId, floor2.id);
      expect(navReroute.cue.landmark, '二樓升降機出口');

      // One visual exit frame is not enough.
      navReroute.observe(
        _obs(navReroute, 5, 14, matchView: conn2f.exitViewId, steps: 8),
        now: const Duration(seconds: 14),
      );
      expect(navReroute.cue.kind, MallCueKind.exitLiftChecking);

      // Second fresh visual exit frame confirms 2/F exit and reroutes!
      navReroute.observe(
        _obs(navReroute, 6, 15, matchView: conn2f.exitViewId, steps: 8),
        now: const Duration(seconds: 15),
      );
      expect(navReroute.cue.kind, MallCueKind.rerouted);
      expect(navReroute.cue.direction, MallDirection.left);
      expect(navReroute.lastConfirmed?.id, conn2f.toNodeId);
      expect(navReroute.routePlan?.first.id, corridor2f.id);

      // Case B: User exited on 1/F (verified altExit with NO route to Shop A).
      final navUnmapped = rideToExitChecking();
      navUnmapped.confirmExitFloor(floor1.id, now: const Duration(seconds: 13));
      expect(navUnmapped.cue.kind, MallCueKind.exitLiftChecking);
      expect(navUnmapped.currentFloorId, floor1.id);
      navUnmapped.observe(
        _obs(navUnmapped, 5, 14, matchView: conn1f.exitViewId, steps: 8),
        now: const Duration(seconds: 14),
      );
      navUnmapped.observe(
        _obs(navUnmapped, 6, 15, matchView: conn1f.exitViewId, steps: 8),
        now: const Duration(seconds: 15),
      );
      expect(navUnmapped.cue.kind, MallCueKind.unmapped);
      expect(navUnmapped.cue.direction, isNull);
      expect(navUnmapped.lastConfirmed?.id, conn1f.toNodeId);

      // Case C: User reports unknown / unrecorded floor -> immediately lost.
      final navUnknown = rideToExitChecking();
      navUnknown.confirmExitFloor(null, now: const Duration(seconds: 13));
      expect(navUnknown.cue.kind, MallCueKind.lost);
      expect(navUnknown.cue.direction, isNull);
    },
  );

  test(
    'CF3 ambiguous exit view during exitLiftChecking immediately marks lost and clears floor OCR latch',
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
      nav.exitLift(now: const Duration(seconds: 12));

      // First fresh frame latches OCR '3/F' and first exit candidate.
      nav.observe(
        _obs(
          nav,
          5,
          13,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 13),
      );
      expect(nav.cue.kind, MallCueKind.exitLiftChecking);

      // Ambiguous frame (two close views within RouteLocalizer.minGap) -> lost!
      final ambiguousDistances = <String, double>{
        for (final id in nav.referenceIds) id: 25.0,
      };
      ambiguousDistances[f.connector.exitViewId] = 0.1;
      ambiguousDistances[f.shared3f.approachViewId] = 0.15;
      nav.observe(
        MallObservation(
          sequence: 6,
          capturedAt: const Duration(seconds: 14),
          distances: ambiguousDistances,
          walkingSteps: 8,
        ),
        now: const Duration(seconds: 14),
      );
      expect(nav.cue.kind, MallCueKind.lost);
      expect(nav.cue.direction, isNull);

      // Two fresh visual frames WITHOUT OCR must NOT recover (OCR latch cleared).
      nav.observe(
        _obs(nav, 7, 15, matchView: f.connector.exitViewId, steps: 8),
        now: const Duration(seconds: 15),
      );
      nav.observe(
        _obs(nav, 8, 16, matchView: f.connector.exitViewId, steps: 8),
        now: const Duration(seconds: 16),
      );
      expect(nav.cue.kind, MallCueKind.lost);
      expect(nav.lastConfirmed, isNull);

      // Fresh visual frame WITH OCR '3/F' recovers cleanly.
      nav.observe(
        _obs(
          nav,
          9,
          17,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 17),
      );
      expect(nav.lastConfirmed?.id, f.connector.toNodeId);
    },
  );

  test(
    'CF3 timeout (alignmentDelay) during exitLiftChecking transitions to lost and clears pending exit evidence',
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
      nav.exitLift(now: const Duration(seconds: 12));

      // Partial candidate + OCR at 15s.
      nav.observe(
        _obs(
          nav,
          5,
          15,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 15),
      );
      expect(nav.cue.kind, MallCueKind.exitLiftChecking);

      // Reach alignmentDelay (12s after exitLift at 12s -> 24s).
      nav.tick(const Duration(seconds: 24));
      expect(nav.cue.kind, MallCueKind.lost);
      expect(nav.cue.direction, isNull);

      // Stale frame captured before timeout (23s) is rejected.
      nav.observe(
        _obs(
          nav,
          6,
          23,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 24),
      );
      expect(nav.cue.kind, MallCueKind.lost);

      // Single fresh frame after timeout cannot confirm (previous candidate cleared).
      nav.observe(
        _obs(
          nav,
          7,
          25,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 25),
      );
      expect(nav.cue.kind, MallCueKind.lost);
      expect(nav.lastConfirmed, isNull);
    },
  );

  test(
    'CF3 camera pause during exitLiftChecking pauses guidance and rejects stale frames on resume',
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
      nav.exitLift(now: const Duration(seconds: 12));

      // Partial visual + OCR frame before camera interruption.
      nav.observe(
        _obs(
          nav,
          5,
          14,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 14),
      );

      // Camera pauses during exitLiftChecking.
      nav.cameraPaused(now: const Duration(seconds: 15));
      expect(nav.cue.kind, MallCueKind.cameraPaused);
      expect(nav.cue.direction, isNull);

      // Observations while paused are ignored.
      nav.observe(
        _obs(
          nav,
          6,
          16,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 16),
      );
      expect(nav.cue.kind, MallCueKind.cameraPaused);

      // Resume camera -> returns to exitLiftChecking.
      nav.seekPosition(restartCamera: true, now: const Duration(seconds: 18));
      expect(nav.cue.kind, MallCueKind.exitLiftChecking);
      expect(nav.cue.direction, isNull);

      // Stale frame captured before resume (17s) is rejected.
      nav.observe(
        _obs(
          nav,
          1,
          17,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 18),
      );
      expect(nav.cue.kind, MallCueKind.exitLiftChecking);

      // Two fresh visual frames WITHOUT OCR cannot confirm (pre-pause OCR cleared).
      nav.observe(
        _obs(nav, 2, 19, matchView: f.connector.exitViewId, steps: 8),
        now: const Duration(seconds: 19),
      );
      nav.observe(
        _obs(nav, 3, 20, matchView: f.connector.exitViewId, steps: 8),
        now: const Duration(seconds: 20),
      );
      expect(nav.cue.kind, MallCueKind.exitLiftChecking);

      // Fresh frame WITH OCR '3/F' confirms exit.
      nav.observe(
        _obs(
          nav,
          4,
          21,
          matchView: f.connector.exitViewId,
          steps: 8,
          text: ['3/F'],
        ),
        now: const Duration(seconds: 21),
      );
      expect(nav.lastConfirmed?.id, f.connector.toNodeId);
    },
  );

  testWidgets(
    'MallGuidancePage renders lift boarding, exit checking, and wrong-floor dialog controls',
    (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final f = _CrossFloorFixture();
      final (store, saved) = (await tester.runAsync(() async {
        final store = await MallStore.open(root: root, vault: vault);
        return (store, await store.saveRecording(f.recording));
      }))!;

      final grid = File('test/fixtures/route_camera/synthetic-detail-grid.jpg')
          .readAsBytesSync();
      var sequence = 0;
      var compared = 0;
      var activeFeature = 0;
      (int, int)? nextFrame;
      final native = RouteNativeFixture()
        ..changeCapture = (result) {
          final sample = nextFrame;
          if (sample == null) return {'status': 'no_frame'};
          nextFrame = null;
          activeFeature = sample.$1;
          final image = Uint8List.fromList([
            ...grid.take(2),
            255,
            254,
            0,
            3,
            ++sequence,
            ...grid.skip(2),
          ]);
          return {
            ...result,
            'jpeg': image,
            'width': 64,
            'height': 64,
            'byteCount': image.length,
            'sha256': sha256.convert(image).toString(),
            'header': {
              ...result['header'] as Map,
              'sequence': sequence,
              'rawWidth': 64,
              'rawHeight': 64,
              'uprightWidth': 64,
              'uprightHeight': 64,
              'ageMs': 1.0,
              'capturedHostSeconds': 100.0 + sequence - 0.001,
              'nativeNowHostSeconds': 100.0 + sequence,
              'walkingStatus': 'available',
              'walkingSteps': sample.$2,
            },
          };
        };
      native.attach();
      addTearDown(native.detach);

      const vision = MethodChannel('hk.pathguide/route_landmark');
      native.messenger.setMockMethodCallHandler(vision, (call) async {
        if (call.method == 'cancel') return null;
        final args = Map<String, Object?>.from(call.arguments as Map);
        if (call.method == 'analyze') {
          final feature = Uint8List.fromList(
            utf8.encode('feature $activeFeature'),
          );
          return {
            ...args,
            'status': 'ok',
            'feature': feature,
            'featureSha': sha256.convert(feature).toString(),
            'text': const <String>[],
            'ocrRevision': 3,
            'manualFloorConfirmationRequired': true,
          };
        }
        compared++;
        return {
          ...args,
          'status': 'ok',
          'distances': [
            for (final reference in args['references'] as List)
              listEquals(reference as Uint8List, args['query'] as Uint8List)
                  ? 2.0
                  : 20.0,
          ],
        };
      });
      addTearDown(
        () => native.messenger.setMockMethodCallHandler(vision, null),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MallGuidancePage(
            settings: AppSettings.memory(),
            store: store,
            saved: saved,
            startId: f.start.id,
            shopId: f.shopA.id,
            previewBuilder: (_) => const SizedBox(height: 40),
          ),
        ),
      );
      for (var attempt = 0; attempt < 200; attempt++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('暫停導航相機').evaluate().isNotEmpty) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)),
        );
      }
      expect(find.text('暫停導航相機'), findsOneWidget);

      Future<void> feed(int captureIndex, int steps) async {
        final expected = compared + 1;
        nextFrame = (captureIndex, steps);
        await tester.pump(const Duration(milliseconds: 801));
        for (var attempt = 0; attempt < 160 && compared < expected; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(compared, expected);
        await tester.pumpAndSettle();
      }

      // First frame sets walkingStatus -> available (re-seeks); then 2 start frames
      // confirm start, followed by approach and end of lift segment.
      await feed(1, 0);
      await feed(1, 0);
      await feed(1, 0);
      await feed(2, 3);
      await feed(3, 6);

      await tester.ensureVisible(find.text('已入升降機'));
      expect(find.text('已入升降機'), findsOneWidget);
      await tester.tap(find.text('已入升降機'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('已出升降機，核對出口'));
      expect(find.text('已出升降機，核對出口'), findsOneWidget);
      await tester.tap(find.text('已出升降機，核對出口'));
      await tester.pumpAndSettle();

      expect(find.text('確認已到 3/F'), findsOneWidget);
      await tester.ensureVisible(find.text('我喺其他樓層'));
      expect(find.text('我喺其他樓層'), findsOneWidget);

      await tester.tap(find.text('我喺其他樓層'));
      await tester.pumpAndSettle();
      expect(find.text('選擇實際所在樓層'), findsOneWidget);
      expect(find.text('G/F'), findsOneWidget);
      expect(find.text('未錄樓層／唔肯定'), findsOneWidget);

      await tester.tap(find.text('未錄樓層／唔肯定'));
      await tester.pumpAndSettle();
      expect(find.textContaining('暫時未確認你喺邊'), findsOneWidget);
      expect(find.textContaining('null'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
