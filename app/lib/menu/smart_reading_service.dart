import 'dart:convert';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';

import 'menu_document.dart';

enum SmartReadingMode { qa, fullRead }

class SmartReadingFailure implements Exception {
  const SmartReadingFailure(this.code, this.message);
  final String code;
  final String message;

  @override
  String toString() => message;
}

class SmartReadingResult {
  const SmartReadingResult({
    required this.mode,
    required this.answer,
    this.citations = const [],
    this.uncertain = false,
    this.truncated = false,
    this.isOfflineFallback = false,
  });

  final SmartReadingMode mode;
  final String answer;
  final List<String> citations;
  final bool uncertain;
  final bool truncated;
  final bool isOfflineFallback;
}

typedef SmartReadingCallable =
    Future<Map<String, Object?>> Function(Map<String, Object?> payload);

abstract interface class SmartReadingService {
  bool get enabled;
  Future<SmartReadingResult> submit({
    required Uint8List imageBytes,
    String question = '',
  });
  Future<void> cancel();
}

/// Shared AI client for PathGuide Smart Reading (R1–R4).
///
/// Contract: sends ONLY a single JPEG (`imageBase64`), `purpose` (`qa` or
/// `full_read`), and optional `question` (omitted for `full_read`). Never sends
/// OCR text, raw audio, or conversation history. Default-closed unless
/// `SMART_READING_AI_ENABLED=true` or overridden in tests.
class FirebaseSmartReadingService implements SmartReadingService {
  FirebaseSmartReadingService({
    this._enabledOverride,
    this._invoker,
  });

  final bool? _enabledOverride;
  final SmartReadingCallable? _invoker;
  int _generation = 0;

  @override
  bool get enabled =>
      _enabledOverride ??
      const bool.fromEnvironment('SMART_READING_AI_ENABLED');

  @override
  Future<SmartReadingResult> submit({
    required Uint8List imageBytes,
    String question = '',
  }) async {
    final trimmed = question.trim();
    final mode = trimmed.isEmpty
        ? SmartReadingMode.fullRead
        : SmartReadingMode.qa;
    if (!enabled) {
      throw const SmartReadingFailure('unavailable', '雲端 AI 閱讀服務尚未啟用。');
    }
    if (imageBytes.isEmpty) {
      throw const SmartReadingFailure('invalid', '請先拍攝或選取一張相片。');
    }
    final gen = ++_generation;
    final payload = <String, Object?>{
      'imageBase64': base64Encode(imageBytes),
      'purpose': mode == SmartReadingMode.fullRead ? 'full_read' : 'qa',
      if (trimmed.isNotEmpty) 'question': trimmed,
    };

    Map<String, Object?> raw;
    try {
      final invoker = _invoker;
      if (invoker != null) {
        raw = await invoker(payload);
      } else {
        final response = await FirebaseFunctions.instanceFor(
          region: 'asia-east2',
        )
            .httpsCallable(
              'analyzeMenu',
              options: HttpsCallableOptions(
                timeout: const Duration(seconds: 30),
              ),
            )
            .call<dynamic>(payload);
        if (response.data is! Map) {
          throw const SmartReadingFailure('invalid', 'AI 回覆格式無效。');
        }
        raw = Map<String, Object?>.from(response.data as Map);
      }
    } on SmartReadingFailure {
      rethrow;
    } on FirebaseFunctionsException catch (e) {
      final code = switch (e.code) {
        'unavailable' || 'deadline-exceeded' => 'offline',
        'unauthenticated' || 'permission-denied' => 'unauthorized',
        'resource-exhausted' => 'quota',
        _ => 'unavailable',
      };
      throw SmartReadingFailure(code, e.message ?? '未能連線至 AI 閱讀服務。');
    } catch (_) {
      throw const SmartReadingFailure('offline', '目前未能連線至 AI 閱讀服務。');
    }

    if (gen != _generation) {
      throw const SmartReadingFailure('cancelled', '已取消這次提交。');
    }

    final answer = (raw['answer'] as String? ?? raw['text'] as String? ?? '')
        .trim();
    if (answer.isEmpty) {
      throw const SmartReadingFailure('invalid', 'AI 未能提供有效內容，請重拍或再問。');
    }
    final citationsRaw = raw['citations'];
    final citations = citationsRaw is List
        ? citationsRaw.whereType<String>().map((s) => s.trim()).where((s) => s.isNotEmpty).toList(growable: false)
        : const <String>[];
    return SmartReadingResult(
      mode: mode,
      answer: answer,
      citations: citations,
      uncertain: raw['uncertain'] == true,
      truncated: raw['truncated'] == true,
      isOfflineFallback: false,
    );
  }

  @override
  Future<void> cancel() async {
    _generation++;
  }
}

/// Manages single-arrow submission (with question => Q&A, empty => full read),
/// stale-reply invalidation, and honest offline OCR fallback.
class SmartReadingController extends ChangeNotifier {
  SmartReadingController(this.service);

  final SmartReadingService service;
  bool busy = false;
  SmartReadingResult? result;
  String? error;
  int _generation = 0;
  bool _disposed = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<SmartReadingResult?> submit({
    required Uint8List? imageBytes,
    required String question,
    required MenuDocument? offlineDocument,
  }) async {
    final gen = ++_generation;
    final trimmed = question.trim();
    final mode = trimmed.isEmpty
        ? SmartReadingMode.fullRead
        : SmartReadingMode.qa;
    busy = true;
    result = null;
    error = null;
    _notify();

    SmartReadingResult offlineFallback() {
      if (mode == SmartReadingMode.fullRead &&
          offlineDocument != null &&
          offlineDocument.readingLines.isNotEmpty) {
        return SmartReadingResult(
          mode: SmartReadingMode.fullRead,
          answer: offlineDocument.readingLines.map((l) => l.text).join('。'),
          citations: const [],
          uncertain: false,
          truncated: offlineDocument.truncated,
          isOfflineFallback: true,
        );
      }
      return SmartReadingResult(
        mode: mode,
        answer: mode == SmartReadingMode.qa
            ? '目前離線或 AI 服務未啟用，僅支援本機 OCR 原文朗讀，未能提供離線 AI 問答或查價。'
            : '暫未讀到可用文字，請調整光線或重拍。',
        citations: const [],
        uncertain: true,
        truncated: false,
        isOfflineFallback: true,
      );
    }

    try {
      SmartReadingResult next;
      if (service.enabled && imageBytes != null && imageBytes.isNotEmpty) {
        next = await service.submit(imageBytes: imageBytes, question: trimmed);
      } else {
        next = offlineFallback();
      }
      if (_disposed || gen != _generation) return null;
      result = next;
      busy = false;
      _notify();
      return next;
    } on SmartReadingFailure catch (e) {
      if (_disposed || gen != _generation) return null;
      if (e.code == 'cancelled') {
        busy = false;
        _notify();
        return null;
      }
      if (e.code == 'offline' || e.code == 'unavailable') {
        final fb = offlineFallback();
        result = fb;
        busy = false;
        _notify();
        return fb;
      }
      error = e.message;
      busy = false;
      _notify();
      return null;
    } catch (_) {
      if (_disposed || gen != _generation) return null;
      final fb = offlineFallback();
      result = fb;
      busy = false;
      _notify();
      return fb;
    }
  }

  Future<void> invalidate() async {
    _generation++;
    busy = false;
    result = null;
    error = null;
    _notify();
    await service.cancel();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }
}
