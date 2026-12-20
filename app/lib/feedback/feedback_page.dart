import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/confirmation_dialog.dart';
import '../ui/screen_reader.dart';
import '../route_memory/route_audio_note_dialog.dart';
import '../route_memory/route_package.dart';
import '../settings/app_settings.dart';
import '../tts/flutter_tts_speaker.dart';
import 'feedback_store.dart';
import 'feedback_trace.dart';
import 'firebase_feedback_transport.dart';

String _label(AppSettings settings, String zh, String en) =>
    settings.language == AppLanguage.english ? en : zh;

// A prompt can outlive its source location in the rolling history. Show
// inherited coordinates once, while retaining individual GPS observations.
Iterable<Map<String, Object?>> _locations(FeedbackDraft draft) sync* {
  Map<String, Object?>? previous;
  for (final event in draft.events) {
    if (event['lat'] == null && event['lng'] == null) continue;
    if (event['kind'] != 'location' &&
        event['kind'] != 'navigation' &&
        previous?['lat'] == event['lat'] &&
        previous?['lng'] == event['lng'] &&
        previous?['accuracy'] == event['accuracy'] &&
        previous?['segment'] == event['segment']) {
      continue;
    }
    yield event;
    previous = event;
  }
}

class CaptureFeedbackButton extends StatefulWidget {
  const CaptureFeedbackButton({super.key, required this.trace, this.openStore});
  final FeedbackTrace trace;
  final Future<FeedbackStore> Function()? openStore;

  @override
  State<CaptureFeedbackButton> createState() => _CaptureFeedbackButtonState();
}

class _CaptureFeedbackButtonState extends State<CaptureFeedbackButton> {
  bool _saving = false;
  Future<void> _save() async {
    if (_saving || !widget.trace.settings.feedbackEnabled) return;
    final draft = widget.trace.snapshot(), settings = widget.trace.settings;
    setState(() => _saving = true);
    String message;
    try {
      final store = await (widget.openStore ?? FeedbackStore.open)();
      await store.save(draft);
      message = _locations(draft).isNotEmpty
          ? _label(
              settings,
              '回饋連定位已存喺手機，未送出。',
              'Feedback with location saved on this phone. Not sent.',
            )
          : _label(
              settings,
              '回饋已存喺手機，未送出。',
              'Feedback saved on this phone. Not sent.',
            );
    } catch (_) {
      message = _label(
        settings,
        '未能保存回饋，請檢查本機空間或再試。',
        'Could not save feedback. Check local storage or try again.',
      );
    }
    if (!mounted) return;
    setState(() => _saving = false);
    // SnackBar already supplies a live region. Do not duplicate the status
    // through app speech while navigation is active.
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    onPressed: _saving ? null : _save,
    icon: const Icon(Icons.flag_outlined),
    label: Text(_label(widget.trace.settings, '記錄回饋', 'Record feedback')),
  );
}

class FeedbackPage extends StatefulWidget {
  const FeedbackPage({
    super.key,
    required this.settings,
    this.openStore,
    this.transport,
  });
  final AppSettings settings;
  final Future<FeedbackStore> Function()? openStore;
  final FeedbackTransport? transport;
  @override
  State<FeedbackPage> createState() => _FeedbackPageState();
}

