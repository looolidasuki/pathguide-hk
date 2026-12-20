import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';

import '../platform/app_attestation.dart';
import 'feedback_store.dart';

/// Default-closed feature gate for uploading local feedback drafts to the
/// backend `submitFeedback` Firebase callable.
const bool feedbackUploadEnabled = bool.fromEnvironment(
  'FEEDBACK_UPLOAD_ENABLED',
);

const String feedbackFunctionsRegion = 'asia-east2';
const String submitFeedbackCallableName = 'submitFeedback';

/// Invokes a named backend callable with a JSON-compatible payload.
/// Inject a custom invoker in tests to exercise transport behavior without
/// initializing Firebase.
typedef FeedbackCallableInvoker =
    Future<dynamic> Function(String name, Map<String, Object?> payload);

/// Maps local `FeedbackTrace` mode labels onto the backend's `ALLOWED_MODES`
/// contract (`dailyVision`, `outdoorReplay`, `indoorReplay`, `mall`).
String? normalizeFeedbackMode(String mode) {
  switch (mode) {
    case 'dailyVision':
    case 'recognition':
      return 'dailyVision';
    case 'outdoorReplay':
    case 'outdoorNavigation':
      return 'outdoorReplay';
    case 'indoorReplay':
      return 'indoorReplay';
    case 'mall':
      return 'mall';
    default:
      return null;
  }
}

/// Safe, user-facing failure from [FirebaseFeedbackTransport]. Never exposes
/// raw backend messages or stack traces.
class FeedbackTransportException implements Exception {
  const FeedbackTransportException(
    this.code, {
    required this.zhMessage,
    required this.enMessage,
  });

  final String code;
  final String zhMessage;
  final String enMessage;

  factory FeedbackTransportException.fromCode(String code) {
    switch (code) {
      case 'unauthenticated':
      case 'permission-denied':
        return FeedbackTransportException(
          code,
          zhMessage: '請先登入 Google 帳號，再重試送出回饋。',
          enMessage: 'Sign in with your Google account, then retry sending.',
        );
      case 'failed-precondition':
        return FeedbackTransportException(
          code,
          zhMessage: '收件服務暫時未啟用，回饋已保留喺手機。',
          enMessage:
              'The receiving service is currently unavailable. Feedback remains saved locally.',
        );
      case 'resource-exhausted':
        return FeedbackTransportException(
          code,
          zhMessage: '今日回饋送出次數已達上限，請明日再試。',
          enMessage: 'Daily feedback limit reached. Please try again tomorrow.',
        );
      case 'invalid-argument':
        return FeedbackTransportException(
          code,
          zhMessage: '回饋內容格式不符，未能送出。',
          enMessage: 'Feedback format is invalid and could not be sent.',
        );
      case 'deadline-exceeded':
      case 'unavailable':
        return FeedbackTransportException(
          code,
          zhMessage: '連線逾時或服務暫時無法回應，請稍後用同一份回饋再試。',
          enMessage:
              'The service is temporarily unavailable. Retry the same feedback later.',
        );
      default:
        return FeedbackTransportException(
          code,
          zhMessage: '送出未獲確認，請稍後用同一份回饋再試。',
          enMessage:
              'Delivery was not confirmed. Retry the same feedback later.',
        );
    }
  }

  @override
  String toString() => 'FeedbackTransportException($code): $enMessage';
}

/// Sends encrypted local [FeedbackDraft] records to the backend
/// `submitFeedback` Firebase Functions callable in `asia-east2`.
class FirebaseFeedbackTransport {
  FirebaseFeedbackTransport({
    this.enabled = feedbackUploadEnabled,
    this.invoker,
    this.ensureAttestation,
    this.region = feedbackFunctionsRegion,
    this.timeout = const Duration(seconds: 40),
  });

  static final _hexIdPattern = RegExp(r'^[a-f0-9]{32}$');

  final bool enabled;
  final FeedbackCallableInvoker? invoker;
  final Future<bool> Function()? ensureAttestation;
  final String region;
  final Duration timeout;

  /// Builds the exact payload expected by `backend/services/user-data/feedback_intake.js`.
  static Map<String, Object?> buildPayload(FeedbackDraft draft) {
    if (!_hexIdPattern.hasMatch(draft.id)) {
      throw FeedbackTransportException.fromCode('invalid-argument');
    }
    final mode = normalizeFeedbackMode(draft.mode);
    if (mode == null) {
      throw FeedbackTransportException.fromCode('invalid-argument');
    }
    return <String, Object?>{
      'feedbackId': draft.id,
      'mode': mode,
      'savedAt': draft.savedAt.toUtc().toIso8601String(),
      'events': draft.events
          .map((e) => Map<String, Object?>.from(e))
          .toList(growable: false),
      if (draft.photo != null && draft.photo!.isNotEmpty)
        'photoBase64': draft.photo!,
      if (draft.audio != null && draft.audio!.isNotEmpty)
        'audioBase64': draft.audio!,
    };
  }

  /// Verifies that the server confirmed receipt for the exact `feedbackId`.
  static bool isVerifiedReceipt(dynamic response, String expectedFeedbackId) {
    if (response is! Map) return false;
    return response['status'] == 'received' &&
        response['feedbackId'] == expectedFeedbackId;
  }

  Future<dynamic> _defaultInvoke(
    String name,
    Map<String, Object?> payload,
  ) async {
    if (Firebase.apps.isEmpty || FirebaseAuth.instance.currentUser == null) {
      throw FeedbackTransportException.fromCode('unauthenticated');
    }
    final attested = await (ensureAttestation ?? activateAppAttestation)();
    if (!attested) {
      throw FeedbackTransportException.fromCode('failed-precondition');
    }
    final response = await FirebaseFunctions.instanceFor(region: region)
        .httpsCallable(name, options: HttpsCallableOptions(timeout: timeout))
        .call<dynamic>(payload);
    return response.data;
  }

  /// Sends [draft] with `draft.id` as the idempotency key. Returns `true` only
  /// after verified server receipt (`status == 'received'` and matching
  /// `feedbackId`). Returns `false` when disabled or when server confirmation
  /// is missing/mismatched. Throws [FeedbackTransportException] on transport
  /// errors so callers keep the draft pending locally for idempotent retry.
  Future<bool> send(FeedbackDraft draft) async {
    if (!enabled) return false;
    final payload = buildPayload(draft);
    try {
      final response = await (invoker ?? _defaultInvoke)(
        submitFeedbackCallableName,
        payload,
      );
      return isVerifiedReceipt(response, draft.id);
    } on FeedbackTransportException {
      rethrow;
    } on FirebaseFunctionsException catch (e) {
      throw FeedbackTransportException.fromCode(e.code);
    } on TimeoutException {
      throw FeedbackTransportException.fromCode('deadline-exceeded');
    } catch (_) {
      throw FeedbackTransportException.fromCode('unavailable');
    }
  }
}

/// Returns the default [FeedbackTransport] when `FEEDBACK_UPLOAD_ENABLED` is
/// enabled, or `null` when default-closed.
FeedbackTransport? defaultFeedbackTransport({
  bool enabled = feedbackUploadEnabled,
}) => enabled ? FirebaseFeedbackTransport(enabled: true).send : null;
