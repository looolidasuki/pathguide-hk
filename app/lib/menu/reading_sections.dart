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
    for (final a in rows) {
      for (final b in rows) {
        if (a.left + a.width + .04 < b.left &&
            a.top < b.top + b.height &&
            b.top < a.top + a.height) {
          split = (a.left + a.width + b.left) / 2;
          break;
        }
      }
      if (split != null) break;
    }
    if (split == null) {
      lines.addAll(rows);
    } else {
      uncertain = true;
      final boundary = split;
      lines.addAll(rows.where((line) => line.left + line.width <= boundary));
      lines.addAll(rows.where((line) => line.left >= boundary));
      lines.addAll(
        rows.where(
          (line) => line.left < boundary && line.left + line.width > boundary,
        ),
      );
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
  final starts =
      [
        for (var i = 0; i < lines.length; i++)
          if (_directionsHeading.hasMatch(lines[i].text)) i,
      ]..sort((a, b) {
        final aChinese = RegExp(r'[用使]').hasMatch(lines[a].text[0]);
        final bChinese = RegExp(r'[用使]').hasMatch(lines[b].text[0]);
        return aChinese == bChinese ? a.compareTo(b) : (aChinese ? -1 : 1);
      });
  for (final start in starts) {
    final first = lines[start];
    if (first.confidence < .5) continue;
    final parts = <String>[];
    for (var i = start; i < lines.length; i++) {
      final line = lines[i];
      if (line.page != first.page || line.confidence < .5) break;
      if (i > start) {
        final previous = lines[i - 1];
        if (_directionsHeading.hasMatch(line.text) ||
            _nextHeading.hasMatch(line.text) ||
            line.top - previous.top > previous.height * 2.5 ||
            (line.left - first.left).abs() > .12) {
          break;
        }
      }
      final text = i == start
          ? line.text.replaceFirst(_directionsHeading, '').trim()
          : line.text.trim();
      if (text.isNotEmpty) parts.add(text);
    }
    if (parts.isNotEmpty) return parts.join(' ');
  }
  return null;
}