class _FeedbackPageState extends State<FeedbackPage>
    with WidgetsBindingObserver {
  FeedbackStore? _store;
  List<FeedbackDraft> _drafts = const [];
  String? _message;
  bool _busy = true;
  late final _tts = FlutterTtsSpeaker(
    language: widget.settings.language,
    speechRate: widget.settings.speechSpeed.rate,
  );
  final _audio = RouteNoteAudio();
  late final FeedbackTransport? _defaultTransport = defaultFeedbackTransport();
  FeedbackTransport? get _effectiveTransport =>
      widget.transport ?? _defaultTransport;
  String t(String zh, String en) => _label(widget.settings, zh, en);

  String _status(FeedbackDraft draft) {
    final delivery = draft.sent
        ? t('已送出。', 'Sent.')
        : _effectiveTransport == null
        ? t('只存喺手機，未送出。', 'Saved on this phone only. Not sent.')
        : t('待送出。', 'Pending.');
    return _locations(draft).isNotEmpty
        ? delivery + t('包含定位。', ' Includes location.')
        : delivery;
  }

  String _sendPrompt(FeedbackDraft draft) {
    final contents = [
      t('事件紀錄', 'saved events'),
      if (_locations(draft).isNotEmpty) t('定位', 'location'),
      if (draft.photo != null) t('附圖', 'photo'),
      if (draft.audio != null) t('語音備註', 'voice note'),
    ];
    return t('送出${contents.join('、')}？', 'Send ${contents.join(', ')}?');
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  Future<void> _load() => _run(() async {
    _store ??= await (widget.openStore ?? FeedbackStore.open)();
  });

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
      _drafts = await _store!.list();
    } catch (_) {
      _message = t(
        '操作未完成，請解鎖裝置或檢查儲存空間後重試。',
        'Could not complete the action. Unlock the device or check storage, then retry.',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String message) =>
      showConfirmationDialog(context, message, translate: t);

  Future<void> _send(FeedbackDraft draft) => _run(() async {
    try {
      final sent = await _store!.send(draft, _effectiveTransport);
      _message = sent
          ? t('已送出', 'Sent')
          : t(
              '送出未獲確認，回饋已保留，可稍後再試。',
              'Delivery was not confirmed. Feedback remains pending for retry.',
            );
    } on FeedbackTransportException catch (error) {
      _message = t(error.zhMessage, error.enMessage);
    } catch (_) {
      _message = t(
        '送出未獲確認，請稍後用同一份回饋再試。',
        'Delivery was not confirmed. Retry the same feedback later.',
      );
    }
  });

  Future<void> _listen(String text) async {
    if (MediaQuery.accessibleNavigationOf(context)) {
      if (MediaQuery.supportsAnnounceOf(context)) {
        await context.announceToScreenReader(text);
      }
      return;
    }
    await _tts.stop();
    if (mounted) await _tts.speak(text);
  }

  Future<void> _attachAudio(FeedbackDraft draft) async {
    RouteAudioNote? clip;
    var applied = false;
    await _tts.stop();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => RouteAudioNoteDialog(
        markName: t('回饋備註', 'Feedback note'),
        initial: draft.audio == null
            ? null
            : RouteAudioNote.fromBase64(draft.audio!),
        translate: t,
        apply: (value) {
          clip = value;
          applied = true;
          return true;
        },
      ),
    );
    // A dismissed dialog must leave the stored clip unchanged.
    if (!applied || !mounted) return;
    await _run(
      () => _store!.save(
        FeedbackDraft(
          draft.id,
          draft.mode,
          draft.savedAt,
          draft.events,
          audio: clip?.encoded,
          photo: draft.photo,
        ),
      ),
    );
  }

  Future<void> _attachPhoto(FeedbackDraft draft) => _run(() async {
    final photo = await const MethodChannel(
      'hk.pathguide/menu',
    ).invokeMethod<Uint8List>('pickFeedbackPhoto', {'requestId': feedbackId()});
    if (photo == null || !mounted) return;
    await _store!.save(
      FeedbackDraft(
        draft.id,
        draft.mode,
        draft.savedAt,
        draft.events,
        audio: draft.audio,
        photo: base64Encode(photo),
      ),
    );
  });

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      unawaited(_tts.stop());
      unawaited(_audio.cancel());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_tts.stop());
    unawaited(_audio.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(t('待處理回饋', 'Saved feedback'))),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (_message != null)
          Semantics(liveRegion: true, child: Text(_message!)),
        if (_busy)
          const LinearProgressIndicator()
        else if (_store == null)
          OutlinedButton(onPressed: _load, child: Text(t('重新讀取', 'Reload')))
        else if (_drafts.isEmpty)
          Text(t('暫無已保存回饋。', 'No saved feedback.')),
        if (_effectiveTransport == null && _drafts.any((draft) => !draft.sent))
          Text(
            t(
              '收件服務未開通。你可以查看、補充或刪除手機上嘅回饋，唔會自動送出。',
              'The receiving service is unavailable. You can review, edit or delete local feedback. Nothing will be sent automatically.',
            ),
          ),
        for (final draft in _drafts)
          ExpansionTile(
            key: ValueKey(draft.id),
            title: Text(
              '${MaterialLocalizations.of(context).formatFullDate(draft.savedAt.toLocal())} ${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(draft.savedAt.toLocal()))}',
            ),
            subtitle: Text(_status(draft)),
            children: [
              Text(
                draft.mode == 'recognition'
                    ? t('即時辨識', 'Live recognition')
                    : t('戶外導航', 'Outdoor navigation'),
              ),
              if (_locations(draft).isNotEmpty)
                ExpansionTile(
                  title: Text(
                    t('查看定位及路段紀錄', 'Review location and segment records'),
                  ),
                  children: [
                    for (final item in _locations(draft))
                      ListTile(
                        title: Text(
                          [item['at'], item['state']].nonNulls.join(' · '),
                        ),
                        subtitle: Text(
                          t(
                            '定位 ${item['lat'] ?? '—'}, ${item['lng'] ?? '—'}，誤差 ${item['accuracy'] ?? '—'} 米，路段 ${item['segment'] ?? '—'}',
                            'Location ${item['lat'] ?? '—'}, ${item['lng'] ?? '—'}, accuracy ${item['accuracy'] ?? '—'} m, segment ${item['segment'] ?? '—'}',
                          ),
                        ),
                      ),
                  ],
                ),
              for (final event in draft.events.where(
                (e) =>
                    e['kind'] == 'started' || e['kind'] == 'voiceOverSubmitted',
              ))
                ListTile(
                  title: Text(event['text'] as String),
                  subtitle: Text(
                    event['kind'] == 'started'
                        ? t('App 已開始播報', 'App playback started')
                        : t(
                            '已交予 VoiceOver，起音未能核實',
                            'Submitted to VoiceOver. Playback start unverified.',
                          ),
                  ),
                  trailing: IconButton(
                    tooltip: t('重聽提示', 'Replay prompt'),
                    icon: const Icon(Icons.volume_up),
                    onPressed: () => _listen(event['text'] as String),
                  ),
                ),
              if (draft.audio != null)
                OutlinedButton(
                  onPressed: () async {
                    await _tts.stop();
                    await _audio.play(RouteAudioNote.fromBase64(draft.audio!));
                  },
                  child: Text(t('播放語音備註', 'Play voice note')),
                ),
              if (draft.photo != null)
                Image.memory(
                  base64Decode(draft.photo!),
                  height: 120,
                  semanticLabel: t('附圖', 'Attached photo'),
                ),
              if (!draft.sent && RouteNoteAudio.supported) ...[
                OutlinedButton(
                  onPressed: _busy ? null : () => _attachAudio(draft),
                  child: Text(t('加語音備註', 'Add voice note')),
                ),
                if (draft.mode == 'recognition')
                  OutlinedButton(
                    onPressed: _busy ? null : () => _attachPhoto(draft),
                    child: Text(t('選擇附圖', 'Choose photo')),
                  ),
              ],
              if (!draft.sent && _effectiveTransport != null)
                FilledButton(
                  onPressed: _busy
                      ? null
                      : () async {
                          if (await _confirm(_sendPrompt(draft)) &&
                              mounted &&
                              _effectiveTransport != null) {
                            await _send(draft);
                          }
                        },
                  child: Text(t('確認送出', 'Review and send')),
                ),
              TextButton(
                onPressed: _busy
                    ? null
                    : () async {
                        if (await _confirm(
                              t('刪除本機回饋？', 'Delete local feedback?'),
                            ) &&
                            mounted) {
                          await _run(() => _store!.delete(draft.id));
                        }
                      },
                child: Text(t('刪除回饋', 'Delete feedback')),
              ),
            ],
          ),
      ],
    ),
  );
}
