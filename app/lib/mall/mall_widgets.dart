import 'package:flutter/material.dart';

import '../route_memory/route_camera_preview.dart';
import '../route_memory/route_observation_source.dart';
import '../settings/app_settings.dart';
import 'mall_map.dart';

String mallText(AppSettings settings, String zh, String en) =>
    settings.language == AppLanguage.english ? en : zh;

String mallStartLabel(AppSettings settings, MallMap map, String approachId) {
  final node = map.anchorNode(approachId)!;
  final start = map.starts[approachId];
  final connector = map.connectors[approachId];
  final from = map.nodes[map.segments[approachId]?.fromId]?.name;
  final facing =
      start?.facing ??
      (connector != null
          ? '${map.lifts[connector.liftId]!.name} · ${connector.exitFacing}'
          : mallText(
              settings,
              '由 $from 行近嘅面向',
              'Facing as you approach from $from',
            ));
  return '${map.floors[node.floorId]!.label} · ${node.name} · $facing';
}

String mallDirection(AppSettings settings, MallDirection direction) =>
    switch (direction) {
      MallDirection.left => mallText(settings, '左轉', 'turn left'),
      MallDirection.right => mallText(settings, '右轉', 'turn right'),
      MallDirection.straight => mallText(settings, '直行', 'go straight'),
    };

String mallSide(AppSettings settings, MallSide side) => switch (side) {
  MallSide.left => mallText(settings, '左邊', 'on your left'),
  MallSide.right => mallText(settings, '右邊', 'on your right'),
  MallSide.ahead => mallText(settings, '正前方', 'straight ahead'),
};

String? mallCameraStatus(AppSettings settings, RouteCaptureStatus status) {
  String t(String zh, String en) => mallText(settings, zh, en);
  return switch (status) {
    RouteCaptureStatus.starting => t('開啟相機中', 'Starting camera'),
    RouteCaptureStatus.stopping => t('停止相機中', 'Stopping camera'),
    RouteCaptureStatus.stopUnconfirmed => t(
      '未能確認相機已停止，請重試。',
      'Camera stop could not be confirmed. Retry.',
    ),
    RouteCaptureStatus.permission => t(
      '請喺系統設定允許領路通使用相機。',
      'Allow PathGuide to use the camera in Settings.',
    ),
    RouteCaptureStatus.unsupported => t(
      '要用 iPhone 錄路同辨認位置。',
      'Use an iPhone to record and recognise locations.',
    ),
    RouteCaptureStatus.paused => t('相機已暫停。', 'Camera paused.'),
    RouteCaptureStatus.failed || RouteCaptureStatus.unavailable => t(
      '未能開啟相機，請重試。',
      'Cannot start the camera. Retry.',
    ),
    _ => null,
  };
}

class MallPreview extends StatelessWidget {
  const MallPreview({super.key, this.builder});
  final WidgetBuilder? builder;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox(
      height: 170,
      child: builder?.call(context) ?? routeCameraPreview(),
    ),
  );
}
