import '../ui/screen_reader.dart';
import '../l10n/app_language.dart';

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../settings/app_settings.dart';
import '../tts/announcer.dart' show Speaker;
import '../tts/flutter_tts_speaker.dart';
import 'menu_controller.dart';
import 'menu_document.dart';
import 'reading_sections.dart';
import 'menu_reader.dart';
import 'smart_reading_service.dart';

/// 線上語音是哪一家（**廠商名**，讓句子自然接上「的線上語音服務」）。
///
/// 隱私說明必須點對名字：iOS 走 Apple 的語音服務，Android 走 Google 的。
///
/// 抽成頂層函數是為了**可測**：widget 測試若臨時改 `defaultTargetPlatform`，
/// 必須在測試體內復位（flutter_test 會在體尾檢查），很容易漏；
/// 純函數版本可以三個分支都直接斷言。
@visibleForTesting
String onlineVoiceVendorFor(TargetPlatform platform) => switch (platform) {
  TargetPlatform.iOS => 'Apple',
  TargetPlatform.android => 'Google',
  _ => '系統',
};

class MenuPage extends StatefulWidget {
  const MenuPage({
    super.key,
    required this.settings,
    required this.onBack,
    this.generalReading = false,
    this.reader,
    this.speaker,
    this.smartReading,
    this.currentImageBytes,
  });
  final AppSettings settings;
  final VoidCallback onBack;
  final bool generalReading;
  final MenuReader? reader;
  final Speaker? speaker;
  final SmartReadingService? smartReading;
  final Uint8List? Function()? currentImageBytes;
  @override
  State<MenuPage> createState() => _MenuPageState();
}

