import '../ui/screen_reader.dart';
import '../l10n/app_language.dart';
import '../feedback/feedback_page.dart';
import '../feedback/feedback_trace.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../mall/mall_page.dart' show MallPlan;
import '../menu/menu_reader.dart';
import '../settings/app_settings.dart';
import '../tts/announcer.dart';
import '../tts/flutter_tts_speaker.dart';
import '../tts/speech_coordinator.dart';
import '../vision/recognition_session.dart';
import '../vision/vision_source.dart';
import '../vision/platform_vision.dart';
import 'navigation_camera_preview.dart';
import '../vision/result_summary.dart';
import 'destination_store.dart';
import 'navigation_controller.dart';
import 'navigation_models.dart';
import 'navigation_help.dart';
import 'navigation_services.dart';
import 'osm_route_map.dart';
import 'platform_navigation.dart';

enum _EndChoice { finish, indoor }

class NavigationPage extends StatefulWidget {
  const NavigationPage({
    super.key,
    required this.settings,
    this.controller,
    this.speech,
    this.speaker,
    this.mapBuilder,
    this.onTaskChanged,
    this.chooseIndoor,
    this.onIndoor,
    this.visionFactory,
    this.speechSuspended = false,
    this.onBack,
  });
  final VoidCallback? onBack;
  final Future<MallPlan?> Function()? chooseIndoor;
  final ValueChanged<MallPlan?>? onIndoor;
  final AppSettings settings;
  final NavigationController? controller;
  final SpeechInputService? speech;
  final Speaker? speaker;
  final Widget Function(WalkingRoute?, Place?)? mapBuilder;
  final ValueChanged<bool>? onTaskChanged;
  final VisionSource Function()? visionFactory;
  final bool speechSuspended;
  @override
  State<NavigationPage> createState() => _NavigationPageState();
}

