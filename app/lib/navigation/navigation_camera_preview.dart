import 'package:flutter/widgets.dart';

import '../overlay/box_painter.dart';
import '../vision/detection.dart';
import '../vision/recognition_session.dart';
import '../vision/vision_preview.dart';

class NavigationCameraPreview extends StatelessWidget {
  const NavigationCameraPreview({
    super.key,
    required this.session,
    this.preview,
  });

  final RecognitionSession session;
  final Widget? preview;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, constraints) => Stack(
      fit: StackFit.expand,
      children: [
        preview ?? const VisionPreview(),
        CustomPaint(
          painter: DetectionBoxPainter(
            mapped: mapDetectionsToScreen(
              detections: session.frame?.detections ?? [],
              fit: DisplayFit.contain(
                frame: session.source!.frameSize,
                view: constraints.biggest,
              ),
            ),
            showLabels: false,
          ),
        ),
      ],
    ),
  );
}
