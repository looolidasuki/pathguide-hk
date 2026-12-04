import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_map.dart';
import 'package:pathguide/mall/mall_recording.dart';
import 'package:pathguide/mall/mall_store.dart';

import 'captured_route_store_test.dart' show TestVault;
import 'support/mall_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late TestVault vault;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('pathguide-mall-');
    vault = TestVault();
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'a recorded fork survives reopen and serves two doors in one direction',
    () async {
      final fork = MallFork();
      await (await MallStore.open(
        root: root,
        vault: vault,
      )).saveRecording(fork.recording);

      final reopened = await MallStore.open(root: root, vault: vault);
      final entry = (await reopened.list()).single;
      final saved = await reopened.read(entry);
      final map = saved.map;
      final book = map.search('書局').single;
      final glasses = map.search('眼鏡').single;
      expect(saved.media, hasLength(16));
      expect(map.signs.values.single.name, '書店');
      expect(map.route(fork.start.id, book.id)?.map((edge) => edge.id), [
        fork.corridor.id,
        fork.book.id,
      ]);
      expect(map.route(fork.start.id, glasses.id)?.map((edge) => edge.id), [
        fork.corridor.id,
        fork.glasses.id,
      ]);
      expect(map.route(fork.book.id, glasses.id), isNull);
      expect(map.turn(fork.corridor.id, fork.book.id), MallDirection.right);
      expect(book.entrances[fork.book.id], MallSide.right);
    },
  );

  test(
    'a closure is saved, excludes that direction and keeps the shortest detour',
    () async {
      final fork = MallFork(alternateRoute: true);
      final store = await MallStore.open(root: root, vault: vault);
      final saved = await store.saveRecording(fork.recording);
      expect(saved.map.route(fork.start.id, fork.bookShop.id), [
        fork.corridor,
        fork.book,
      ]);
      await store.setPassageStatus(saved, fork.book.id, blocked: true);
      final reopened = await MallStore.open(root: root, vault: vault);
      final map = (await reopened.read((await reopened.list()).single)).map;
      expect(
        map.route(fork.start.id, fork.bookShop.id)?.map((edge) => edge.id),
        [fork.corridor.id, fork.glasses.id, fork.detour!.id],
      );
      expect(map.segments[fork.glasses.id]!.blocked, isFalse);
    },
  );

  test(
    'adding another floor retains the ground route and finds the upstairs name',
    () async {
      final fork = MallFork();
      final store = await MallStore.open(root: root, vault: vault);
      final ground = await store.saveRecording(fork.recording);
      final upper = MallRecording(
        id: fork.map.id,
        name: fork.map.name,
        floor: const MallFloor('one', '一樓'),
        existing: ground,
      );
      final start = upper.recordStart(
        name: '電梯外',
        facing: '向走廊',
        capture: mallCapture(fork.map.id, 21),
      );
      upper.beginSegment(MallDirection.straight);
      upper.recordApproach(mallCapture(fork.map.id, 22));
      final edge = upper.finishSegment(
        name: '一樓書店門外',
        capture: mallCapture(fork.map.id, 23),
        door: const MallDoorDetails(
          name: '書店',
          detail: '舖 102',
          side: MallSide.ahead,
        ),
      );
      final map = (await store.saveRecording(upper)).map;
      final shops = map.search('書店');
      expect(shops.map((shop) => map.floors[shop.floorId]!.label), [
        '地下',
        '一樓',
      ]);
      expect(map.route(fork.start.id, shops.last.id), isNull);
      expect(map.route(start.id, shops.last.id)?.single.id, edge.id);
      expect(map.route(fork.start.id, shops.first.id)?.last.id, fork.book.id);
    },
  );

  test('an interrupted catalog acknowledgement can be retried without another map version', () async {
    final fork = MallFork();
    var interrupted = false;
    final store = await MallStore.open(
      root: root,
      vault: vault,
      checkpoint: (step) async {
        if (step == 'afterCatalogCommit' && !interrupted) {
          interrupted = true;
          throw const FileSystemException('Interrupted acknowledgment');
        }
      },
    );
    final saved = await store.saveRecording(fork.recording);
    expect(interrupted, isTrue);
    final retried = await store.saveRecording(fork.recording);
    expect(retried.version, saved.version);
    expect((await store.list()).single.versions, [saved.version]);
  });

  test('a new entrance reuses the already recorded outgoing corridor only after the companion verifies its turn', () async {
    final f = MallFork();
    final d = f.recording;
    final start = d.recordStart(
      name: '入口二',
      facing: '向走廊',
      capture: mallCapture(f.map.id, 21),
    );
    d.beginSegment(MallDirection.straight);
    d.recordApproach(mallCapture(f.map.id, 22));
    final joined = d.finishSegment(
      name: '',
      capture: mallCapture(f.map.id, 23),
      existingNodeId: f.corridor.toId,
    );
    expect(d.build().route(start.id, f.bookShop.id), isNull);
    expect(
      () => d.verifyConnection(f.corridor.id, MallDirection.straight),
      throwsFormatException,
    );
    d.verifyConnection(f.book.id, MallDirection.left);
    final store = await MallStore.open(root: root, vault: vault);
    await store.saveRecording(d);
    final saved = await store.read((await store.list()).single);
    expect(saved.map.route(start.id, f.bookShop.id)?.map((e) => e.id), [
      joined.id,
      f.book.id,
    ]);
    expect(saved.map.turn(joined.id, f.book.id), MallDirection.left);
    expect(saved.map.turn(f.corridor.id, f.book.id), MallDirection.right);
  });

  test('interrupted recording requires a newly verified position and two captures in the same session', () {
    final f = MallFork();
    final d = f.recording;
    d.beginSegment(MallDirection.straight);
    d.recordApproach(mallCapture(f.map.id, 21));
    expect(
      () => d.finishSegment(
        name: '其他位置',
        capture: mallCapture(f.map.id, 22, session: 'new'),
      ),
      throwsFormatException,
    );
    d.interruptCapture();
    expect(d.hasApproach, isFalse);
    expect(d.incomingId, isNull);
    expect(() => d.beginSegment(MallDirection.straight), throwsFormatException);
    expect(d.build().segments.length, f.map.segments.length);
    d.continueFrom(f.corridor.id);
    d.beginSegment(MallDirection.right);
    d.recordApproach(mallCapture(f.map.id, 23, session: 'new'));
    d.finishSegment(
      name: '新位置',
      capture: mallCapture(f.map.id, 24, session: 'new'),
    );
    expect(d.build().segments.length, f.map.segments.length + 1);
  });

  test('a closure at the eight-version limit is durable and can be reopened or retried', () async {
    final f = MallFork(alternateRoute: true);
    final store = await MallStore.open(root: root, vault: vault);
    var saved = await store.saveRecording(f.recording);
    for (var i = 1; i < 8; i++) {
      final draft = MallRecording(
        id: f.map.id,
        name: f.map.name,
        floor: MallFork.floor,
        existing: saved,
      );
      draft.recordStart(
        name: '位置 $i',
        facing: '向走廊',
        capture: mallCapture(f.map.id, 20 + i),
      );
      saved = await store.saveRecording(draft);
    }
    final oldEntry = (await store.list()).single;
    expect(oldEntry.versions, hasLength(8));
    final closed = await store.setPassageStatus(
      saved,
      f.book.id,
      blocked: true,
    );
    expect(closed.version, 8);
    final retry = await store.setPassageStatus(saved, f.book.id, blocked: true);
    expect(retry.revision, closed.revision);
    final reopened = await MallStore.open(root: root, vault: vault);
    final after = await reopened.read(oldEntry);
    expect(after.map.route(f.start.id, f.bookShop.id)?.last.id, f.detour!.id);
    final open = await reopened.setPassageStatus(
      after,
      f.book.id,
      blocked: false,
    );
    expect(open.map.route(f.start.id, f.bookShop.id)?.last.id, f.book.id);
    expect((await reopened.list()).single.versions, oldEntry.versions);
  });

  test('concurrent closures merge, interrupted acknowledgments recover and extension retains both closures', () async {
    final f = MallFork(alternateRoute: true);
    var interrupt = false;
    final store = await MallStore.open(
      root: root,
      vault: vault,
      checkpoint: (step) async {
        if (step == 'afterCatalogCommit' && interrupt) {
          interrupt = false;
          throw const FileSystemException('Interrupted acknowledgment');
        }
      },
    );
    final base = await store.saveRecording(f.recording);
    interrupt = true;
    final closed = await store.setPassageStatus(base, f.book.id, blocked: true);
    expect(closed.map.segments[f.book.id]!.blocked, isTrue);
    final both = await store.setPassageStatus(
      base,
      f.glasses.id,
      blocked: true,
    );
    expect(both.revision, closed.revision + 1);
    expect(both.map.route(f.start.id, f.bookShop.id), isNull);
    final draft = MallRecording(
      id: f.map.id,
      name: f.map.name,
      floor: MallFork.floor,
      existing: both,
    );
    draft.recordStart(
      name: '增補入口',
      facing: '向走廊',
      capture: mallCapture(f.map.id, 21),
    );
    await store.saveRecording(draft);
    final reopened = await store.read((await store.list()).single);
    expect(reopened.map.segments[f.book.id]!.blocked, isTrue);
    expect(reopened.map.segments[f.glasses.id]!.blocked, isTrue);
    expect(reopened.version, 2);
  });
}