class _NavigationPageState extends State<NavigationPage>
    with WidgetsBindingObserver {
  late final _platform = NavigationPlatform.create();
  late final _nav =
      widget.controller ??
      NavigationController(
        searchService: _platform.searchService,
        routeService: _platform.routeService,
        location: _platform.locationService,
        store: SecureDestinationStore(),
        clock: navigationNow,
      );
  late final _speech = widget.speech ?? _platform.speech;
  late final Speaker _speaker =
      widget.speaker ??
      FlutterTtsSpeaker(
        speechRate: widget.settings.speechSpeed.rate,
        onPlaybackEvent: _feedback.playback,
      );
  late final _feedback = FeedbackTrace(widget.settings, 'outdoorNavigation');
  final _query = TextEditingController();
  int _outputGeneration = 0, _voiceGeneration = 0, _lastAnnouncement = 0;
  int _backendGeneration = 0;
  bool _foreground = true, _listening = false;
  bool _confirmingEnd = false;
  MallPlan? _indoor;
  Place? _plannedFor;
  bool _recognize = false;
  late final SpeechCoordinator _voiceOutput;
  late final RecognitionSession _recognition;
  String? _speechStatus, _pending;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _voiceOutput = SpeechCoordinator(_NavigationOutput(this));
    _recognition = RecognitionSession(
      speakObjects: () => widget.settings.objectSpeech,
      createSource: widget.visionFactory ?? () => PlatformVision(),
      announcer: Announcer(
        speaker: _voiceOutput.channel(SpeechChannel.environment),
        minSpeakScore: widget.settings.speakThreshold,
      ),
    )..addListener(_visionChanged);
    _nav.addListener(_changed);
    widget.settings.addListener(_settingsChanged);
    unawaited(_nav.initialize());
  }

  String? _cameraNotice;
  void _visionChanged() {
    if (!mounted) return;
    if (!_recognition.ready || _recognition.frame == null) {
      unawaited(_voiceOutput.stop(SpeechChannel.environment));
    }
    _cameraNotice = _recognition.failureNotice;
    _announceCameraNotice();
    setState(() {});
  }

  void _announceCameraNotice() {
    final notice = _cameraNotice;
    if (notice == null ||
        _blocked ||
        _voiceOutput.owner == SpeechChannel.navigation) {
      return;
    }
    _cameraNotice = null;
    unawaited(
      _voiceOutput.speakStatus(
        notice,
        isCurrent: () =>
            mounted && !_blocked && _recognition.failureNotice == notice,
      ),
    );
  }

  bool get _blocked =>
      !_foreground || _listening || _confirmingEnd || widget.speechSuspended;
  void _syncRecognition() {
    unawaited(_voiceOutput.suspend(_blocked));
    final running =
        _recognize &&
        !_blocked &&
        (_nav.state == NavigationState.navigating ||
            _nav.state == NavigationState.nearby);
    if (!running) unawaited(_voiceOutput.stop(SpeechChannel.environment));
    unawaited(_recognition.setRunning(running));
  }

  @override
  void didUpdateWidget(covariant NavigationPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.speechSuspended != widget.speechSuspended) {
      ++_outputGeneration;
      _syncRecognition();
    }
  }

  void _settingsChanged() {
    _recognition.announcer.minSpeakScore = widget.settings.speakThreshold;
    if (!widget.settings.objectSpeech) {
      _recognition.announcer.enabled = false;
      unawaited(_voiceOutput.stopOwned(SpeechChannel.environment));
    }
    if (mounted) setState(() {});
  }

  void _changed() {
    if (!mounted) return;
    if (!identical(_nav.destination, _plannedFor)) {
      _plannedFor = null;
      _indoor = null;
    }
    if (widget.settings.feedbackEnabled && _nav.hasTask) {
      final fix = _nav.fix;
      _feedback.context = {
        if (fix != null &&
            fix.usable(navigationNow(), const NavigationRules())) ...{
          'lat': fix.coordinate.latitude,
          'lng': fix.coordinate.longitude,
          'accuracy': fix.accuracy,
        },
        'state': _nav.state.name,
        if (_nav.state == NavigationState.navigating)
          'segment': _nav.progress?.stepIndex,
      };
      _feedback.event('navigation');
    }
    widget.onTaskChanged?.call(_nav.hasTask);
    _syncRecognition();
    if (_lastAnnouncement != _nav.announcementId) {
      _lastAnnouncement = _nav.announcementId;
      final text = _nav.announcement;
      if (text != null && !_blocked) {
        unawaited(_say(_nav.canConfirmEntrance ? _entrancePrompt(text) : text));
      }
    }
    setState(() {});
  }

  Future<void> _stop() async {
    ++_outputGeneration;
    await _voiceOutput.stop();
  }

  Future<void> _say(String text) async {
    _feedback.queue(context.tr(text));
    final stopping = _stop();
    final generation = _outputGeneration;
    await stopping;
    if (!mounted || generation != _outputGeneration || _listening) return;
    if (!_foreground) {
      _pending = text;
      return;
    }
    await _voiceOutput.channel(SpeechChannel.navigation).speak(text);
    if (mounted) _announceCameraNotice();
  }

  Future<void> _outputSpeak(String text) async {
    if (!mounted || _blocked) return;
    final generation = _backendGeneration;
    text = context.tr(text);
    try {
      if (MediaQuery.accessibleNavigationOf(context)) {
        _feedback.submitted(text, voiceOver: true);
        await context.announceToScreenReader(text);
      } else {
        final tts = _speaker;
        if (tts is FlutterTtsSpeaker) {
          await tts.setSpeechRate(widget.settings.speechSpeed.rate);
          await tts.setAppLanguage(widget.settings.language);
          await tts.initialize();
          if (!mounted || generation != _backendGeneration || _blocked) {
            return;
          }
          if (tts.resolvedLanguage == null) throw StateError('tts unavailable');
          if (widget.settings.language == AppLanguage.chinese &&
              !tts.isCantonese) {
            setState(() => _speechStatus = '此裝置未提供粵語，正使用其他中文語音。');
          }
        }
        _feedback.submitted(text, voiceOver: false);
        await _speaker.speak(text);
      }
    } catch (_) {
      if (mounted) setState(() => _speechStatus = '未能朗讀，可用讀屏或畫面查看指示。');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _feedback.clear();
    }
    _syncRecognition();
    if (state == AppLifecycleState.resumed) {
      _nav.foreground();
      final text = _pending;
      _pending = null;
      if (text != null) unawaited(_say(text));
    } else {
      unawaited(_stop());
      if (state == AppLifecycleState.paused ||
          state == AppLifecycleState.hidden ||
          state == AppLifecycleState.detached) {
        _pending = null;
        ++_voiceGeneration;
        _listening = false;
        unawaited(_speech.cancel());
        unawaited(_nav.pause(background: true));
      }
    }
  }

  Future<void> _voice({bool allowNetwork = false}) async {
    final generation = ++_voiceGeneration;
    await _stop();
    if (!mounted || generation != _voiceGeneration) return;
    setState(() {
      _listening = true;
      _speechStatus = '正在準備咪高峰，震動後請講出目的地。';
    });
    _syncRecognition();
    try {
      final result = await _speech.listen(
        allowNetwork: allowNetwork,
        onPartial: (text) {
          if (mounted && generation == _voiceGeneration) {
            setState(() => _query.text = text);
          }
        },
        onPhase: (phase) {
          if (mounted && generation == _voiceGeneration) {
            setState(
              () => _speechStatus = switch (phase) {
                MenuSpeechPhase.preparing => '正在準備咪高峰。',
                MenuSpeechPhase.listening => '正在聆聽，講完稍停便會搜尋。',
                MenuSpeechPhase.finishing => '正在整理語音。',
              },
            );
          }
        },
      );
      if (!mounted || generation != _voiceGeneration) return;
      setState(() => _listening = false);
      _syncRecognition();
      if (result.outcome == MenuSpeechOutcome.cancelled) return;
      if (result.text.trim().isEmpty) {
        await _say('未聽清楚，請重試或輸入目的地。');
        return;
      }
      _query.text = destinationQuery(result.text);
      await _search(_query.text);
    } on MenuFailure catch (e) {
      if (!mounted || generation != _voiceGeneration) return;
      setState(() {
        _listening = false;
        _speechStatus = e.message;
      });
      // Keep recognition silent while the online-speech consent is shown.
      if (e.code == 'offline_speech_unavailable') {
        final agreed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const AppText('使用線上語音辨識？'),
            content: const AppText(
              '此裝置未提供可確認的離線粵語收音。系統語音服務可能經網絡處理你的聲音；也可以用文字搜尋。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const AppText('使用文字'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const AppText('同意這次使用'),
              ),
            ],
          ),
        );
        _syncRecognition();
        if (agreed == true && mounted && generation == _voiceGeneration) {
          await _voice(allowNetwork: true);
        }
      } else {
        _syncRecognition();
        await _say(e.message);
      }
    } catch (_) {
      if (mounted && generation == _voiceGeneration) {
        setState(() {
          _listening = false;
          _speechStatus = '未能收音，請用文字搜尋。';
        });
        _syncRecognition();
      }
    }
  }

  Future<String?> _name(String initial) async {
    var name = initial;
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const AppText('收藏名稱'),
        content: TextFormField(
          initialValue: initial,
          onChanged: (value) => name = value,
          maxLength: 80,
          decoration: InputDecoration(labelText: context.tr('請輸入收藏名稱')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, name),
            child: const AppText('儲存'),
          ),
        ],
      ),
    );
    return result;
  }

  String _entrancePrompt(String fallback) {
    if (widget.onIndoor == null) return fallback;
    return [
      context.tr('已接近目的地，請自行確認入口。'),
      if (_indoor case final plan?) plan.summary,
      context.tr('按「核對入口或結束」可接續室內導航。'),
    ].join(' ');
  }

  String _repeatInstruction() => _nav.canConfirmEntrance
      ? _entrancePrompt(_nav.nextInstruction())
      : _nav.nextInstruction();

  Future<void> _planIndoor() async {
    final place = _nav.destination;
    if (place == null || _nav.state != NavigationState.preview) return;
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(_stop());
    final plan = await widget.chooseIndoor!();
    if (!mounted || plan == null || !identical(_nav.destination, place)) return;
    setState(() {
      _plannedFor = place;
      _indoor = plan;
    });
  }

  Future<void> _end() async {
    if (_confirmingEnd) return;
    _confirmingEnd = true;
    _syncRecognition();
    unawaited(_stop());
    final session = _nav.session;
    final offerIndoor = widget.onIndoor != null && _nav.canConfirmEntrance;
    bool validEntrance() =>
        offerIndoor &&
        identical(session, _nav.session) &&
        _nav.canConfirmEntrance;
    final choice = await showDialog<_EndChoice>(
      context: context,
      builder: (context) => ListenableBuilder(
        listenable: _nav,
        builder: (context, _) => AlertDialog(
          scrollable: true,
          title: const AppText('結束導航？'),
          content: !offerIndoor
              ? null
              : Semantics(
                  liveRegion: true,
                  child: validEntrance()
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const AppText('請自行核對商場入口。接續室內導航會結束戶外導航，再核對起點及面向。'),
                            if (_indoor case final plan?) Text(plan.summary),
                          ],
                        )
                      : const AppText('未能確認仍在目的地附近，暫時不能接續室內導航。'),
                ),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context),
              child: const AppText('繼續導航'),
            ),
            if (validEntrance())
              FilledButton(
                onPressed: () => Navigator.pop(context, _EndChoice.indoor),
                child: const AppText('已核對入口，接續室內導航'),
              ),
            FilledButton(
              onPressed: () => Navigator.pop(context, _EndChoice.finish),
              child: const AppText('確認結束'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    final indoor = choice == _EndChoice.indoor;
    final plan = _indoor;
    var finished = false;
    try {
      if (choice != null && (!indoor || (_foreground && validEntrance()))) {
        // Keep recognition suspended through teardown. Cancelling is the only
        // path that may resume the outdoor camera.
        await Future.wait([
          _stop(),
          _recognition.setRunning(false),
          _nav.end(),
        ]);
        finished = true;
      }
    } finally {
      _confirmingEnd = false;
      if (mounted) _syncRecognition();
    }
    if (!mounted || !_foreground) return;
    if (finished) {
      if (indoor &&
          _nav.state == NavigationState.idle &&
          ModalRoute.of(context)?.isCurrent == true) {
        widget.onIndoor?.call(plan);
      }
    } else if (_nav.hasTask) {
      await _say(_repeatInstruction());
    }
  }

  Future<void> _privacy() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const AppText('導航服務說明'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppText(
              _nav.searchService.provider == MapProvider.osm
                  ? '搜尋及路線查詢會把查詢字詞、起點和目的地傳送至 OpenStreetMap（Nominatim／OSRM 免費開源服務），毋須 Google Maps API 金鑰；本 App 不保存行走軌跡。收藏只保存在此手機。步行路線的樓梯、升降機及入口未經實地核實。'
                  : '搜尋及路線查詢會把查詢字詞、起點和目的地傳送至 Apple 或 Google。Android 路線會經本專案的代理服務；不保存行走軌跡。收藏只保存在此手機。步行路線的樓梯、升降機及入口未經實地核實。',
            ),
            TextButton(
              onPressed: () => launchUrl(
                Uri.parse('https://maps.google.com/help/terms_maps/'),
              ),
              child: const AppText('Google Maps 使用條款'),
            ),
            TextButton(
              onPressed: () =>
                  launchUrl(Uri.parse('https://policies.google.com/privacy')),
              child: const AppText('Google 私隱政策'),
            ),
            if (const String.fromEnvironment('NAVIGATION_PRIVACY_URL')
                .isNotEmpty)
              TextButton(
                onPressed: () => launchUrl(
                  Uri.parse(
                    const String.fromEnvironment('NAVIGATION_PRIVACY_URL'),
                  ),
                ),
                child: const AppText('領路通導航私隱政策'),
              ),
            if (const String.fromEnvironment('NAVIGATION_TERMS_URL').isNotEmpty)
              TextButton(
                onPressed: () => launchUrl(
                  Uri.parse(
                    const String.fromEnvironment('NAVIGATION_TERMS_URL'),
                  ),
                ),
                child: const AppText('領路通導航使用條款'),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const AppText('關閉'),
        ),
      ],
    ),
  );
  @override
  void dispose() {
    widget.settings.removeListener(_settingsChanged);
    _feedback.dispose();
    WidgetsBinding.instance.removeObserver(this);
    ++_voiceGeneration;
    _pending = null;
    _nav.removeListener(_changed);
    _recognition.removeListener(_visionChanged);
    _recognition.dispose();
    _nav.dispose();
    unawaited(_stop());
    unawaited(_speech.cancel());
    _speech.dispose();
    _query.dispose();
    super.dispose();
  }

  Widget _button(String text, VoidCallback? action, {bool primary = false}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: primary
            ? FilledButton(
                onPressed: action,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(56),
                ),
                child: AppText(text),
              )
            : OutlinedButton(
                onPressed: action,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(56),
                ),
                child: AppText(text),
              ),
      );

  bool get _canChooseDestination => !_nav.busy && !_listening;

  VoidCallback? _destinationTap(VoidCallback select) {
    if (!_canChooseDestination) return null;
    return () {
      FocusManager.instance.primaryFocus?.unfocus();
      select();
    };
  }

  Widget _saved(SavedDestination saved, {required bool favorite}) => ListTile(
    title: AppText(saved.label),
    onTap: _destinationTap(() => _nav.selectSaved(saved)),
    trailing: favorite
        ? PopupMenuButton<String>(
            tooltip: context.tr('管理 ${saved.label}'),
            onSelected: (action) async {
              if (action == 'delete') {
                await _nav.removeFavorite(saved);
              } else {
                final name = await _name(saved.label);
                if (name != null) await _nav.renameFavorite(saved, name);
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'rename', child: AppText('改名')),
              PopupMenuItem(value: 'delete', child: AppText('刪除')),
            ],
          )
        : null,
  );

  Future<void> _search(String text) {
    FocusManager.instance.primaryFocus?.unfocus();
    return _nav.search(text);
  }

  Future<void> _position() async {
    final generation = _outputGeneration;
    final text = await _nav.currentPosition();
    if (mounted && generation == _outputGeneration && _foreground) {
      await _say(text);
    }
  }

  void _pauseForHelp() {
    _pending = null;
    unawaited(_stop());
    unawaited(_nav.pause());
  }

  Future<void> _pause() async {
    await _stop();
    await _nav.pause();
  }

  Future<void> _retryGuidance() async {
    await _pause();
    if (mounted && _foreground) await _nav.start();
  }

  Widget _taskPanel() {
    final nav = _nav;
    final paused = nav.state == NavigationState.paused;
    final failed = nav.state == NavigationState.failed;
    final poor = nav.state == NavigationState.locationPoor;
    final nearby = nav.state == NavigationState.nearby;
    final guiding = nav.state == NavigationState.navigating;
    final instruction = guiding
        ? nav.progress!.turnPrompt ?? nav.progress!.instruction
        : nav.message;
    return Material(
      key: const ValueKey('navigation-controls'),
      elevation: 8,
      color: Theme.of(context).colorScheme.surface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: FocusTraversalGroup(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: AppText(
                      instruction,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  NavigationHelpButton(
                    pause: _pauseForHelp,
                    resumeHint: '關閉求助後，按「繼續導航」重新定位。',
                  ),
                ],
              ),
              if (guiding)
                AppText(
                  '下一步約 ${nav.progress!.nextDistance.round()} 米，剩餘約 ${nav.progress!.remaining.round()} 米。',
                ),
              AppText(
                nav.locationStatus,
                key: const ValueKey('navigation-location-status'),
              ),
              if (paused || failed)
                _button(
                  paused ? '繼續導航' : '重新定位並繼續',
                  nav.busy ? null : nav.start,
                  primary: true,
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: _button(
                        poor
                            ? '重新定位'
                            : nearby
                            ? '重播到達提示'
                            : '重播下一步',
                        nav.busy
                            ? null
                            : poor
                            ? _retryGuidance
                            : () => _say(_repeatInstruction()),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _button('目前位置', nav.busy ? null : _position),
                    ),
                  ],
                ),
              Row(
                children: [
                  if (!paused && !failed) ...[
                    Expanded(child: _button('暫停導航', _pause)),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: _button(
                      nearby
                          ? (widget.onIndoor == null ? '確認入口並結束' : '核對入口或結束')
                          : '結束導航',
                      _end,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final nav = _nav, route = nav.route, place = nav.destination;
    final hasTask = nav.hasTask;
    final previewReady = nav.state == NavigationState.preview && route != null;
    return SafeArea(
      child: Column(
        children: [
          Expanded(
            child: ListView(
              key: const ValueKey('navigation-home'),
              padding: const EdgeInsets.all(20),
              children: [
                if (widget.onBack != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: widget.onBack,
                      icon: const Icon(Icons.arrow_back),
                      label: const AppText('返回戶外導航'),
                    ),
                  ),
                Semantics(
                  header: true,
                  child: AppText(
                    '搜尋步行目的地',
                    style: Theme.of(context).textTheme.headlineMedium,
                  ),
                ),
                const AppText('香港戶外步行輔助；樓梯、升降機及入口未經核實。'),
                if (nav.searchService.provider == MapProvider.google)
                  const AppText('Google Maps 步行路線仍屬測試功能，可能缺少行人路或步行通道資料。'),
                TextButton(
                  onPressed: _privacy,
                  child: const AppText('導航服務及私隱說明'),
                ),
                AppText(nav.message),
                if (hasTask && widget.settings.feedbackEnabled)
                  CaptureFeedbackButton(trace: _feedback),
                if (_speechStatus != null) AppText(_speechStatus!),
                if (nav.busy) const LinearProgressIndicator(),
                if (hasTask) ...[
                  SwitchListTile(
                    title: const AppText('導航時辨識'),
                    subtitle: const AppText('導航提示優先；辨識結果不排隊。'),
                    value: _recognize,
                    onChanged: (value) {
                      setState(() => _recognize = value);
                      _syncRecognition();
                    },
                  ),
                  if (_recognize) ...[
                    AppText(_recognition.status),
                    const AppText('辨識提供物件名稱及可確認的畫面方位。未量度距離，不提供避障指令。'),
                    if (_recognition.ready)
                      SizedBox(
                        height: 220,
                        child: NavigationCameraPreview(session: _recognition),
                      ),
                    AppText(
                      resultSummary(
                        _recognition.frame?.detections ?? [],
                        minScore: widget.settings.speakThreshold,
                      ),
                    ),
                  ],
                ],
                if (!hasTask) ...[
                  TextField(
                    controller: _query,
                    enabled: _canChooseDestination,
                    decoration: InputDecoration(
                      labelText: context.tr('搜尋目的地'),
                      hintText: context.tr('輸入香港地點或地址'),
                    ),
                    textInputAction: TextInputAction.search,
                    onSubmitted: _search,
                  ),
                  _button(
                    '搜尋',
                    _canChooseDestination ? () => _search(_query.text) : null,
                    primary: true,
                  ),
                  if (nav.busy) _button('取消查詢', () => nav.end()),
                  _button(
                    _listening ? '取消收音' : '講出目的地',
                    nav.busy
                        ? null
                        : _listening
                        ? () async {
                            ++_voiceGeneration;
                            await _speech.cancel();
                            if (mounted) setState(() => _listening = false);
                            _syncRecognition();
                          }
                        : _voice,
                  ),
                  if (nav.searchService.provider == MapProvider.google)
                    const AppText('搜尋資料：Google Maps'),
                  if (nav.searchService.provider == MapProvider.osm)
                    const AppText('搜尋及步行路線：OpenStreetMap / OSRM（免費開源）'),
                  for (final result in nav.results)
                    ListTile(
                      title: Text(result.name),
                      subtitle: Text(result.address),
                      onTap: _destinationTap(() => nav.select(result)),
                    ),
                ],
                if (place != null) ...[
                  Semantics(
                    header: true,
                    child: AppText(
                      place.name,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  Text(place.address),
                  if (_indoor case final plan?) ...[
                    Semantics(liveRegion: true, child: Text(plan.summary)),
                    const AppText('室內路線由你選擇，請核對戶外目的地是否對應商場入口。'),
                    if (!hasTask)
                      _button(
                        '取消預選室內路線',
                        () => setState(() {
                          _plannedFor = null;
                          _indoor = null;
                        }),
                      ),
                  ],
                  if (widget.chooseIndoor != null &&
                      nav.state == NavigationState.preview)
                    _button(
                      _indoor == null ? '預選室內路線' : '更改室內路線',
                      _listening ? null : _planIndoor,
                    ),
                  if (route != null) ...[
                    AppText(
                      '全程約 ${route.distance.round()} 米，出發預估約 ${(route.duration / 60).ceil()} 分鐘。',
                    ),
                    if (widget.mapBuilder != null)
                      widget.mapBuilder!(route, place)
                    else if (nav.searchService.provider == MapProvider.osm)
                      OsmRouteMap(
                        route: route,
                        destination: place,
                        currentPosition: nav.fix?.coordinate,
                        currentAccuracyMeters: nav.fix?.accuracy,
                      )
                    else
                      _platform.map(route, place),
                    for (final notice in route.notices) Text(notice),
                    if (nav.progress != null && hasTask) ...[
                      AppText(
                        nav.state == NavigationState.navigating
                            ? nav.progress!.instruction
                            : nav.message,
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ],
                    if (!hasTask) ...[
                      for (final step in route.steps)
                        if (step.instructions.trim().isNotEmpty)
                          ListTile(
                            title: Text(step.instructions),
                            subtitle: step.notice.isEmpty
                                ? null
                                : Text(step.notice),
                          ),
                    ],
                  ],
                  if (!hasTask)
                    _button(
                      previewReady ? '開始導航' : '重新取得路線',
                      !_canChooseDestination
                          ? null
                          : previewReady
                          ? nav.start
                          : nav.retryPreview,
                      primary: true,
                    ),
                  _button(
                    '收藏目的地',
                    nav.busy
                        ? null
                        : () async {
                            final label = await _name(
                              nav.searchService.provider == MapProvider.google
                                  ? ''
                                  : place.name,
                            );
                            if (label != null) await nav.favorite(label);
                          },
                  ),
                  if (!hasTask) _button('修改目的地', () => nav.end()),
                ],
                if (!hasTask) ...[
                  Semantics(header: true, child: const AppText('此手機收藏')),
                  for (final p in nav.favorites) _saved(p, favorite: true),
                  Semantics(header: true, child: const AppText('最近使用')),
                  for (final p in nav.recent) _saved(p, favorite: false),
                  TextButton(
                    onPressed: () async {
                      final yes = await showDialog<bool>(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: const AppText('清除收藏及最近使用？'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: const AppText('取消'),
                            ),
                            TextButton(
                              onPressed: () => Navigator.pop(context, true),
                              child: const AppText('確認清除'),
                            ),
                          ],
                        ),
                      );
                      if (yes == true) await nav.clearSaved();
                    },
                    child: const AppText('清除此手機地點'),
                  ),
                ],
              ],
            ),
          ),
          if (hasTask) _taskPanel(),
        ],
      ),
    );
  }
}

class _NavigationOutput implements Speaker {
  _NavigationOutput(this.page);
  final _NavigationPageState page;
  @override
  Future<void> speak(String text) => page._outputSpeak(text);
  @override
  Future<void> stop() {
    ++page._backendGeneration;
    return page._speaker.stop();
  }

  @override
  Future<List<String>> languages() => page._speaker.languages();
}
