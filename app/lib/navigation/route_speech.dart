import 'package:flutter/widgets.dart';

import '../tts/announcer.dart';
import '../ui/screen_reader.dart';

/// Only the newest cue may speak after a delayed TTS stop.
mixin RouteSpeech<T extends StatefulWidget> on State<T> {
  Speaker get routeSpeaker;
  bool get speechAllowed;
  int _speechEpoch = 0;
  int get speechEpoch => _speechEpoch;
  void invalidateSpeech() => _speechEpoch++;
  void onSpeechSubmitted(String message, {required bool voiceOver}) {}

  Future<void> stopSpeech() async {
    invalidateSpeech();
    await routeSpeaker.stop();
  }

  Future<void> say(String message, {bool Function()? isCurrent}) async {
    if (!mounted || !speechAllowed || isCurrent?.call() == false) return;
    final ticket = ++_speechEpoch;
    try {
      if (MediaQuery.accessibleNavigationOf(context)) {
        if (MediaQuery.supportsAnnounceOf(context)) {
          onSpeechSubmitted(message, voiceOver: true);
          await context.announceToScreenReader(message);
        }
        return;
      }
      await routeSpeaker.stop();
      if (mounted &&
          speechAllowed &&
          ticket == _speechEpoch &&
          isCurrent?.call() != false) {
        onSpeechSubmitted(message, voiceOver: false);
        await routeSpeaker.speak(message);
      }
    } catch (_) {
      // The current status remains accessible in the page.
    }
  }
}
