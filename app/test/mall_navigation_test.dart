import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_navigation.dart';
import 'package:pathguide/mall/mall_map.dart';

import 'support/mall_fixture.dart';

class Replay {
  Replay(this.fork, {String? start, String? shop, MallMap? map})
    : navigation = MallNavigation(
        map ?? fork.map,
        startId: start ?? fork.start.id,
        shopId: shop ?? fork.bookShop.id,
      );

  final MallFork fork;
  final MallNavigation navigation;
  int _sequence = 0;
  Duration now = Duration.zero;

  void see(
    String? view,
    int? steps, {
    String? competesWith,
    Duration age = Duration.zero,
    int? sequence,
    double? stationarySample,
    bool aligned = false,
    List<String> text = const [],
  }) {
    now += const Duration(seconds: 1);
    navigation.observe(
      MallObservation(
        sequence: sequence ?? ++_sequence,
        capturedAt: now - age,
        walkingSteps: steps,
        stationarySample: stationarySample,
        alignedEntranceView: aligned ? view : null,
        text: text,
        distances: {
          for (final reference in navigation.referenceIds)
            reference: reference == view
                ? 2
                : reference == competesWith
                ? 3
                : 20,
        },
      ),
      now: now,
    );
  }

  void toFork() {
    see(fork.start.viewId, 0);
    see(fork.start.viewId, 0);
    see(fork.corridor.approachViewId, 3);
    expect(navigation.cue.kind, MallCueKind.prepareTurn);
    expect(navigation.cue.direction, MallDirection.right);
    see(fork.corridor.endViewId, 6);
    expect(navigation.cue.kind, MallCueKind.turn);
    expect(navigation.cue.direction, MallDirection.right);
  }
}

