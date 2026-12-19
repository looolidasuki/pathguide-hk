import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/vision/detection.dart';
import 'package:pathguide/vision/result_summary.dart';

Detection box(int id, double score) =>
    Detection(id: id, score: score, cx: .5, cy: .5, w: .2, h: .2);

void main() {
  test('frame regions are deduplicated and uncertain boxes omit position', () {
    Detection bin(double x) =>
        Detection(id: 7, score: .98, cx: x, cy: .5, w: .12, h: .3);
    expect(
      resultSummary([bin(.85), bin(.15), bin(.17), bin(.32)], minScore: .7),
      '辨識到：畫面左邊，垃圾桶、畫面右邊，垃圾桶',
    );
    for (final x in [.32, .99, double.nan]) {
      expect(resultSummary([bin(x)], minScore: .7), '辨識到：垃圾桶');
    }
  });
  test('empty or low confidence never becomes a safety statement', () {
    expect(resultSummary([box(7, .4)], minScore: .7), '暫未辨識到支援的物件');
    expect(resultSummary([], minScore: .7), '暫未辨識到支援的物件');
  });

  test('deduplicates classes and rejects unknown or invalid scores', () {
    expect(
      resultSummary([
        box(7, .9),
        box(7, .8),
        box(9999, .99),
        box(11, 1.5),
        box(11, double.nan),
      ], minScore: .7),
      '辨識到：畫面中央，垃圾桶',
    );
  });

  test('simulation is identified and no distance or escalator direction is inferred', () {
    expect(
      resultSummary([box(49, .9)], minScore: .7, simulated: true),
      '模擬結果：辨識到：畫面中央，扶手電梯',
    );
  });
}
