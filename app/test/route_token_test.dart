import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/feedback/feedback_store.dart';
import 'package:pathguide/mall/mall_recording.dart';
import 'package:pathguide/outdoor_routes/outdoor_route_store.dart';
import 'package:pathguide/route_memory/route_token.dart';
import 'package:pathguide/scene/scene_backend.dart';

void main() {
  test('route and request identifiers keep distinct 128-bit hex values', () {
    final identifiers = [
      for (var i = 0; i < 16; i++) newRouteToken(),
      feedbackId(),
      sceneRequestId(),
      MallRecording.newId(),
      OutdoorRouteStore.newId(),
    ];
    for (final id in identifiers) {
      expect(id, matches(RegExp(r'^[0-9a-f]{32}$')));
    }
    expect(identifiers.toSet(), hasLength(identifiers.length));
  });
}
