import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_adaptation_store.dart';
import 'package:pathguide/mall/mall_camera.dart';
import 'package:pathguide/mall/mall_map.dart';
import 'package:pathguide/mall/mall_navigation.dart';
import 'package:pathguide/route_memory/encrypted_route_store.dart';
import 'package:pathguide/route_memory/route_localizer.dart';
import 'package:pathguide/route_memory/route_platform_profile.dart';

import 'support/mall_fixture.dart';

class _MemoryVault implements RouteKeyVault {
  List<int>? _bytes;

  @override
  Future<List<int>?> read() async => _bytes;

  @override
  Future<void> write(List<int> bytes) async {
    _bytes = List<int>.from(bytes);
  }
}

Uint8List _vec(int tag) => Uint8List.fromList([tag, tag + 1, tag + 2, tag + 3]);

void main() {
  late Directory tempDir;
  late _MemoryVault vault;
  late MallAdaptationStore store;

  setUp(() async {
    RoutePlatform.debugAndroid = true;
    tempDir = Directory.systemTemp.createTempSync('mall_adapt_test_');
    vault = _MemoryVault();
    store = await MallAdaptationStore.open(root: tempDir, vault: vault);
  });

  tearDown(() {
    RoutePlatform.debugAndroid = null;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('encrypts snapshot on disk and round-trips views and step medians', () async {
    final session = <String>{};
    await store.recordConfirmation(
      mallId: 'mall_1',
      viewId: 'view_a',
      feature: _vec(10),
      distance: 0.22,
      completedSegmentId: 'seg_1',
      segmentSteps: 18,
      sessionAdmittedViews: session,
    );

    final encFile = File('${tempDir.path}${Platform.pathSeparator}mall_1.enc');
    expect(encFile.existsSync(), isTrue);
    final rawText = String.fromCharCodes(encFile.readAsBytesSync());
    expect(rawText.contains('view_a'), isFalse);
    expect(rawText.contains('seg_1'), isFalse);

    final reloaded = await MallAdaptationStore.open(root: tempDir, vault: vault);
    final snap = await reloaded.load('mall_1');
    expect(snap.extraViews['view_a']?.length, 1);
    expect(snap.extraViews['view_a']!.single, _vec(10));
    expect(snap.medianSteps('seg_1'), 18);

    final merged = snap.mergeWithBase({'view_a': _vec(0), 'view_b': _vec(1)});
    expect(merged['view_a'], [_vec(0), _vec(10)]);
    expect(merged['view_b'], [_vec(1)]);
  });

  test('enforces admission gate, per-session dedupe, and FIFO cap while keeping base', () async {
    final base = {'v1': _vec(0)};

    // Too far (> maxDistance 0.30) -> rejected
    final s1 = await store.recordConfirmation(
      mallId: 'mall_gate',
      viewId: 'v1',
      feature: _vec(1),
      distance: 0.31,
      sessionAdmittedViews: <String>{},
    );
    expect(s1.extraViews, isEmpty);

    // Near-duplicate (< minGap * 0.5 = 0.045) -> rejected
    final s2 = await store.recordConfirmation(
      mallId: 'mall_gate',
      viewId: 'v1',
      feature: _vec(2),
      distance: 0.02,
      sessionAdmittedViews: <String>{},
    );
    expect(s2.extraViews, isEmpty);

    // Same session admitted once; second call in same session ignored
    final sameSession = <String>{};
    await store.recordConfirmation(
      mallId: 'mall_gate',
      viewId: 'v1',
      feature: _vec(11),
      distance: 0.20,
      sessionAdmittedViews: sameSession,
    );
    final afterDup = await store.recordConfirmation(
      mallId: 'mall_gate',
      viewId: 'v1',
      feature: _vec(12),
      distance: 0.21,
      sessionAdmittedViews: sameSession,
    );
    expect(afterDup.extraViews['v1'], [_vec(11)]);

    // Fill 3 more distinct sessions -> FIFO evicts v11, keeps [13, 14, 15]
    for (final tag in [13, 14, 15]) {
      await store.recordConfirmation(
        mallId: 'mall_gate',
        viewId: 'v1',
        feature: _vec(tag),
        distance: 0.20,
        sessionAdmittedViews: <String>{},
      );
    }
    final finalSnap = await store.load('mall_gate');
    expect(finalSnap.extraViews['v1'], [_vec(13), _vec(14), _vec(15)]);
    expect(
      finalSnap.mergeWithBase(base)['v1'],
      [_vec(0), _vec(13), _vec(14), _vec(15)],
    );
  });

  test('ignores cached adaptations when platform feature revision changes', () async {
    await store.recordConfirmation(
      mallId: 'mall_rev',
      viewId: 'v1',
      feature: _vec(20),
      distance: 0.20,
      sessionAdmittedViews: <String>{},
    );
    expect((await store.load('mall_rev')).extraViews['v1'], isNotEmpty);

    // Switch to iOS Vision profile
    RoutePlatform.debugAndroid = false;
    expect(RouteLocalizer.featureRevision, 'vision-featureprint-v1');
    final iosSnap = await store.load('mall_rev');
    expect(iosSnap.extraViews, isEmpty);
    expect(iosSnap.segmentSteps, isEmpty);
  });

  test('records valid segment steps, caps at 10 samples, computes median, and clears', () async {
    // Invalid step counts ignored
    for (final bad in [0, -5, 2001]) {
      await store.recordConfirmation(
        mallId: 'mall_steps',
        viewId: 'v1',
        feature: _vec(1),
        distance: 0.99,
        completedSegmentId: 'seg_x',
        segmentSteps: bad,
        sessionAdmittedViews: <String>{},
      );
    }
    expect((await store.load('mall_steps')).medianSteps('seg_x'), isNull);

    // Record 12 samples [1..12]; FIFO retains [3..12] -> median = (7 + 8) ~/ 2 = 7
    for (var s = 1; s <= 12; s++) {
      await store.recordConfirmation(
        mallId: 'mall_steps',
        viewId: 'v1',
        feature: _vec(1),
        distance: 0.99,
        completedSegmentId: 'seg_x',
        segmentSteps: s,
        sessionAdmittedViews: <String>{},
      );
    }
    final snap = await store.load('mall_steps');
    expect(snap.segmentSteps['seg_x'], [3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
    expect(snap.medianSteps('seg_x'), 7);

    await store.clear('mall_steps');
    final cleared = await store.load('mall_steps');
    expect(cleared.segmentSteps, isEmpty);
    expect(cleared.extraViews, isEmpty);
  });

  test('MallNavigation.lastConfirmation fires only on verified matches with step deltas', () {
    final f = MallFork(alternateRoute: true);
    final nav = MallNavigation(f.map, startId: f.start.id, shopId: f.bookShop.id);
    var seq = 0;
    var t = Duration.zero;

    void observe(String? view, int steps, {String? competes, double bestDist = 0.18}) {
      t += const Duration(seconds: 1);
      nav.observe(
        MallObservation(
          sequence: ++seq,
          capturedAt: t,
          walkingSteps: steps,
          distances: {
            for (final id in nav.referenceIds)
              id: id == view
                  ? bestDist
                  : id == competes
                  ? bestDist + 0.02
                  : 0.90,
          },
        ),
        now: t,
      );
    }

    // First anchor frame is not yet confirmed
    observe(f.start.viewId, 0);
    expect(nav.lastConfirmation, isNull);

    // Second anchor frame confirms start (no completed segment yet)
    observe(f.start.viewId, 0, bestDist: 0.16);
    expect(nav.lastConfirmation, isNotNull);
    expect(nav.lastConfirmation!.viewId, f.start.viewId);
    expect(nav.lastConfirmation!.distance, 0.16);
    expect(nav.lastConfirmation!.completedSegmentId, isNull);
    expect(nav.lastConfirmation!.segmentSteps, isNull);

    // Approach view emits confirmation without completed segment
    observe(f.corridor.approachViewId, 4, bestDist: 0.21);
    expect(nav.lastConfirmation?.viewId, f.corridor.approachViewId);
    expect(nav.lastConfirmation?.distance, 0.21);
    expect(nav.lastConfirmation?.completedSegmentId, isNull);

    // Segment end completes corridor with delta steps = 10 - 0 = 10
    observe(f.corridor.endViewId, 10, bestDist: 0.19);
    expect(nav.lastConfirmation?.viewId, f.corridor.endViewId);
    expect(nav.lastConfirmation?.completedSegmentId, f.corridor.id);
    expect(nav.lastConfirmation?.segmentSteps, 10);

    // Ambiguous frame triggers lost -> lastConfirmation must be null
    observe(f.book.approachViewId, 12, competes: f.glasses.approachViewId);
    expect(nav.cue.kind, MallCueKind.lost);
    expect(nav.lastConfirmation, isNull);
  });

  test('MallCamera.compareMultiViewTemplates chunks >64 templates and reduces per-view min', () async {
    final refs = <String, List<Uint8List>>{
      for (var v = 0; v < 25; v++)
        'v$v': [
          for (var k = 0; k < 4; k++) Uint8List.fromList([v, k]),
        ],
    };
    final batchSizes = <int>[];
    final result = await MallCamera.compareMultiViewTemplates(
      _vec(99),
      refs,
      (query, batch) async {
        batchSizes.add(batch.length);
        return [
          for (final item in batch)
            // Encode distance so template k=2 of view v is strictly closest.
            item[0] * 0.01 + (item[1] == 2 ? 0.001 : 0.5),
        ];
      },
    );

    expect(batchSizes, [64, 36]);
    expect(result.length, 25);
    expect(result['v0'], closeTo(0.001, 1e-6));
    expect(result['v12'], closeTo(0.121, 1e-6));
    expect(result['v24'], closeTo(0.241, 1e-6));
  });

  test('MallMap.planRoute uses weighted Dijkstra when learned step weights are provided', () {
    final map = MallMap(
      id: 'dijkstra_mall',
      name: 'Test Mall',
      floors: const [MallFloor('f1', 'G/F')],
      nodes: const [
        MallNode('n0', 'f1', 'Start'),
        MallNode('n1', 'f1', 'Mid'),
        MallNode('n2', 'f1', 'Shop'),
      ],
      starts: const [MallStart('st', 'n0', 'Forward', 'v_st')],
      segments: const [
        MallSegment('s_long', 'n0', 'n2', 'v_la', 'v_le'),
        MallSegment('s_a', 'n0', 'n1', 'v_aa', 'v_ae'),
        MallSegment('s_b', 'n1', 'n2', 'v_ba', 'v_be'),
      ],
      turns: const {
        (incomingId: 'st', outgoingId: 's_long'): MallDirection.straight,
        (incomingId: 'st', outgoingId: 's_a'): MallDirection.right,
        (incomingId: 's_a', outgoingId: 's_b'): MallDirection.left,
      },
      shops: [
        MallShop('shop1', 'f1', 'Book', '', const [], const {
          's_long': MallSide.ahead,
          's_b': MallSide.right,
        }),
      ],
      signs: const [],
    );

    // Unweighted BFS prefers 1-hop s_long
    final bfs = map.planRoute('st', 'shop1')!;
    expect(bfs.map((s) => s.id).toList(), ['s_long']);

    // Weighted Dijkstra prefers 2-hop s_a(10) + s_b(12) = 22 over s_long(80)
    final weighted = map.planRoute(
      'st',
      'shop1',
      segmentStepWeights: const {'s_long': 80, 's_a': 10, 's_b': 12},
    )!;
    expect(weighted.map((s) => s.id).toList(), ['s_a', 's_b']);

    // MallNavigation.updateSegmentWeights replans cleanly without resetting anchor
    final nav = MallNavigation(map, startId: 'st', shopId: 'shop1');
    expect(nav.routePlan?.map((s) => s.id).toList(), ['s_long']);
    nav.updateSegmentWeights(const {'s_long': 80, 's_a': 10, 's_b': 12});
    expect(nav.routePlan?.map((s) => s.id).toList(), ['s_a', 's_b']);
    expect(nav.cue.kind, MallCueKind.seeking);
  });
}