class _MenuPageState extends State<MenuPage> with WidgetsBindingObserver {
  late final MenuReadingController _menu = MenuReadingController(
    widget.reader ??
        NativeMenuReader(
          includeGeneral: widget.generalReading,
          settings: widget.settings,
        ),
  );
  late final Speaker _speaker =
      widget.speaker ??
      FlutterTtsSpeaker(speechRate: widget.settings.speechSpeed.rate);
  final _query = TextEditingController();
  final _smartQuery = TextEditingController();
  late final SmartReadingController? _smartController =
      widget.smartReading == null
      ? null
      : SmartReadingController(widget.smartReading!);
  final _searchFocus = FocusNode();
  bool _outputBusy = false, _foreground = true;
  AppLifecycleState? _lastLifecycle;
  int _speechGeneration = 0;
  String? _speechMessage;
  String? _pendingReadout;
  int _voiceGeneration = 0;
  int _visibleLimit = 30;
  late bool _showMenu = !widget.generalReading;
  String _word = '';
  String? _lastSection;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _menu.addListener(_changed);
    _smartController?.addListener(_changed);
    _smartQuery.addListener(_changed);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Flutter 回前景時會依序經過 paused → hidden → inactive → resumed。
    // 這個 hidden 是「正在回來」而不是「正在離開」。Android 系統相機返回時，
    // 原生端在 Flutter 回前景前已開始辨識（狀態不再是 acquiring），
    // 若把它當成離開而取消或清空待讀結果，辨識結果會被丟棄（2026-11-22 真機實測）。
    final returning =
        state == AppLifecycleState.hidden &&
        _lastLifecycle == AppLifecycleState.paused;
    _lastLifecycle = state;
    _foreground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      final pending = _pendingReadout;
      _pendingReadout = null;
      if (pending != null) unawaited(_say(pending, literal: true));
    } else {
      unawaited(_stop());
      // An iOS permission sheet uses inactive. Keep its eventual response until resumed.
      if (!returning &&
          (state == AppLifecycleState.paused ||
              state == AppLifecycleState.detached ||
              state == AppLifecycleState.hidden)) {
        _invalidateVoice();
        // Native camera/picker presentation can hide Flutter. iOS cancels a
        // pending acquisition on UIApplication.didEnterBackgroundNotification.
        // Do not dismiss its camera merely because Flutter became hidden.
        if (_menu.state != MenuState.acquiring) {
          unawaited(_menu.cancel());
          unawaited(_smartController?.invalidate());
        }
      }
    }
  }

  Future<void> _stop() async {
    ++_speechGeneration;
    _outputBusy = false;
    try {
      await _speaker.stop();
    } catch (_) {
      // A speech service failure must not block cancelling or taking a photo.
    }
    if (mounted) setState(() {});
  }

  Future<void> _say(String text, {bool literal = false}) async {
    if (!literal) text = context.tr(text);
    final stopping = _stop();
    final generation = _speechGeneration;
    await stopping;
    if (!mounted || generation != _speechGeneration) return;
    if (!_foreground) {
      _pendingReadout = text;
      return;
    }
    _outputBusy = true;
    try {
      if (MediaQuery.accessibleNavigationOf(context) &&
          MediaQuery.supportsAnnounceOf(context)) {
        await context.announceToScreenReader(text);
      } else {
        if (_speaker is FlutterTtsSpeaker) {
          final tts = _speaker;
          await tts.setSpeechRate(widget.settings.speechSpeed.rate);
          await tts.setAppLanguage(widget.settings.language);
          await tts.initialize();
          if (!mounted || generation != _speechGeneration) return;
          if (tts.resolvedLanguage == null) {
            throw StateError('speech unavailable');
          }
          _speechMessage =
              widget.settings.language == AppLanguage.english || tts.isCantonese
              ? null
              : '此裝置未提供粵語，正使用其他中文語音。';
        }
        _changed();
        await _speaker.speak(text);
      }
    } catch (_) {
      if (mounted && generation == _speechGeneration) {
        _speechMessage = '未能朗讀，可用 VoiceOver 或畫面查看結果。';
      }
    } finally {
      if (mounted && generation == _speechGeneration) {
        _outputBusy = false;
        setState(() {});
      }
    }
  }

  int _invalidateVoice() {
    _pendingReadout = null;
    return ++_voiceGeneration;
  }

  bool _voiceCurrent(int generation) =>
      mounted && generation == _voiceGeneration;

  Future<void> _read(MenuImageSource source) async {
    final generation = _invalidateVoice();
    await _stop();
    if (!_voiceCurrent(generation) || !_foreground) return;
    _query.clear();
    _smartQuery.clear();
    unawaited(_smartController?.invalidate());
    _word = '';
    _lastSection = null;
    _showMenu =
        !widget.generalReading ||
        source == MenuImageSource.scanner ||
        (source == MenuImageSource.guided && _showMenu);
    _visibleLimit = 30;
    FocusManager.instance.primaryFocus?.unfocus();
    await _menu.read(source);
    if (!_voiceCurrent(generation)) return;
    if (widget.generalReading) return;
    if (_menu.state == MenuState.failed ||
        _menu.document?.entries.isEmpty == true) {
      await _say(_menu.message);
    } else if (_menu.document?.warnings.isNotEmpty == true) {
      await _say(_menu.document!.warnings.join(' '));
    }
  }

  Future<void> _voice({bool allowNetwork = false}) async {
    final generation = _invalidateVoice();
    await _stop();
    if (!_voiceCurrent(generation) || !_foreground) return;
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      final query = await _menu.listen(allowNetwork: allowNetwork);
      if (!_voiceCurrent(generation)) return;
      if (query != null) {
        _query.text = query;
        _visibleLimit = 30;
      }
      final readout = _menu.voiceReadout;
      if (readout != null) await _say(readout);
    } on MenuFailure catch (e) {
      if (!mounted || e.code != 'offline_speech_unavailable') return;
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: AppText('使用 ${_onlineVoiceVendor()} 線上語音搜尋？'),
          content: AppText(
            '這部手機未提供離線粵語辨識。選擇繼續後，這次錄音可能由 ${_onlineVoiceVendor()} 的線上語音服務處理，需要網絡。菜單照片不會傳送到該服務。你亦可取消，直接輸入菜式。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const AppText('取消，改用文字'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const AppText('這次使用線上語音'),
            ),
          ],
        ),
      );
      if (yes == true && mounted) await _voice(allowNetwork: true);
    }
  }

  static String _onlineVoiceVendor() => onlineVoiceVendorFor(defaultTargetPlatform);

  /// 這個平台不支援菜單閱讀時，要說出**為什麼**與**在哪些平台可用**。
  static String _unsupportedReason(bool generalReading) =>
      switch (defaultTargetPlatform) {
    TargetPlatform.iOS => generalReading
        ? '閱讀文字支援 iOS 16 或以上的 iPhone。'
        : '菜單閱讀在 iPhone 需要 iOS 16 或以上。',
    TargetPlatform.android => '這部 Android 裝置未提供可用的文字辨識服務。',
    _ => '文字及菜單閱讀目前支援 iPhone 與 Android。',
  };

  Widget _reviewPrices(MenuEntry entry) {
    final english = widget.settings.language == AppLanguage.english;
    final label = english ? 'Read price markings on this row' : '讀出同一行嘅價錢標記';
    final amounts = entry.unpairedPrices.join(english ? ', ' : '、');
    return OutlinedButton(
      onPressed: _menu.busy
          ? null
          : () => _say(
              english
                  ? 'Price unconfirmed. On the same row as ${entry.name}, I read $amounts. Check the original or retake the photo.'
                  : '未能確認價錢。喺${entry.name}同一行讀到$amounts。請核對原文或重拍。',
              literal: true,
            ),
      child: Text(label, semanticsLabel: '$label ${entry.name}'),
    );
  }

  void _search() {
    _invalidateVoice();
    _visibleLimit = 30;
    _menu.search(_query.text);
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(_say(_menu.searchReadout));
  }

  Future<void> _submitSmartReading(MenuDocument document) async {
    final controller = _smartController;
    if (controller == null || controller.busy) return;
    final generation = _invalidateVoice();
    await _stop();
    if (!_voiceCurrent(generation) || !_foreground) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final res = await controller.submit(
      imageBytes: widget.currentImageBytes?.call(),
      question: _smartQuery.text,
      offlineDocument: document,
    );
    if (!_voiceCurrent(generation) || res == null) return;
    await _say(res.answer, literal: true);
  }

  Widget _smartReadingBar(MenuDocument document) {
    final controller = _smartController!;
    final hasQuestion = _smartQuery.text.trim().isNotEmpty;
    final actionLabel = hasQuestion ? '送出問題' : '完整朗讀';
    final res = controller.result;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('smart-reading-input'),
                controller: _smartQuery,
                enabled: !controller.busy,
                decoration: InputDecoration(
                  labelText: context.tr('智能閱讀問題（留空即完整朗讀）'),
                  border: const OutlineInputBorder(),
                ),
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _submitSmartReading(document),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              key: const ValueKey('smart-reading-submit'),
              onPressed: controller.busy
                  ? null
                  : () => _submitSmartReading(document),
              tooltip: context.tr(actionLabel),
              icon: const Icon(Icons.arrow_upward),
            ),
          ],
        ),
        if (controller.busy) const LinearProgressIndicator(),
        if (controller.error != null) ...[
          const SizedBox(height: 8),
          AppText(controller.error!),
        ],
        if (res != null) ...[
          const SizedBox(height: 8),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (res.isOfflineFallback)
                    const AppText('離線本機 OCR 朗讀（非雲端 AI）'),
                  if (res.truncated)
                    const AppText('內容可能未完整，請重拍或分段再問。'),
                  if (res.uncertain)
                    const AppText('部分內容或價錢未能確認，請核對原文。'),
                  AppText(res.answer),
                  if (res.citations.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    for (final c in res.citations) Text('依據：$c'),
                  ],
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 12),
      ],
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _menu.removeListener(_changed);
    _smartController?.removeListener(_changed);
    _smartController?.dispose();
    _smartQuery.removeListener(_changed);
    _smartQuery.dispose();
    _menu.dispose();
    unawaited(_speaker.stop());
    _query.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  String _readingStatus(MenuDocument? document) {
    if (_menu.state == MenuState.acquiring) return '正在開啟相機或相簿。';
    if (_menu.state == MenuState.recognizing) return '正在手機上辨識文字。';
    if (_menu.state == MenuState.failed) return _menu.message;
    if (document == null) return '拍攝或選取一張照片。拍攝時將鏡頭對準文字，保持平穩，避免反光。';
    if (document.readingLines.isEmpty) return '暫未讀到文字，請重拍或選另一張照片。';
    return '辨識完成。請選擇要讀出的文字。';
  }

  Future<void> _findWord(MenuDocument document) async {
    await _stop();
    if (!mounted || !_foreground || document != _menu.document) return;
    var draft = _word;
    final word = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const AppText('找字詞'),
        content: TextFormField(
          autofocus: true,
          initialValue: draft,
          decoration: InputDecoration(labelText: ctx.tr('輸入要找的字詞')),
          textInputAction: TextInputAction.search,
          onChanged: (value) => draft = value,
          onFieldSubmitted: (value) => Navigator.pop(ctx, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, draft),
            child: const AppText('搜尋'),
          ),
        ],
      ),
    );
    if (!mounted ||
        !_foreground ||
        word == null ||
        document != _menu.document) {
      return;
    }
    setState(() {
      _word = word.trim();
      _visibleLimit = 30;
    });
    if (_word.isNotEmpty) {
      final count = _matchingLines(document.readingLines).length;
      final message = count == 0
          ? context.tr('找不到相符字詞。')
          : '${context.tr('相符段落數目')}: $count';
      await _say(message, literal: true);
    }
  }

  List<MenuLine> _matchingLines(List<MenuLine> lines) {
    final query = _word.trim().toLowerCase();
    return query.isEmpty
        ? lines
        : lines
              .where((line) => line.text.toLowerCase().contains(query))
              .toList();
  }

  Future<void> _readSection(String text) {
    setState(() => _lastSection = text);
    return _say(text, literal: true);
  }

  VoidCallback? _captureAction(MenuImageSource source) =>
      _menu.reader.supported && !_menu.busy ? () => _read(source) : null;

  List<Widget> _readingResults(
    ({List<MenuLine> lines, bool uncertainOrder}) result,
  ) {
    final matches = _matchingLines(result.lines);
    return [
      if (result.lines.isNotEmpty) ...[
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(60)),
          onPressed: () {
            final directions = labelDirections(
              result.lines,
              uncertainOrder: result.uncertainOrder,
            );
            final text = directions == null
                ? context.tr('未能確認用法段落，請近距離重拍標籤。')
                : '${context.tr('用法段落可讀到的原文')}: $directions';
            unawaited(_readSection(text));
          },
          icon: const Icon(Icons.record_voice_over),
          label: const AppText('讀出用法'),
        ),
        if (_word.isNotEmpty)
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(56),
            ),
            onPressed: () => setState(() {
              _word = '';
              _visibleLimit = 30;
            }),
            child: Text('${context.tr('清除搜尋')} · $_word'),
          ),
        if (_lastSection case final text?)
          TextButton(
            onPressed: () => _say(text, literal: true),
            child: const AppText('重讀上一段'),
          ),
        if (matches.isEmpty) const AppText('找不到相符字詞。'),
        for (final line in matches.take(_visibleLimit))
          Card(
            child: ListTile(
              title: Text(line.text),
              subtitle: AppText(line.confidence < .5 ? '文字待核對' : '讀出此段'),
              onTap: () => _readSection(line.text),
            ),
          ),
        if (matches.length > _visibleLimit)
          OutlinedButton(
            onPressed: () => setState(() => _visibleLimit += 30),
            child: const AppText('顯示更多文字'),
          ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final document = _menu.document;
    final results = _menu.results;
    final reading = widget.generalReading && !_showMenu;
    final sections = reading && document != null
        ? readingSections(document.readingLines)
        : null;
    final status = [
      if (reading) _readingStatus(document) else _menu.message,
      if (sections != null &&
          sections.lines.isNotEmpty &&
          document != null) ...[
        if (document.readingLimited ||
            document.truncated ||
            document.warnings.isNotEmpty ||
            sections.lines.any((line) => line.confidence < .5))
          '可能只讀到部分文字，可查看現有內容或重拍。',
        if (sections.uncertainOrder) '版面次序待核對，請逐區閱讀。',
      ],
    ];
    return Scaffold(
      appBar: AppBar(
        title: AppText(widget.generalReading ? '閱讀文字' : '菜單閱讀'),
        leading: BackButton(onPressed: widget.onBack),
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (reading &&
                  document != null &&
                  document.readingLines.isNotEmpty) ...[
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(60),
                  ),
                  onPressed: _menu.busy ? null : () => _findWord(document),
                  icon: const Icon(Icons.search),
                  label: const AppText('找字詞'),
                ),
                const SizedBox(height: 8),
              ],
              if (widget.generalReading && document != null)
                OutlinedButton(
                  onPressed: _menu.busy
                      ? null
                      : () {
                          _pendingReadout = null;
                          unawaited(_stop());
                          setState(() {
                            _showMenu = !_showMenu;
                            _visibleLimit = 30;
                          });
                        },
                  child: AppText(_showMenu ? '返回文字結果' : '菜單查價'),
                ),
              OutlinedButton.icon(
                onPressed: _outputBusy ? _stop : null,
                icon: const Icon(Icons.stop_circle_outlined),
                label: const AppText('停止 App 朗讀'),
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(
        child: ListView(
          key: const ValueKey('menu-page'),
          padding: const EdgeInsets.all(20),
          children: [
            if (!widget.generalReading)
              const AppText('先拍攝菜單，再講「我想食牛腩飯」。App 會搜尋已辨識文字，讀出可確認的標示價錢。'),
            const SizedBox(height: 12),
            if (!_menu.reader.supported)
              AppText(_unsupportedReason(widget.generalReading)),
            Semantics(
              key: const ValueKey('menu-status'),
              liveRegion: reading,
              excludeSemantics: true,
              label: status.map(context.tr).join(' '),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [for (final line in status) AppText(line)],
              ),
            ),
            if (_speechMessage != null) AppText(_speechMessage!),
            if (_menu.state == MenuState.listening) ...[
              const SizedBox(height: 12),
              AppText(
                _menu.partial.isEmpty
                    ? '正在聆聽，只在這次搜尋錄音。'
                    : '聽到：${_menu.partial}',
              ),
              FilledButton.icon(
                onPressed: () => _menu.reader.finishListening(),
                icon: const Icon(Icons.done),
                label: const AppText('提早完成這次輸入'),
              ),
            ],
            if (_menu.busy)
              OutlinedButton(
                onPressed: () async {
                  _invalidateVoice();
                  final cancelling = _menu.cancel();
                  final smartCancelling = _smartController?.invalidate();
                  await _stop();
                  await cancelling;
                  await smartCancelling;
                },
                child: const AppText('取消目前操作'),
              ),
            const SizedBox(height: 12),
            FilledButton.icon(
              key: const ValueKey('capture-menu'),
              onPressed: _captureAction(MenuImageSource.camera),
              icon: const Icon(Icons.document_scanner_outlined),
              label: AppText(
                widget.generalReading
                    ? (document == null ? '拍攝文字' : '重新拍攝文字')
                    : (document == null ? '拍攝菜單' : '重新拍攝菜單'),
              ),
            ),
            const SizedBox(height: 8),
            if (_menu.reader.supported) ...[
              OutlinedButton.icon(
                key: const ValueKey('guided-capture-menu'),
                onPressed: _captureAction(MenuImageSource.guided),
                icon: const Icon(Icons.record_voice_over_outlined),
                label: const AppText('語音取景拍攝'),
              ),
              const SizedBox(height: 8),
            ],
            OutlinedButton.icon(
              onPressed: _captureAction(MenuImageSource.library),
              icon: const Icon(Icons.photo_library_outlined),
              label: AppText(widget.generalReading ? '選取照片' : '選取一張菜單照片'),
            ),
            if (_showMenu)
              TextButton(
                key: const ValueKey('scan-menu'),
                onPressed: _captureAction(MenuImageSource.scanner),
                child: const AppText('文件掃描（選用，可拍多頁）'),
              ),
            if (!widget.generalReading)
              const AppText(
                '拍攝時將菜單文字放入鏡頭，盡量保持平穩及避免反光。密集菜單可近距離分區拍攝。使用系統相機拍照，再選擇使用照片；照片只用於本次讀字，不加入訓練上傳。',
              ),
            if (widget.generalReading && document != null) ...[
              if (!_showMenu && _smartController != null)
                _smartReadingBar(document),
              if (sections != null) ..._readingResults(sections),
              if (_showMenu && document.menuUnavailable)
                const AppText('部分菜單內容未能辨識。'),
            ],
            if (document != null && _showMenu) ...[
              const SizedBox(height: 20),
              FilledButton.icon(
                key: const ValueKey('voice-menu-search'),
                onPressed: _menu.canSearch ? () => _voice() : null,
                icon: const Icon(Icons.mic_none),
                label: const AppText('語音搜尋菜式'),
              ),
              const SizedBox(height: 12),
              const ExcludeSemantics(child: AppText('想食的菜式')),
              const SizedBox(height: 8),
              Semantics(
                label: context.tr('想食的菜式'),
                child: TextField(
                  controller: _query,
                  focusNode: _searchFocus,
                  enabled: _menu.canSearch,
                  decoration: InputDecoration(
                    hintText: context.tr('例如：牛腩飯'),
                    border: OutlineInputBorder(),
                  ),
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _menu.canSearch ? _search : null,
                child: const AppText('文字搜尋'),
              ),
              TextButton(
                onPressed: !_menu.busy
                    ? () {
                        _query.clear();
                        _menu.search('');
                      }
                    : null,
                child: const AppText('清除搜尋，返回全部分類'),
              ),
              Semantics(
                header: true,
                child: AppText(
                  '菜單分類',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final section in [null, ...document.sections])
                    ChoiceChip(
                      label: section == null
                          ? const AppText('全部')
                          : Text(section),
                      selected: _menu.section == section,
                      onSelected: _menu.busy
                          ? null
                          : (_) => _menu.selectSection(section),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              AppText('目前 ${results.length} 項。分類及價錢按照片文字整理，多欄或反光可能影響配對。'),
              if (results.isEmpty) const AppText('呢次辨識結果搵唔到相符內容，可修改搜尋或重拍。'),
              ...results
                  .take(_visibleLimit)
                  .map(
                    (entry) => Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            AppText(
                              entry.text,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            AppText(
                              '第 ${entry.page} 頁 · ${entry.section}${entry.uncertain ? " · 文字待核對" : ""}',
                            ),
                            if (entry.prices.isEmpty) const AppText('未能確認價錢'),
                            if (entry.unpairedPrices.isNotEmpty)
                              _reviewPrices(entry),
                            OutlinedButton(
                              onPressed: _menu.busy
                                  ? null
                                  : () => _say(entry.spoken),
                              child: AppText('重播 ${entry.name}'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              if (results.length > _visibleLimit)
                OutlinedButton(
                  onPressed: () => setState(() => _visibleLimit += 30),
                  child: const AppText('顯示更多菜單內容'),
                ),
              TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    scrollable: true,
                    title: const AppText('菜單辨識原文'),
                    content: SelectableText(document.original),
                    actions: [
                      TextButton(
                        onPressed: () async {
                          await Clipboard.setData(
                            ClipboardData(text: document.diagnostics),
                          );
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: AppText('已複製辨識排查資料。')),
                            );
                          }
                        },
                        child: const AppText('複製排查資料'),
                      ),
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const AppText('關閉'),
                      ),
                    ],
                  ),
                ),
                child: const AppText('查看辨識原文'),
              ),
            ],
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}
