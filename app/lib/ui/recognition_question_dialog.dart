import 'dart:async';

import 'package:flutter/material.dart';

import '../menu/menu_reader.dart';
import '../vision/frame_region.dart';
import '../vision/recognition_question.dart';

class RecognitionQuestionDialog extends StatefulWidget {
  const RecognitionQuestionDialog({
    super.key,
    required this.english,
    required this.voiceAvailable,
  });
  final bool english, voiceAvailable;

  @override
  State<RecognitionQuestionDialog> createState() => _QuestionState();
}

class _QuestionState extends State<RecognitionQuestionDialog>
    with WidgetsBindingObserver {
  final _input = TextEditingController();
  NativeMenuReader? _reader;
  String? _status;
  bool _busy = false;
  int _request = 0;
  String t(String zh, String en) => widget.english ? en : zh;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _busy) _cancel();
  }

  void _cancel() {
    ++_request;
    unawaited(_reader?.cancel());
    setState(() {
      _busy = false;
      _status = t(
        '已停止收音，可再試或用按鍵。',
        'Listening stopped. Retry or use the buttons.',
      );
    });
  }

  void _submit(String text) {
    final question = RecognitionQuestion.parse(text);
    if (question != null) {
      Navigator.pop(context, question);
    } else {
      setState(
        () => _status = t(
          '未能理解。試講「左邊有咩」或「垃圾桶喺邊」。',
          'Try “What is on the left?” or “Where is the bin?”',
        ),
      );
    }
  }

  Future<void> _listen() async {
    final id = ++_request;
    bool current() =>
        mounted && id == _request && ModalRoute.of(context)?.isCurrent == true;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _status = t('準備收音…', 'Preparing microphone…');
    });
    try {
      final reader = _reader ??= NativeMenuReader();
      final result = await reader.listen(
        allowNetwork: false,
        onPartial: (_) {},
        onPhase: (phase) {
          if (current() && phase == MenuSpeechPhase.listening) {
            setState(() => _status = t('請用廣東話提問。', 'Ask in Cantonese now.'));
          }
        },
      );
      if (!current()) return;
      setState(() => _busy = false);
      if (result.outcome == MenuSpeechOutcome.finalText) {
        _submit(result.text);
      } else {
        setState(
          () => _status = t(
            '未聽清楚，請再試或用按鍵。',
            'No clear question. Retry or use the buttons.',
          ),
        );
      }
    } catch (_) {
      if (!current()) return;
      setState(() {
        _busy = false;
        _status = t(
          '未能使用離線粵語辨識，請檢查權限或用按鍵。',
          'Offline Cantonese unavailable. Check permissions or use the buttons.',
        );
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_busy) unawaited(_reader?.cancel());
    _reader?.dispose();
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(t('問一下', 'Ask')),
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          t(
            '只查詢相機畫面物件，最多三項。位置唔代表行走方向。',
            'Up to three objects in the camera image. Positions do not indicate where to walk.',
          ),
        ),
        if (_status != null) Semantics(liveRegion: true, child: Text(_status!)),
        if (widget.voiceAvailable)
          FilledButton.icon(
            onPressed: _busy ? _cancel : _listen,
            icon: Icon(_busy ? Icons.stop : Icons.mic),
            label: Text(
              _busy
                  ? t('停止收音', 'Cancel listening')
                  : t('粵語提問（離線）', 'Ask in Cantonese (offline)'),
            ),
          ),
        if (!_busy) ...[
          for (final region in [
            FrameRegion.left,
            FrameRegion.center,
            FrameRegion.right,
          ])
            OutlinedButton(
              onPressed: () =>
                  Navigator.pop(context, RecognitionQuestion(region: region)),
              child: Text(switch (region) {
                FrameRegion.left => t('左邊有咩？', 'What’s on the left?'),
                FrameRegion.right => t('右邊有咩？', 'What’s on the right?'),
                _ => t('中間有咩？', 'What’s in the centre?'),
              }),
            ),
          TextField(
            controller: _input,
            maxLength: 120,
            textInputAction: TextInputAction.send,
            onSubmitted: _submit,
            decoration: InputDecoration(
              labelText: t('文字提問', 'Type a question'),
              hintText: t('垃圾桶喺邊？', 'Where is the bin?'),
            ),
          ),
          FilledButton(
            onPressed: () => _submit(_input.text),
            child: Text(t('查詢', 'Ask now')),
          ),
        ],
      ],
    ),
    actions: [
      TextButton(
        onPressed: () {
          if (_busy) _cancel();
          Navigator.pop(context);
        },
        child: Text(t('返回辨識', 'Back to recognition')),
      ),
    ],
  );
}
