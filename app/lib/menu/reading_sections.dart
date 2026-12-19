import 'menu_document.dart';

/// Keeps OCR regions separate. A horizontal gap between overlapping rows
/// suggests columns, but is not enough to certify their reading order.
({List<MenuLine> lines, bool uncertainOrder}) readingSections(
  List<MenuLine> source,
) {
  final pages = <int, List<MenuLine>>{};
  for (final line in source) {
    if (line.text.trim().isEmpty) continue;
    (pages[line.page] ??= []).add(line);
  }
  final lines = <MenuLine>[];
  var uncertain = false;
  for (final page in pages.keys.toList()..sort()) {
    final rows = pages[page]!
      ..sort((a, b) {
        final vertical = a.top.compareTo(b.top);
        return vertical == 0 ? a.left.compareTo(b.left) : vertical;
      });
    double? split;
    findSplit:
    for (final a in rows) {
      final edge = a.left + a.width;
      for (final b in rows) {
        if (edge + .04 < b.left &&
            a.top < b.top + b.height &&
            b.top < a.top + a.height) {
          split = (edge + b.left) / 2;
          break findSplit;
        }
      }
    }
    if (split case final boundary?) {
      uncertain = true;
      lines
        ..addAll(rows.where((line) => line.left + line.width <= boundary))
        ..addAll(rows.where((line) => line.left >= boundary))
        ..addAll(
          rows.where(
            (line) => line.left < boundary && line.left + line.width > boundary,
          ),
        );
    } else {
      lines.addAll(rows);
    }
  }
  return (lines: lines, uncertainOrder: uncertain);
}

final _directionsHeading = RegExp(
  r'^\s*(用法說明|使用說明|使用方法|用法|directions for use|directions|how to use|instructions for use)\s*[:：]?\s*',
  caseSensitive: false,
);
final _nextHeading = RegExp(
  r'^\s*(成分|成份|注意|警告|保存|儲存|ingredients\b|caution\b|warnings?\b|storage\b|store\b|mfg\b|exp\b)',
  caseSensitive: false,
);

/// Extract only a labelled passage in one reliable reading order.
String? labelDirections(List<MenuLine> lines, {required bool uncertainOrder}) {
  if (uncertainOrder) return null;
  String? fallback;
  for (var start = 0; start < lines.length; start++) {
    final first = lines[start];
    final heading = _directionsHeading.firstMatch(first.text);
    if (heading == null || first.confidence < .5) continue;
    final preferChinese =
        first.text.startsWith('用') || first.text.startsWith('使');
    if (fallback != null && !preferChinese) continue;
    final parts = [first.text.substring(heading.end).trim()];
    for (var i = start + 1; i < lines.length; i++) {
      final line = lines[i], previous = lines[i - 1];
      if (line.page != first.page ||
          line.confidence < .5 ||
          _directionsHeading.hasMatch(line.text) ||
          _nextHeading.hasMatch(line.text) ||
          line.top - previous.top > previous.height * 2.5 ||
          (line.left - first.left).abs() > .12) {
        break;
      }
      parts.add(line.text.trim());
    }
    final passage = parts.where((text) => text.isNotEmpty).join(' ');
    if (passage.isEmpty) continue;
    if (preferChinese) return passage;
    fallback = passage;
  }
  return fallback;
}
