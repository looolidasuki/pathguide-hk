import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pathguide/mall/mall_map.dart';
import 'package:pathguide/mall/mall_recording.dart';
import 'package:pathguide/route_memory/route_landmark_client.dart';
import 'package:pathguide/route_memory/route_observation_source.dart';

MallCapture mallCapture(
  String mapId,
  int sequence, {
  String session = 'mall-test',
}) {
  final original = File('test/fixtures/route_camera/synthetic-detail-grid.jpg')
      .readAsBytesSync();
  // A JPEG comment gives each synthetic capture its own file identity.
  final image = Uint8List.fromList([
    ...original.take(2),
    255,
    254,
    0,
    3,
    sequence,
    ...original.skip(2),
  ]);
  return MallCapture(
    RouteKeyframe(image, 64, 64, {
      'routeId': mapId,
      'routeVersion': 1,
      'session': session,
      'generation': 1,
      'sequence': sequence,
      'source': 'avfoundation-back-wide',
      'profile': 'route-camera-engineering-v1',
      'clockMapping': 'coremedia-host',
      'walkingValidated': false,
      'mirrored': false,
      'rotationDegrees': 90,
      'clockEpoch': session,
      'captureClockId': 'avcapture-session-$session',
      'capturedHostSeconds': sequence.toDouble(),
    }),
    LandmarkAnalysis(
      sha256.convert(image).toString(),
      utf8.encode('feature $sequence'),
      ['OCR $sequence'],
    ),
  );
}

class MallFork {
  MallFork({bool alternateRoute = false}) {
    start = recording.recordStart(
      name: '萬寧',
      facing: '向 KFC',
      capture: mallCapture(id, 1),
    );
    recording.beginSegment(MallDirection.straight);
    recording.recordApproach(mallCapture(id, 2));
    corridor = recording.finishSegment(
      name: 'KFC 分叉',
      capture: mallCapture(id, 3),
    );
    final sign = recording.recordSign(mallCapture(id, 4));
    recording.beginSegment(MallDirection.right);
    recording.recordApproach(mallCapture(id, 5));
    book = recording.finishSegment(
      name: '書店門外',
      capture: mallCapture(id, 6),
      door: const MallDoorDetails(
        name: '書店',
        aliases: ['書局'],
        side: MallSide.right,
      ),
    );
    recording.continueFrom(corridor.id);
    recording.beginSegment(MallDirection.straight);
    recording.recordApproach(mallCapture(id, 7));
    glasses = recording.finishSegment(
      name: '眼鏡舖走廊',
      capture: mallCapture(id, 8),
      door: const MallDoorDetails(name: '眼鏡舖', side: MallSide.left),
    );
    if (alternateRoute) {
      final originalBook = recording.floorShops.singleWhere(
        (shop) => shop.name == '書店',
      );
      recording.beginSegment(MallDirection.left);
      recording.recordApproach(mallCapture(id, 9));
      detour = recording.finishSegment(
        name: '',
        existingNodeId: book.toId,
        capture: mallCapture(id, 10),
        door: MallDoorDetails(
          name: originalBook.name,
          aliases: originalBook.aliases,
          side: MallSide.left,
          existingShopId: originalBook.id,
        ),
      );
    }
    recording.reviewSign(sign.id, sign.suggestion == 'OCR 4' ? '書店' : null);
    map = recording.build();
  }

  static const id = 'mall';
  static const floor = MallFloor('g', '地下');
  final recording = MallRecording(id: id, name: '測試商場', floor: floor);
  late final MallStart start;
  late final MallSegment corridor, book, glasses;
  MallSegment? detour;
  late final MallMap map;
  MallShop get bookShop => map.search('書局').single;
}
