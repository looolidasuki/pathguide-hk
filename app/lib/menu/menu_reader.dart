import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../settings/app_settings.dart';
import 'menu_document.dart';

class MenuFailure implements Exception {
  const MenuFailure(this.message, {this.code = 'failed'});
  final String message, code;
}

enum MenuSpeechPhase { preparing, listening, finishing }

enum MenuSpeechOutcome { finalText, noSpeech, timeout, cancelled }

class MenuSpeechResult {
  const MenuSpeechResult(this.outcome, {this.text = ''});
  final MenuSpeechOutcome outcome;
  final String text;
  factory MenuSpeechResult.fromMap(Map? value) => value == null
      ? const MenuSpeechResult(MenuSpeechOutcome.cancelled)
      : MenuSpeechResult(
          MenuSpeechOutcome.values.byName(value['outcome'] as String),
          text: value['text'] as String? ?? '',
        );
}

enum MenuImageSource { camera, library, scanner, guided }

abstract class MenuReader {
  bool get supported;
  Future<MenuDocument?> read(
    MenuImageSource source, {
    required void Function() onRecognizing,
  });
  Future<MenuSpeechResult> listen({
    required bool allowNetwork,
    required void Function(String) onPartial,
    required void Function(MenuSpeechPhase) onPhase,
  });
  Future<void> finishListening();
  Future<void> cancel();
  void dispose();
}

class NativeMenuReader implements MenuReader {
  NativeMenuReader({
    MethodChannel? channel,
    this.includeGeneral = false,
    this.settings,
  }) : _channel = channel ?? const MethodChannel('hk.pathguide/menu') {
    _channel.setMethodCallHandler((call) async {
      final data = call.arguments as Map?;
      if (data != null && data['requestId'] == _requestId) {
        _onEvent?.call(call.method, data);
      }
    });
  }
  final MethodChannel _channel;
  final bool includeGeneral;
  final AppSettings? settings;
  String _requestId = '';
  static int _sequence = 0;
  void Function(String, Map)? _onEvent;

  String _begin(String kind, [void Function(String, Map)? onEvent]) {
    _onEvent = onEvent;
    return _requestId =
        '$kind-${DateTime.now().microsecondsSinceEpoch}-${++_sequence}';
  }

  List<MenuLine> _lines(List rows) =>
      rows.map((row) => MenuLine.fromMap(row as Map)).toList();
  @override
  // Android 自 2026-10-23 起有對應實作（MenuPlugin.kt，ML Kit 中文辨識）。
  // Android 版目前是單頁、走系統相機／相簿，ML Kit 不提供逐行置信度。
  bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);
  Future<T?> _invoke<T>(String method, Map<String, Object> data) async {
    if (!supported) throw const MenuFailure('菜單閱讀目前支援 iPhone 與 Android。');
    try {
      return await _channel.invokeMethod<T>(method, data);
    } on PlatformException catch (e) {
      throw MenuFailure(e.message ?? '未能完成，請重試。', code: e.code);
    } on MissingPluginException {
      throw const MenuFailure('請重新安裝包含菜單功能的 App。');
    }
  }

  @override
  Future<MenuDocument?> read(
    MenuImageSource source, {
    required void Function() onRecognizing,
  }) async {
    final response = await _invoke<Map>('readMenu', {
      'requestId': _begin('menu', (event, _) {
        if (event == 'recognizing') onRecognizing();
      }),
      'source': source.name,
      if (source == MenuImageSource.guided) ...{
        'english': settings?.language == AppLanguage.english,
        'speechRate': (settings?.speechSpeed ?? SpeechSpeed.normal).rate,
      },
      if (includeGeneral) 'includeGeneral': true,
    });
    if (response == null) return null;
    return parseMenu(
      _lines(response['lines'] as List),
      pages: (response['pages'] as num).toInt(),
      truncated: response['truncated'] == true,
      warnings: (response['warnings'] as List? ?? const []).cast<String>(),
      readingLines: _lines(response['readingLines'] as List? ?? const []),
      readingLimited: response['readingLimited'] == true,
      menuUnavailable: response['menuUnavailable'] == true,
      engineVersion: response['ocrVersion'] as String? ?? 'unknown',
    );
  }

  @override
  Future<MenuSpeechResult> listen({
    required bool allowNetwork,
    required void Function(String) onPartial,
    required void Function(MenuSpeechPhase) onPhase,
  }) async {
    final requestId = _begin('voice', (event, data) {
      if (event == 'speechPhase') {
        onPhase(MenuSpeechPhase.values.byName(data['phase'] as String));
      } else if (event == 'speechPartial') {
        onPartial(data['text'] as String? ?? '');
      }
    });
    onPhase(MenuSpeechPhase.preparing);
    return MenuSpeechResult.fromMap(
      await _invoke<Map>('listenMenuQuery', {
        'requestId': requestId,
        'allowNetwork': allowNetwork,
      }),
    );
  }

  @override
  Future<void> finishListening() =>
      _channel.invokeMethod<void>('finishMenuSpeech');
  @override
  Future<void> cancel() async {
    _begin('cancel');
    try {
      await _channel.invokeMethod<void>('cancelMenu');
    } catch (_) {}
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
  }
}
