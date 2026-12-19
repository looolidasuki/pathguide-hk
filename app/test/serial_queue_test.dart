import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/serial_queue.dart';

void main() {
  test('a failed operation releases only its own queue in order', () async {
    final queue = SerialQueue();
    final release = Completer<void>();
    final started = <int>[];
    final first = queue.run<int>(() async {
      started.add(1);
      await release.future;
      throw StateError('failed');
    });
    final failure = expectLater(first, throwsStateError);
    final second = queue.run(() async {
      started.add(2);
      return 42;
    });
    await SerialQueue().run(() async => started.add(3));
    expect(started, [1, 3]);
    release.complete();
    await failure;
    expect(await second, 42);
    expect(started, [1, 3, 2]);
  });
}
