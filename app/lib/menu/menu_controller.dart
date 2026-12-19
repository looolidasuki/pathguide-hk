import 'package:flutter/foundation.dart';

import 'menu_document.dart';
import 'menu_reader.dart';

enum MenuState {
  ready,
  acquiring,
  recognizing,
  preparing,
  listening,
  finishing,
  result,
  failed,
}

class MenuReadingController extends ChangeNotifier {
  MenuReadingController(this.reader);
  final MenuReader reader;
  MenuState state = MenuState.ready;
  MenuDocument? document;
  String query = '', partial = '', message = '先拍攝或選取一張菜單。';
  String? section;
  String? voiceReadout;
  String rawTranscript = '';
  int _generation = 0;
  bool _disposed = false;
  static const _speechPreparing = '正在準備咪高峰，震動後請講出想食的菜式。';
  bool get busy => switch (state) {
    MenuState.ready || MenuState.result || MenuState.failed => false,
    _ => true,
  };
  bool get canSearch => document != null && !busy;
  List<MenuEntry> get results =>
      document?.search(query, section: section) ?? [];
  bool _current(int generation) => !_disposed && generation == _generation;

  void _clearSpeech() {
    voiceReadout = null;
    rawTranscript = '';
    partial = '';
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _report(MenuState nextState, String nextMessage) {
    state = nextState;
    message = nextMessage;
    _notify();
  }

  Future<void> read(MenuImageSource source) async {
    if (busy) return;
    final generation = ++_generation;
    document = null;
    _setQuery('');
    _clearSpeech();
    _report(
      MenuState.acquiring,
      source == MenuImageSource.library ? '正在開啟照片選取。' : '正在開啟菜單拍攝。',
    );
    try {
      final d = await reader.read(
        source,
        onRecognizing: () {
          if (_current(generation)) {
            _report(MenuState.recognizing, '正在手機上辨識菜單文字。');
          }
        },
      );
      if (!_current(generation)) return;
      document = d;
      state = d == null ? MenuState.ready : MenuState.result;
      message = d == null
          ? '已取消，請重新拍攝或選取菜單。'
          : d.entries.isEmpty
          ? '暫未讀到可用文字，請調整光線或重拍。'
          : '辨識到 ${d.sections.length} 個分類、${d.entries.length} 段內容。請先選分類，或講出想食的菜式。${d.truncated ? "只處理首三頁或部分文字，請分開重拍。" : ""}';
      if (d != null && d.warnings.isNotEmpty) {
        message += ' ${d.warnings.join(' ')}';
      }
    } catch (e) {
      if (!_current(generation)) return;
      state = MenuState.failed;
      message = e is MenuFailure ? e.message : '未能讀取菜單，請重試。';
    }
    _notify();
  }

  void _setQuery(String value) {
    query = value;
    section = null;
  }

  void search(String value) {
    _setQuery(value);
    _notify();
  }

  void selectSection(String? value) {
    section = value;
    _notify();
  }

  Future<String?> listen({bool allowNetwork = false}) async {
    if (!canSearch) return null;
    final generation = ++_generation;
    _clearSpeech();
    _report(MenuState.preparing, _speechPreparing);
    try {
      final response = await reader.listen(
        allowNetwork: allowNetwork,
        onPhase: (phase) {
          if (!_current(generation)) return;
          final (nextState, nextMessage) = switch (phase) {
            MenuSpeechPhase.preparing => (
              MenuState.preparing,
              _speechPreparing,
            ),
            MenuSpeechPhase.listening => (
              MenuState.listening,
              '正在聆聽，講完稍停便會自動搜尋。',
            ),
            MenuSpeechPhase.finishing => (MenuState.finishing, '收音完成，正在整理語音。'),
          };
          _report(nextState, nextMessage);
        },
        onPartial: (s) {
          if (!_current(generation) || s.trim().isEmpty) return;
          partial = s;
          _notify();
        },
      );
      if (!_current(generation)) return null;
      if (response.outcome == MenuSpeechOutcome.cancelled) {
        partial = '';
        _report(MenuState.result, '已取消收音。可用文字搜尋，或重新啟動語音搜尋。');
        return null;
      }
      rawTranscript = response.text;
      final hasSpeech = rawTranscript.trim().isNotEmpty;
      if (hasSpeech) _setQuery(menuQueryFromSpeech(rawTranscript));
      final summary = hasSpeech
          ? '聽到：$rawTranscript。搜尋：$query。'
          : '未收到可用語音，請重試或輸入菜式。';
      voiceReadout = hasSpeech ? searchReadout : summary;
      _report(MenuState.result, summary);
      return hasSpeech ? query : null;
    } catch (e) {
      if (!_current(generation)) return null;
      final failure = e is MenuFailure ? e.message : '語音輸入失敗，可用文字搜尋。';
      final needsConsent =
          e is MenuFailure && e.code == 'offline_speech_unavailable';
      if (!needsConsent) voiceReadout = failure;
      _report(MenuState.result, failure);
      if (needsConsent) rethrow;
      return null;
    }
  }

  String get searchReadout {
    if (query.trim().isEmpty) return '請講出或輸入想食的菜式。';
    final matches = document?.search(query) ?? [];
    if (matches.isEmpty) return '呢次菜單辨識結果搵唔到$query。可能未拍齊或文字未讀清，可修改搜尋或重拍。';
    return '搵到 ${matches.length} 項$query。${matches.take(3).map((e) => e.spoken).join(" ")}${matches.length > 3 ? "其餘結果請在畫面逐項瀏覽。" : ""}';
  }

  Future<void> cancel() async {
    final generation = ++_generation;
    voiceReadout = null;
    partial = '';
    await reader.cancel();
    if (!_current(generation)) return;
    _report(document == null ? MenuState.ready : MenuState.result, '已取消操作。');
  }

  @override
  void dispose() {
    _disposed = true;
    ++_generation;
    reader.cancel();
    reader.dispose();
    super.dispose();
  }
}