void main() {
  test(
    'retry after a fork times out without repeating the old turn and recovers',
    () {
      final f = MallFork();
      final r = Replay(f)..toFork();
      r.navigation.seekPosition(now: r.now, restartCamera: true);
      for (var i = 1; i <= 30; i++) {
        r.see(null, 6);
        expect(
          r.navigation.cue.kind,
          i < 12 ? MallCueKind.seeking : MallCueKind.lost,
        );
        expect(r.navigation.cue.direction, isNull);
        expect(r.navigation.cue.landmark, 'KFC 分叉');
      }
      r.see(f.corridor.endViewId, 6);
      expect(r.navigation.cue.kind, MallCueKind.lost);
      r.see(f.corridor.endViewId, 6);
      expect(r.navigation.cue.kind, MallCueKind.turn);
      expect(r.navigation.cue.direction, MallDirection.right);
    },
  );

  test(
    'unconfirmed start offers help once per search and still needs two matches',
    () {
      final fork = MallFork();
      final r = Replay(fork);
      r.navigation.seekPosition(now: r.now);
      for (var i = 0; i < 30; i++) {
        r.see(null, 0);
        expect(
          r.navigation.cue.kind,
          i < 11 ? MallCueKind.seeking : MallCueKind.alignmentHelp,
        );
      }
      expect(r.navigation.lastConfirmed, isNull);
      r.navigation.seekPosition(now: r.now);
      r.see(fork.start.viewId, 0);
      expect(r.navigation.cue.kind, MallCueKind.seeking);
      r.see(fork.start.viewId, 0);
      expect(r.navigation.cue.kind, MallCueKind.located);
    },
  );

  test('recovering a straight start announces confirmation without inventing a turn', () {
    final f = MallFork();
    final r = Replay(f);
    r.see(f.start.viewId, 0);
    r.see(f.start.viewId, 0);
    r.now += const Duration(seconds: 7);
    r.navigation.tick(r.now);
    expect(r.navigation.cue.kind, MallCueKind.lost);
    r.see(f.start.viewId, 0);
    expect(r.navigation.cue.kind, MallCueKind.lost);
    r.see(f.start.viewId, 0);
    expect(r.navigation.cue.kind, MallCueKind.recovered);
    expect(r.navigation.cue.landmark, '萬寧');
    expect(r.navigation.cue.direction, isNull);
  });
  test(
    'looking into a branch preserves position, but walking in can reroute',
    () {
      final fork = MallFork(alternateRoute: true);
      final replay = Replay(fork)..toFork();
      final navigation = replay.navigation;
      replay.see(fork.glasses.approachViewId, 6);
      replay.see(fork.glasses.endViewId, 6);
      replay.see(fork.glasses.endViewId, 10);
      expect(navigation.lastConfirmed?.name, 'KFC 分叉');
      replay.see(fork.glasses.approachViewId, 10);
      replay.see(fork.glasses.endViewId, 13);
      expect(navigation.lastConfirmed?.name, '眼鏡舖走廊');
      expect(navigation.cue.kind, MallCueKind.rerouted);
      expect(navigation.cue.direction, MallDirection.left);
      expect(navigation.plan?.map((edge) => edge.id), [fork.detour!.id]);
    },
  );

  test('an unconnected branch pauses with the confirmed branch position', () {
    final fork = MallFork();
    final replay = Replay(fork)..toFork();
    replay.see(fork.glasses.approachViewId, 8);
    replay.see(fork.glasses.endViewId, 11);
    expect(replay.navigation.cue.kind, MallCueKind.unmapped);
    expect(replay.navigation.cue.landmark, '眼鏡舖走廊');
    expect(replay.navigation.cue.direction, isNull);
    expect(replay.navigation.plan, isNull);
  });

  test('step counts and ambiguous competing corridors cannot advance', () {
    final fork = MallFork();
    final replay = Replay(fork)..toFork();
    replay.see(null, 9);
    replay.see(
      fork.glasses.approachViewId,
      12,
      competesWith: fork.book.approachViewId,
    );
    replay.see(fork.glasses.endViewId, 15);
    expect(replay.navigation.lastConfirmed?.name, 'KFC 分叉');
    expect(replay.navigation.cue.kind, isNot(MallCueKind.unmapped));
  });

  test(
    'a closure clears the old turn and replans after refreshing position',
    () {
      final fork = MallFork(alternateRoute: true);
      final replay = Replay(fork)..toFork();
      final nav = replay.navigation;
      nav.blockPassage(fork.book.id);
      expect(nav.cue.kind, MallCueKind.passageClosed);
      expect(nav.cue.direction, isNull);
      expect(nav.plan?.map((edge) => edge.id), [
        fork.glasses.id,
        fork.detour!.id,
      ]);
      replay.see(fork.book.approachViewId, 8);
      replay.see(fork.book.endViewId, 11);
      expect(nav.lastConfirmed?.name, 'KFC 分叉');
      expect(nav.cue.kind, MallCueKind.passageClosed);
      replay.see(fork.corridor.endViewId, 11);
      replay.see(fork.corridor.endViewId, 11);
      replay.see(fork.glasses.approachViewId, 14);
      expect(nav.cue.kind, MallCueKind.prepareTurn);
      expect(nav.cue.direction, MallDirection.left);
    },
  );

  test('a turn expires even while no camera observations arrive', () {
    final fork = MallFork();
    final replay = Replay(fork)..toFork();
    replay.now += const Duration(seconds: 6);
    replay.navigation.tick(replay.now);
    expect(replay.navigation.cue.kind, MallCueKind.lost);
    expect(replay.navigation.cue.direction, isNull);
    expect(replay.navigation.lastConfirmed?.name, 'KFC 分叉');
    replay.see(fork.corridor.endViewId, 6, age: const Duration(seconds: 3));
    replay.see(fork.corridor.endViewId, 6, sequence: 4);
    expect(replay.navigation.cue.kind, MallCueKind.lost);
  });

  test(
    'repeated approach views and more steps cannot keep a preview fresh',
    () {
      final fork = MallFork();
      final replay = Replay(fork);
      replay.see(fork.start.viewId, 0);
      replay.see(fork.start.viewId, 0);
      replay.see(fork.corridor.approachViewId, 3);
      expect(replay.navigation.cue.kind, MallCueKind.prepareTurn);
      for (var step = 4; step < 15; step++) {
        replay.see(fork.corridor.approachViewId, step);
      }
      expect(replay.navigation.cue.kind, MallCueKind.lost);
      expect(replay.navigation.lastConfirmed?.name, '萬寧');
    },
  );

  test(
    'the distant sign does not arrive; walking to the verified door does',
    () {
      final fork = MallFork();
      final replay = Replay(fork)..toFork();
      final nav = replay.navigation;
      final sign = fork.map.signs.values.single;
      expect(sign.shopId, fork.bookShop.id);
      expect(nav.referenceIds, contains(sign.viewId));
      replay.see(sign.viewId, 6);
      replay.see(fork.book.endViewId, 8);
      replay.see(fork.book.endViewId, 10);
      expect(nav.lastConfirmed?.name, 'KFC 分叉');
      expect(nav.cue.kind, isNot(MallCueKind.arrived));

      replay.see(fork.book.approachViewId, 11);
      replay.see(fork.book.endViewId, 14, stationarySample: 8, aligned: true);
      expect(nav.cue.kind, isNot(MallCueKind.arrived));
      replay.see(fork.book.endViewId, 14, stationarySample: 9, aligned: true);
      expect(nav.cue.kind, MallCueKind.arrived);
      expect(nav.cue.side, MallSide.right);
      nav.recheckEntrance(replay.now);
      expect(nav.cue.kind, MallCueKind.checkingEntrance);
      replay.see(fork.book.endViewId, 14, sequence: 4);
      expect(nav.cue.kind, MallCueKind.checkingEntrance);
      replay.see(fork.book.endViewId, 14, stationarySample: 11, aligned: true);
      expect(nav.cue.kind, MallCueKind.checkingEntrance);
      replay.see(fork.book.endViewId, 14, stationarySample: 12, aligned: true);
      expect(nav.cue.kind, MallCueKind.arrived);
      nav.end();
      expect(nav.cue.kind, MallCueKind.ended);
    },
  );

  test('expiry discards approach and steps before any new direction', () {
    final fork = MallFork();
    final r = Replay(fork);
    r.see(fork.start.viewId, 0);
    r.see(fork.start.viewId, 0);
    r.see(fork.corridor.approachViewId, 3);
    expect(r.navigation.cue.kind, MallCueKind.prepareTurn);
    r.now += const Duration(seconds: 6);
    r.navigation.tick(r.now);
    r.see(fork.corridor.endViewId, 6);
    expect(r.navigation.cue.kind, MallCueKind.lost);
    r.now += const Duration(minutes: 2);
    r.see(fork.corridor.approachViewId, 70);
    expect(r.navigation.cue.direction, isNull);
    r.see(fork.corridor.endViewId, 74);
    expect(r.navigation.lastConfirmed?.id, fork.corridor.toId);
    expect(r.navigation.cue.direction, MallDirection.right);
  });

  test('a recorded junction can start a trip, announce straight and recover a different branch', () {
    final f = MallFork(alternateRoute: true);
    final r = Replay(
      f,
      start: f.corridor.id,
      shop: f.map.search('眼鏡').single.id,
    );
    r.see(f.corridor.endViewId, 0);
    r.see(f.corridor.endViewId, 0);
    expect(r.navigation.cue.direction, MallDirection.straight);
    final other = Replay(f)..toFork();
    other.navigation.seekPosition(now: other.now);
    other.see(f.glasses.endViewId, 10);
    expect(other.navigation.cue.kind, MallCueKind.seeking);
    other.see(f.glasses.approachViewId, 11);
    other.see(f.glasses.endViewId, 15);
    expect(other.navigation.cue.kind, MallCueKind.rerouted);
    expect(other.navigation.cue.direction, MallDirection.left);
  });

  test(
    'passing, old motion, wrong facing and missing data cannot confirm a door',
    () {
      final f = MallFork();
      final r = Replay(f)..toFork();
      r.see(f.book.approachViewId, 8);
      r.see(f.book.endViewId, 12, stationarySample: 1, aligned: true);
      r.see(f.book.endViewId, 13, stationarySample: 2, aligned: true);
      expect(r.navigation.cue.side, isNull);
      r.see(f.book.endViewId, 13, stationarySample: 2, aligned: true);
      expect(r.navigation.cue.side, isNull);
      r.see(f.book.endViewId, 13, stationarySample: 3);
      expect(r.navigation.cue.side, isNull);
      r.see(f.book.endViewId, 13, aligned: true);
      expect(r.navigation.cue.side, isNull);
      r.navigation.seekPosition(now: r.now);
      r.see(f.book.approachViewId, 14);
      r.see(f.book.endViewId, 17, stationarySample: 8, aligned: true);
      r.see(f.book.endViewId, 17, stationarySample: 9, aligned: true);
      expect(r.navigation.cue.side, MallSide.right);
      r.navigation.recheckEntrance(r.now);
      r.see(f.book.endViewId, null);
      expect(r.navigation.cue.side, isNull);
      r.navigation.cameraPaused();
      r.see(f.book.endViewId, 17, stationarySample: 11, aligned: true);
      expect(r.navigation.cue.kind, MallCueKind.cameraPaused);
      r.navigation.seekPosition(restartCamera: true, now: r.now);
      r.see(f.book.endViewId, 0, stationarySample: 12, aligned: true);
      expect(r.navigation.cue.side, isNull);
      r.see(f.book.endViewId, 0, stationarySample: 13, aligned: true);
      expect(r.navigation.cue.kind, MallCueKind.arrived);
    },
  );

  test(
    'waiting at the continuously observed door can outlast the step updates',
    () {
      final f = MallFork();
      final r = Replay(f)..toFork();
      r.see(f.book.approachViewId, 8);
      r.see(f.book.endViewId, 12);
      for (var i = 0; i < 10; i++) {
        r.see(f.book.endViewId, null);
        expect(r.navigation.cue.side, isNull);
      }
      r.see(f.book.endViewId, null, stationarySample: 22, aligned: true);
      r.see(f.book.endViewId, null, stationarySample: 23, aligned: true);
      expect(r.navigation.cue.kind, MallCueKind.arrived);
    },
  );

  test('two reviewed signs in recorded order can identify an approach, only a new end scene locates the junction', () {
    final f = MallFork();
    final d = f.recording;
    final start = d.recordStart(
      name: '另一入口',
      facing: '向走廊',
      capture: mallCapture(f.map.id, 21),
    );
    d.beginSegment(MallDirection.straight);
    final a = d.recordSign(mallCapture(f.map.id, 22));
    final b = d.recordSign(mallCapture(f.map.id, 23));
    d.recordApproach(mallCapture(f.map.id, 24));
    final joined = d.finishSegment(
      name: '',
      existingNodeId: f.corridor.toId,
      capture: mallCapture(f.map.id, 25),
    );
    d.verifyConnection(f.book.id, MallDirection.right);
    d.reviewSign(b.id, '第二間');
    d.reviewSign(a.id, '第一間');
    final map = MallMap.fromMap(f.map.id, f.map.name, d.build().toMap());
    final signs = map.signs;
    Replay startTrip() {
      final r = Replay(f, start: start.id, map: map);
      r.see(start.viewId, 0);
      r.see(start.viewId, 0);
      return r;
    }

    final r = startTrip();
    r.see(null, 2, text: ['第一間']);
    expect(r.navigation.visibleSign, '第一間');
    r.see(signs[b.id]!.viewId, 5);
    expect(r.navigation.lastConfirmed?.id, start.nodeId);
    expect(r.navigation.cue.direction, isNull);
    r.see(joined.endViewId, 8);
    expect(r.navigation.cue.direction, MallDirection.right);
    final reversed = startTrip();
    reversed.see(signs[b.id]!.viewId, 2);
    reversed.see(signs[a.id]!.viewId, 5);
    reversed.see(joined.endViewId, 8);
    expect(reversed.navigation.lastConfirmed?.id, start.nodeId);
    final stationary = startTrip();
    stationary.see(signs[a.id]!.viewId, 0);
    stationary.see(signs[b.id]!.viewId, 0);
    stationary.see(joined.endViewId, 4);
    expect(stationary.navigation.lastConfirmed?.id, start.nodeId);
  });

  test(
    'graph-prior scoping ignores distant lookalikes while preserving fork and off-route ambiguity',
    () {
      final f = MallFork(alternateRoute: true);
      final r = Replay(f);
      // Confirm start anchor at entrance A.
      r.see(f.start.viewId, 0);
      r.see(f.start.viewId, 0);
      expect(r.navigation.cue.kind, MallCueKind.located);

      // 1) True graph-adjacent approach is #1 (2.0) and clears minGap against
      //    all adjacent views (start/corridor), while a distant non-adjacent
      //    wing view (glasses.endViewId) sits within minGap behind it (3.0).
      //    Graph-prior scoping must accept corridor.approachViewId -> prepareTurn.
      r.see(
        f.corridor.approachViewId,
        4,
        competesWith: f.glasses.endViewId,
      );
      expect(r.navigation.cue.kind, MallCueKind.prepareTurn);
      expect(r.navigation.cue.direction, MallDirection.right);

      // Advance to the KFC fork where both book and glasses branches are adjacent.
      r.see(f.corridor.endViewId, 8);
      expect(r.navigation.cue.kind, MallCueKind.turn);

      // 2) Fork ambiguity: two graph-adjacent outgoing branches within minGap
      //    must STILL trigger lost.
      r.see(
        f.book.approachViewId,
        10,
        competesWith: f.glasses.approachViewId,
      );
      expect(r.navigation.cue.kind, MallCueKind.lost);

      // 3) Re-anchor at start, then present a distant non-adjacent view that is
      //    STRICTLY closer than the graph-adjacent view -> must trigger lost.
      final r2 = Replay(f);
      r2.see(f.start.viewId, 0);
      r2.see(f.start.viewId, 0);
      expect(r2.navigation.cue.kind, MallCueKind.located);
      r2.see(
        f.glasses.endViewId,
        4,
        competesWith: f.corridor.approachViewId,
      );
      expect(r2.navigation.cue.kind, MallCueKind.lost);
    },
  );
}
