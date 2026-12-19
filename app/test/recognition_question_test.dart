import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/vision/detection.dart';
import 'package:pathguide/vision/recognition_question.dart';

void main() {
  Detection box(int id, double x, {double score = .9}) =>
      Detection(id: id, score: score, cx: x, cy: .5, w: .12, h: .2);
  String ask(String text, List<Detection> boxes, {bool en = false}) =>
      RecognitionQuestion.parse(text)!
          .answer(boxes, threshold: .7, english: en);
  test(
    'region and label queries filter unsupported geometry and low scores',
    () {
      final boxes = [
        box(7, .15),
        box(7, .14),
        box(6, .8),
        box(6, .1, score: .5),
        box(7, .99),
        box(7, .32),
      ];
      expect(ask('左邊有咩嘢呀？', boxes), '畫面左邊，垃圾桶');
      expect(ask('垃圾桶喺邊？', boxes), '畫面左邊，垃圾桶');
      expect(
        ask('What is on the right?', boxes, en: true),
        'Right of frame, pedestrian',
      );
      expect(ask('Where is the bin?', boxes, en: true), 'Left of frame, bin');
      expect(ask('中間有咩？', boxes), contains('唔代表前面暢通'));
      expect(ask('有冇垃圾桶', [box(7, .32)]), contains('未能確定'));
    },
  );
  test('rejects free-form instructions and safety questions', () {
    for (final text in ['前面安全嗎？', '可以過馬路嗎', '左邊有咩同右邊有咩', '', 'a' * 121]) {
      expect(RecognitionQuestion.parse(text), isNull);
    }
  });
}
