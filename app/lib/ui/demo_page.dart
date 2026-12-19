import 'screen_reader.dart';
import 'recognition_question_dialog.dart';
import '../vision/recognition_question.dart';
import '../l10n/app_language.dart';

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../scene/live_scene_controller.dart';
import '../feedback/feedback_page.dart';
import '../feedback/feedback_trace.dart';
import '../settings/prompt_settings.dart';
import '../scene/live_scene_signal.dart';
import '../scene/scene_backend.dart';
import '../tts/speech_coordinator.dart';

import 'package:flutter/foundation.dart'
    show kDebugMode, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show
        Clipboard,
        ClipboardData,
        rootBundle,
        MethodChannel,
        PlatformException,
        MissingPluginException;

import '../overlay/box_painter.dart';
import '../settings/app_settings.dart';
import '../tts/announcer.dart';
import '../tts/flutter_tts_speaker.dart';
import '../tts/environment_speaker.dart';
import '../vision/detection.dart';
import '../vision/mock_vision_source.dart';
import '../vision/platform_vision.dart';
import '../vision/vision_preview.dart';
import '../vision/vision_source.dart';
import '../vision/result_summary.dart';
import 'app_theme.dart';
import '../account/account_ui.dart';
import '../photos/photo_ui.dart';
import '../photos/photo_controller.dart';
import '../photos/firebase_photos.dart';
import '../vision/model_manifest.dart';
import '../tts/speech_latency.dart';

part 'recognition_diagnostics.dart';

/// 日常辨識只顯示會被播報的框：畫框與播報用同一門檻。
///
/// 2026-11-23 真機：日常模式固定 0.30 畫框、0.70 播報，空白暗畫面出現
/// 「樓梯 0.47」全屏框卻不出聲。看得見的測試者會把這些當成誤認，而依賴
/// 讀屏的使用者聽不到，畫面與語音資訊不一致。開發者診斷頁保留兩個獨立門檻。
@visibleForTesting
double detectionDisplayThreshold({
  required bool developerControls,
  required double developerThreshold,
  required double speakThreshold,
}) => developerControls ? developerThreshold : speakThreshold;

/// 日常模式的逐類最低分數（以項目類別 id 為鍵），與播報門檻取較高者。
///
/// 2026-11-23 獨立 Open Images test 評估（verification/android-oid-test-eval-20261123.json）：
/// 行人在 0.70 的精確率 0.77，0.80 為 0.87；全類誤認 82 → 39，召回 0.220 → 0.177。
/// 其他可評類別在 0.70 已足夠（垃圾桶 1.00、單車 0.92）；門及未評類別維持播報門檻。
const Map<int, double> kDailyClassMinScore = <int, double>{6: 0.80};

/// 日常模式只保留達到逐類門檻的偵測；畫框、播報及文字摘要共用同一結果。
/// 開發者診斷頁原樣輸出，以便比較。
@visibleForTesting
List<Detection> dailyDetections(
  List<Detection> detections, {
  required bool developerControls,
  required double speakThreshold,
}) {
  if (developerControls) return detections;
  return [
    for (final d in detections)
      if (d.score >= math.max(speakThreshold, kDailyClassMinScore[d.id] ?? 0))
        d,
  ];
}

/// 界面可切换的检测来源种类。
///
/// 这个枚举只用来渲染「相机 / 假数据」两个按钮，**不参与运行期分派**——
/// 分派由 [_DemoPageState._makeSource] 完成，之后 UI 只持有一个
/// [VisionSource]。曾经 UI 里通篇是 `_platform.xxx` 与 `_mock?.xxx` 两套
/// 并行分支，换平台要把每个分支抄一遍，且两个实现的行为无一致性保证。
enum SourceMode {
  /// 真实相机，Android 走原生 CameraX。
  camera,

  /// 按已知规律运动的假框，用来校验坐标映射与演示防抖，不需要模型。
  mock,
}

/// Camera-first recognition page. Entry starts recognition and announcements;
/// secondary controls live in a modal, with Pause always available.
class DemoPage extends StatefulWidget {
  const DemoPage({
    super.key,
    this.initialMode = SourceMode.camera,
    required this.settings,
    this.onBack,
    this.onAccount,
    this.developerControls = false,
  });

  /// Tests and demo tooling can start in mock mode without racing native setup.
  /// The shipped app keeps the camera default.
  final bool developerControls;
  final SourceMode initialMode;
  final AppSettings settings;
  final VoidCallback? onBack;
  final VoidCallback? onAccount;

  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> with WidgetsBindingObserver {
  late final FlutterTtsSpeaker _speaker;

  /// 畫面→開始發聲的工程量度（App 語音路線），見 [SpeechLatencyProbe]。
  final _latency = SpeechLatencyProbe();
  late final EnvironmentSpeaker _environmentSpeaker;
  late final _feedback = FeedbackTrace(widget.settings, 'recognition');
  DateTime? _lastFeedbackFrame;
  late final Announcer _announcer;
  late final SpeechCoordinator _voice;
  late final LiveSceneController _scene;
  bool get _sceneFeature =>
      _isIOS && const bool.fromEnvironment('SCENE_DESCRIPTION_ENABLED');

  bool get _recognizing => _active && _requestedRunning && _sourceReady;
  bool get _canObserve => _recognizing && !_controlsOpen;

  Future<Uint8List?> _captureScene() async {
    final source = _source;
    if (!_canObserve || source is! PlatformVision) return null;
    final bytes = await source.captureSceneFrame();
    return identical(source, _source) &&
            _active &&
            _requestedRunning &&
            !_controlsOpen
        ? bytes
        : null;
  }

  int _scenePreparationRetries = 0;
  bool _fallbackAnnounced = false;
  Timer? _scenePreparationRetry;
  void _retryScenePreparation(int generation, PlatformVision source) {
    if (_scenePreparationRetries >= 2) return;
    _scenePreparationRetry?.cancel();
    _scenePreparationRetries++;
    _scenePreparationRetry = Timer(
      Duration(milliseconds: 500 * _scenePreparationRetries),
      () {
        if (_isCurrent(generation) &&
            identical(source, _source) &&
            !_controlsOpen) {
          unawaited(_prepareScene(retry: true));
        }
      },
    );
  }

  String get _fallbackMessage {
    if (!_speakEnabled || !widget.settings.objectSpeech) {
      return '場景描述暫時未能更新。物件播報已關閉。';
    }
    return _scene.restricted ? '場景分析受限，已恢復物件播報。' : '場景描述暫時未能更新，已恢復物件播報。';
  }

  void _sceneChanged() {
    // One announcement per interruption, even if the reason changes during
    // retries. Let a valid last sentence finish before announcing a limit.
    if (!_scene.objectFallback) {
      if (_fallbackAnnounced) {
        _fallbackAnnounced = false;
        unawaited(_voice.stopOwned(SpeechChannel.sceneStatus));
      }
    } else if (!_fallbackAnnounced &&
        !_scene.speaking &&
        _canSpeak &&
        _speakEnabled &&
        mounted &&
        _active &&
        _requestedRunning &&
        !_controlsOpen) {
      _fallbackAnnounced = true;
      final message = _fallbackMessage;
      unawaited(
        _voice
            .speakStatus(
              message,
              isCurrent: () =>
                  mounted &&
                  _active &&
                  _requestedRunning &&
                  !_controlsOpen &&
                  _speakEnabled &&
                  _scene.objectFallback &&
                  _fallbackMessage == message,
            )
            .catchError((Object _) {}),
      );
    }
    if (mounted) setState(() {});
  }

  bool _preparingScene = false;
  Future<void> _prepareScene({bool retry = false}) async {
    if (_preparingScene || !_sceneFeature || !_canObserve) return;
    final source = _source, generation = _sourceGeneration;
    if (source is! PlatformVision) return;
    _scenePreparationRetry?.cancel();
    if (!retry) _scenePreparationRetries = 0;
    _preparingScene = true;
    try {
      await _sceneSub?.cancel();
      _sceneSub = source.sceneUpdates.listen(
        (event) {
          if (_isCurrent(generation) &&
              identical(source, _source) &&
              !_controlsOpen) {
            _scene.observe(event.signal, sourceIssue: event.issue);
            if (event.signal != null && _scene.available) {
              _scenePreparationRetries = 0;
            }
          }
        },
        onError: (Object _) {
          if (_isCurrent(generation)) {
            _scene.preparationFailed('scene_stream');
            _retryScenePreparation(generation, source);
          }
        },
      );
      await source.setSceneObservation(true);
      if (_isCurrent(generation) && identical(source, _source)) {
        _scene.setAvailable(true);
        unawaited(_scene.refreshStatus());
      }
    } catch (error) {
      if (!_isCurrent(generation) || !identical(source, _source)) return;
      final code = error is PlatformException
          ? error.code
          : error is MissingPluginException
          ? 'missing_plugin'
          : error is TimeoutException
          ? 'timeout'
          : error is TypeError
          ? 'type_error'
          : error is StateError
          ? 'state_error'
          : 'unexpected';
      _scene.preparationFailed(code);
      _retryScenePreparation(generation, source);
    } finally {
      _preparingScene = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _startScene() async {
    if (!_sceneFeature ||
        !_sourceReady ||
        !_requestedRunning ||
        _mode != SourceMode.camera) {
      return;
    }
    _stopSpeech();
    _scene.interrupt();
    _controlsOpen = true;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const AppText('開啟場景模式？'),
        content: SingleChildScrollView(
          child: AppText(
            '開啟後會在畫面穩定時取相傳到 Qwen 分析，可能產生費用。先概述環境，再於重要變化或轉向後補充。場景模式會暫停普通物件播報。分析受限、失敗或等候達五秒時，會按設定恢復物件播報。收到有效描述後會再以場景為主。導航提示優先。只描述可見畫面，不判斷距離或通行。可隨時關閉。伺服器許可、到期時間及費用限制仍然適用，開關不會重設用量。',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const AppText('同意並開始'),
          ),
        ],
      ),
    );
    _controlsOpen = false;
    if (!mounted || !_recognizing || accepted != true) return;
    _scene.setAutomatic(true);
  }

  StreamSubscription<VisionFrame>? _sub;
  StreamSubscription<LiveSceneUpdate>? _sceneSub;
  bool _diagnosticsBusy = false;

  SourceMode _mode = SourceMode.camera;

  /// **界面唯一持有的检测来源。**
  ///
  /// 相机与假数据都是 [VisionSource]，UI 不再需要知道用的是哪一个
  /// （只有渲染预览时按 [_mode] 决定显示相机视图还是网格背景）。
  VisionSource? _source;
  PhotoController? _photos;
  Timer? _photoTimer;
  int _photoTick = 0;
  void _setupPhotos() {
    _photos = PhotoScope.maybeOf(context);
    _photoTimer ??= Timer.periodic(const Duration(seconds: 30), (_) async {
      final photos = _photos;
      if (photos == null || !_canObserve || _mode != SourceMode.camera) {
        return;
      }
      _photoTick++;
      if (photos.autoCapture) {
        await _capturePhoto(
          _photoTick.isEven ? 'scene_sample' : 'low_confidence',
        );
      }
      await photos.uploadPending();
    });
  }

  Future<void> _capturePhoto(String trigger) async {
    // Manual capture is available from the open controls sheet.
    if (!_recognizing || _mode != SourceMode.camera) return;
    final source = _source;
    final key = source is PlatformVision ? source.modelManifestKey : null;
    if (key == null) return;
    final parsed = parseModelManifest(await rootBundle.loadString(key));
    if (!parsed.ok || !identical(source, _source)) return;
    final manifest = parsed.manifest!;
    await _photos?.capture((requested) async {
      final captured = await captureNativePhoto(
        requested,
        modelVersion: manifest.version,
        classMapVersion:
            '${manifest.version}:${manifest.modelClassIds.join(",")}',
      );
      return identical(source, _source) && _active && _requestedRunning
          ? captured
          : null;
    }, trigger: trigger);
  }

  /// 開發者診斷頁的「畫框」門檻（可與播報門檻分開調，供比較）。
  double _threshold = 0.30;

  /// 實際推給檢測來源的門檻；見 [detectionDisplayThreshold]。
  double get _drawThreshold => detectionDisplayThreshold(
    developerControls: widget.developerControls,
    developerThreshold: _threshold,
    speakThreshold: widget.settings.speakThreshold,
  );
  bool _speakEnabled = true;
  bool _showLabels = true;
  bool _pilotModel = true;

  List<Detection> _detections = const <Detection>[];

  double _inferenceMs = 0;
  double _fps = 0;
  var _freshness = FrameFreshness();
  DateTime _lastFrameAt = DateTime.now();

  String _status = '尚未開始辨識';
  String? _statusError;

  /// 本次初始化是否成功。用于状态栏配色与错误面板显示。
  bool _sourceReady = false;
  String? _ttsLanguage;
  String? _ttsError;
  bool _speechReady = false;
  bool _active = true;
  int _sourceGeneration = 0;
  Future<void> _transition = Future<void>.value();
  Future<void>? _speechStop;
  bool _controlsOpen = false;
  bool _requestedRunning = false;
  bool _hasStarted = false;
  bool _screenReader = false;
  DateTime? _lastResultAt;
  Timer? _resultExpiry;
  String _readback = '正在準備辨識…';
  bool _resumeAfterInterruption = false;
  bool _initializing = false;
  Completer<void>? _foreground;
  String? _pendingStatusAnnouncement;
  final FocusNode _settingsFocus = FocusNode();
  bool _reading = false;

  bool get _canSpeak => _screenReader || _speechReady;

  bool get _isIOS => defaultTargetPlatform == TargetPlatform.iOS;

  /// 原生侧诊断快照，定时轮询后显示在 HUD 上。
  /// 假数据源的 [VisionSource.diagnostics] 返回 null，此时面板自动隐藏。
  VisionDiagnostics? _diagnostics;
  Timer? _diagTimer;

  /// 帧尺寸与旋转角都来自 [VisionSource]，不在 UI 里写常量。
  ///
  /// `frameSize` 已经是**旋转之后**的尺寸，可直接用于 `DisplayFit`。
  Size get _frameSize => _source?.frameSize ?? const Size(1280, 720);

  int get _rotationDegrees => _source?.rotationDegrees ?? 0;

  /// 最近一次布局算出的 fit 与屏幕矩形，**只给 [_logHud] 用**。
  ///
  /// 为什么要在 build 里顺手记下来：判断「屏幕上到底画没画框」需要的是
  /// **映射之后的屏幕矩形**，而它只在 build 里算得出来。这里只做赋值、
  /// 不触发重建，因此不改变 build 的语义。
  DisplayFit? _lastFit;
  List<({Detection detection, Rect rect})> _lastMapped =
      const <({Detection detection, Rect rect})>[];

  @override
  void initState() {
    super.initState();
    _speaker = FlutterTtsSpeaker(
      speechRate: widget.settings.speechSpeed.rate,
      language: widget.settings.language,
      onPlaybackEvent: (event) {
        _feedback.playback(event);
        if (event == TtsPlaybackEvent.started &&
            _voice.owner == SpeechChannel.environment) {
          _latency.started();
        }
        if (_voice.owner == SpeechChannel.scene &&
            _scene.speechOutputSubmitted) {
          _scene.playbackEvent(event.name);
        }
      },
    );
    _environmentSpeaker = EnvironmentSpeaker(
      tts: FeedbackTts(_feedback, _speaker),
      screenReaderActive: () => _screenReader,
      announce: _announceWithScreenReader,
      translate: (text) => appText(text, widget.settings.language),
    );
    _voice = SpeechCoordinator(_environmentSpeaker);
    _scene = LiveSceneController(
      capture: _captureScene,
      backend: FirebaseSceneBackend(),
      detail: () => widget.settings.sceneDetail,
      speaker: _CantoneseSceneSpeaker(
        _voice,
        () => _speakEnabled && (_screenReader || _speaker.isCantonese),
        (value) => _scene.canDeliverText(value),
        (event) => _scene.speechEvent(event),
      ),
      speechEnvironment: () =>
          '播報${_speakEnabled ? '開' : '關'}；路由${_screenReader ? 'VoiceOver' : 'TTS'}；語言${_speaker.resolvedLanguage ?? '未準備'}',
    );
    _scene.addListener(_sceneChanged);
    _announcer = Announcer(
      speaker: _voice.channel(SpeechChannel.environment),
      minSpeakScore: widget.settings.speakThreshold,
    );
    widget.settings.addListener(_applySettings);
    _mode = widget.initialMode;
    _active =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _bootstrap();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _setupPhotos();
    final reader = MediaQuery.accessibleNavigationOf(context);
    if (reader != _screenReader) {
      _screenReader = reader;
      _stopSpeech();
    }
  }

  Future<void> _announceWithScreenReader(String text) async {
    if (!mounted || !_active || _controlsOpen) return;
    if (!_requestedRunning &&
        (_statusError == null ||
            text != appText(_readback, widget.settings.language))) {
      return;
    }
    if (_voice.owner == SpeechChannel.scene) _scene.playbackEvent('voiceover');
    if (MediaQuery.supportsAnnounceOf(context)) {
      _feedback.submitted(text, voiceOver: true);
      await context.announceToScreenReader(text);
    } else {
      // Accessible result remains available even when a platform cannot send
      // explicit announcements. Do not fall back to simultaneous TTS.
      setState(() => _readback = text);
      _feedback.submitted(text, voiceOver: true);
    }
  }

  void _applySettings() {
    if (!widget.settings.objectSpeech) {
      unawaited(_voice.stopOwned(SpeechChannel.environment));
    }
    _announcer.minSpeakScore = widget.settings.speakThreshold;
    if (mounted) setState(() {});
    if (_speaker.speechRate != widget.settings.speechSpeed.rate) {
      unawaited(_speaker.setSpeechRate(widget.settings.speechSpeed.rate));
    }
  }

  Future<void> _bootstrap() async {
    // 語音初始化獨立進行，語音服務不可用時仍可操作介面。
    unawaited(_initSpeaker());
    await _startRecognition();
  }

  Future<void> _startRecognition({bool resuming = false}) async {
    if (!_active || _requestedRunning) return;
    setState(() {
      _requestedRunning = true;
      _statusError = null;
      _hasStarted = true;
      _resumeAfterInterruption = false;
      _pendingStatusAnnouncement = resuming ? '辨識已恢復' : '辨識已開始';
      _readback = '正在準備辨識…';
      _lastResultAt = null;
    });
    await _switchSource(_mode);
  }

  void _resetSourceResults() {
    _sourceReady = false;
    _detections = const [];
    _lastResultAt = null;
    _diagnostics = null;
  }

  void _pauseRecognition({bool interrupted = false}) {
    _resultExpiry?.cancel();
    _resumeAfterInterruption = interrupted;
    _initializing = false;
    _pendingStatusAnnouncement = null;
    _releaseForegroundWait();
    ++_sourceGeneration;
    _requestedRunning = false;
    _stopSpeech();
    _diagTimer?.cancel();
    setState(() {
      _resetSourceResults();
      _status = '辨識已暫停';
      _statusError = null;
      _readback = '已暫停辨識及播報';
    });
    final stopping = _stopVision();
    _transition = _transition.then((_) => stopping);
  }

  String _summarize(List<Detection> detections) => resultSummary(
    detections,
    minScore: widget.settings.speakThreshold,
    simulated: _mode == SourceMode.mock,
  );

  RecognitionQuestion? _answeredQuestion;
  String? _answer;
  Timer? _answerExpiry;

  Future<void> _ask() async {
    if (!_canObserve) return;
    setState(() => _controlsOpen = true);
    _stopSpeech();
    final english = widget.settings.language == AppLanguage.english;
    RecognitionQuestion? question;
    try {
      await _speechStop;
      if (!mounted || !_recognizing) return;
      question = await showDialog<RecognitionQuestion>(
        context: context,
        builder: (_) =>
            RecognitionQuestionDialog(english: english, voiceAvailable: _isIOS),
      );
    } finally {
      if (mounted) setState(() => _controlsOpen = false);
    }
    if (!mounted || !_recognizing) return;
    if (question == null) {
      await _announcePendingStatus();
      return;
    }
    await _readCurrentResult(question);
  }

  String _answerFor(RecognitionQuestion question, List<Detection> detections) {
    final english = widget.settings.language == AppLanguage.english;
    final source = _source;
    if (source is PlatformVision &&
        question.label != null &&
        !source.classIds.contains(question.label!.id)) {
      return english
          ? 'This model does not support that object.'
          : '目前模型未支援呢類物件。';
    }
    final prefix = _mode == SourceMode.mock
        ? (english ? 'Simulated result. ' : '模擬結果：')
        : '';
    return prefix +
        question.answer(
          detections,
          threshold: widget.settings.speakThreshold,
          english: english,
        );
  }

  Future<void> _readCurrentResult([RecognitionQuestion? question]) async {
    if (!_sourceReady ||
        !_active ||
        _controlsOpen ||
        (_reading && question == null)) {
      return;
    }
    final generation = _sourceGeneration;
    _reading = true;
    try {
      _stopSpeech();
      await _speechStop;
      if (!_isCurrent(generation) || _controlsOpen) return;
      final time = _lastResultAt;
      final text =
          time == null ||
              DateTime.now().difference(time) > FrameFreshness.lifetime
          ? '暫時未有最新結果，請保持手機穩定再試。'
          : question == null
          ? _summarize(_detections)
          : _answerFor(question, _detections);
      if (question != null) {
        _answeredQuestion = question;
        setState(() => _answer = text);
        _answerExpiry = Timer(FrameFreshness.lifetime, () {
          if (mounted) setState(_clearAnswer);
        });
      } else {
        setState(() => _readback = text);
      }
      await _voice.channel(SpeechChannel.environment).speak(text);
    } catch (error) {
      if (mounted) {
        setState(() => _ttsError = '未能讀出結果，請閱讀下方結果或稍後重試。');
      }
    } finally {
      _reading = false;
    }
  }

  Future<void> _initSpeaker() async {
    try {
      final lang = await _speaker.initialize();
      if (!mounted) return;
      setState(() {
        _ttsLanguage = lang;
        _speechReady = lang != null;
        _ttsError = lang == null ? '未找到可用語音，請檢查系統語音設定' : null;
      });
      await _announcePendingStatus();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _speechReady = false;
        _ttsError = '語音初始化失敗：$e';
      });
    }
  }

  /// 按种类构造一个检测来源。
  ///
  /// 这是**唯一**出现具体实现类名的地方。新增平台（iOS）或新增来源种类时，
  /// 只改这一处，UI 其余部分不动。
  VisionSource _makeSource(SourceMode mode) {
    switch (mode) {
      case SourceMode.camera:
        return PlatformVision(
          modelAssetKey: _pilotModel
              ? defaultModelAssetKey
              : legacyModelAssetKey,
          modelManifestKey: _pilotModel
              ? defaultModelManifestKey
              : legacyModelManifestKey,
        );
      case SourceMode.mock:
        // 假源的原始帧尺寸与旋转角与相机实现保持一致，
        // 这样「假数据下框画对了」才能推出「相机下也会画对」。
        return MockVisionSource(
          frameSize: const Size(1280, 720),
          rotationDegrees: 90,
          threshold: _drawThreshold,
          classIds: _isIOS ? const <int>[6, 11, 7] : null,
        );
    }
  }

  /// 切换检测来源：停旧的、起新的、重接流与诊断轮询。
  Future<void> _switchSource(SourceMode mode) async {
    if (!mounted || !_active) return;
    if (!_requestedRunning) {
      setState(() => _mode = mode);
      return;
    }
    final generation = ++_sourceGeneration;
    setState(() => _mode = mode);
    _stopSpeech();
    // 串行釋放及啟動來源，快速切換或前後台切換不會建立重複來源。
    _transition = _transition.then((_) => _replaceSource(mode, generation));
    await _transition;
  }

  bool _isRequested(int generation) =>
      mounted && _requestedRunning && generation == _sourceGeneration;

  bool _isCurrent(int generation) => _active && _isRequested(generation);

  Future<void> _stopVision() async {
    _scenePreparationRetry?.cancel();
    _scenePreparationRetries = 0;
    _scene.setAvailable(false);
    final sceneCancelled = _sceneSub?.cancel();
    _sceneSub = null;
    _resultExpiry?.cancel();
    _diagTimer?.cancel();
    _diagTimer = null;
    final sub = _sub;
    final source = _source;
    _sub = null;
    _source = null;
    // 同步要求兩者停止，模擬計時器毋須等待訂閱的非同步清理。
    final cancelled = sub?.cancel();
    final disposed = source?.dispose();
    await cancelled;
    await sceneCancelled;
    await disposed;
  }

  Future<void> _replaceSource(SourceMode mode, int generation) async {
    try {
      await _stopVision();
      // 視覺來源獨立啟動；未完成的語音停止只阻止新播報。
      if (!_isCurrent(generation)) return;
      _announcer.reset();
      _fps = 0;
      _freshness = FrameFreshness();
      _lastFrameAt = DateTime.now();
      final source = _makeSource(mode);
      _source = source;
      setState(() {
        _resetSourceResults();
        _status = '正在初始化（${source.displayName}）…';
        _statusError = null;
      });
      void streamFailed(Object error) {
        if (!_isCurrent(generation)) return;
        _pauseRecognition();
        setState(() {
          _status = '辨識資料流暫時不可用';
          _statusError = '$error';
        });
        _notifyFailure('辨識已中斷，請按「重新嘗試」。');
      }

      _sub = source.frames.listen(
        (frame) {
          if (_isCurrent(generation)) _onFrame(frame);
        },
        onError: streamFailed,
        onDone: () => streamFailed('stream_closed'),
      );
      _initializing = true;
      final status = await source.initialize();
      // Permission dialogs briefly make iOS inactive. Finish this same startup
      // when foreground returns instead of requesting a second camera session.
      if (!_active && _isRequested(generation)) {
        _foreground ??= Completer<void>();
        await _foreground!.future;
      }
      if (generation == _sourceGeneration) _initializing = false;
      if (!_isCurrent(generation)) {
        await _stopVision();
        return;
      }
      // 原生相機啟動後才推送閾值；模擬來源同樣由來源負責過濾。
      source.threshold = _drawThreshold;
      setState(() {
        _sourceReady = status.ok;
        _status = status.message;
        _statusError = status.ok ? null : (status.error ?? status.message);
      });
      if (!status.ok) {
        _requestedRunning = false;
        _stopSpeech();
        final error = status.error ?? '';
        _notifyFailure(
          error.startsWith('camera_denied:') || error.contains('相機權限已被拒絕')
              ? '未能開始辨識，請檢查相機權限後重試。'
              : '未能開始辨識，請按「重新嘗試」。',
        );
        await _stopVision();
        return;
      }
      if (_sceneFeature &&
          mode == SourceMode.camera &&
          source is PlatformVision) {
        await _prepareScene();
      }
      await _announcePendingStatus();
      if (!_isCurrent(generation)) return;
      _armResultExpiry();
      if (mode == SourceMode.camera) {
        _diagTimer = Timer.periodic(const Duration(milliseconds: 500), (
          _,
        ) async {
          if (_diagnosticsBusy) return;
          _diagnosticsBusy = true;
          try {
            final d = await source.diagnostics();
            if (!_isCurrent(generation)) return;
            if (d != null) setState(() => _diagnostics = d);
            _logHud();
          } finally {
            _diagnosticsBusy = false;
          }
        });
      }
    } catch (e) {
      await _stopVision();
      if (_isCurrent(generation)) {
        setState(() {
          _initializing = false;
          _pendingStatusAnnouncement = null;
          _requestedRunning = false;
          _sourceReady = false;
          _readback = '未能開始辨識';
          _status = '來源初始化失敗';
          _statusError = '$e';
        });
        _notifyFailure('未能開始辨識，請按「重新嘗試」。');
      }
    }
  }

  void _clearAnswer() {
    _answeredQuestion = null;
    _answerExpiry?.cancel();
    _answer = null;
  }

  void _stopSpeech() {
    _latency.cancel();
    _clearAnswer();
    _scene.interrupt();
    _announcer.enabled = false;
    final stopping = _voice.stop();
    _speechStop = stopping;
    unawaited(
      stopping.then((_) {
        if (identical(_speechStop, stopping)) _speechStop = null;
      }),
    );
  }

  void _releaseForegroundWait() {
    final waiting = _foreground;
    _foreground = null;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  void _notifyFailure(String message) {
    setState(() => _readback = message);
    _pendingStatusAnnouncement = message;
    unawaited(_announcePendingStatus());
  }

  Future<void> _announcePendingStatus() async {
    // A failed source is already stopped. Only its current failure may speak.
    if (!_requestedRunning && _statusError != null) {
      final message = _pendingStatusAnnouncement,
          generation = _sourceGeneration;
      if (message == null || !_canSpeak || !_active || _controlsOpen) return;
      _pendingStatusAnnouncement = null;
      await _voice
          .speakStatus(
            message,
            isCurrent: () =>
                mounted &&
                _active &&
                !_requestedRunning &&
                !_controlsOpen &&
                _speakEnabled &&
                generation == _sourceGeneration &&
                _readback == message,
          )
          .catchError((Object _) {});
      return;
    }
    if (_pendingStatusAnnouncement == null ||
        !_canObserve ||
        !_canSpeak ||
        _reading) {
      return;
    }
    final generation = _sourceGeneration;
    _reading = true;
    try {
      await _speechStop;
      if (!_isCurrent(generation) || _controlsOpen) return;
      final text = _pendingStatusAnnouncement;
      _pendingStatusAnnouncement = null;
      if (text != null) {
        await _voice.channel(SpeechChannel.environment).speak(text);
      }
    } catch (_) {
      if (mounted) setState(() => _ttsError = '未能播放狀態提示，請檢查語音設定。');
    } finally {
      _reading = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _feedback.clear();
    }
    _photos?.foreground(state == AppLifecycleState.resumed);
    if (state != AppLifecycleState.resumed) {
      unawaited(
        const MethodChannel('hk.pathguide/vision')
            .invokeMethod<void>('cancelCapture')
            .catchError((Object _) {}),
      );
    }
    if (state == AppLifecycleState.resumed) {
      _active = true;
      _releaseForegroundWait();
      if (_resumeAfterInterruption) {
        _resumeAfterInterruption = false;
        unawaited(_startRecognition(resuming: true));
      }
      return;
    }
    _active = false;
    if (!_requestedRunning && _statusError != null) {
      _pendingStatusAnnouncement = null;
      _stopSpeech();
    }
    if (state == AppLifecycleState.inactive && _initializing) {
      _stopSpeech();
      return;
    }
    if (_requestedRunning) {
      _pauseRecognition(interrupted: true);
    }
  }

  void _onFrame(VisionFrame frame) {
    if (!mounted || !_recognizing) return;
    final now = DateTime.now();
    final remaining = _freshness.accept(frame, now);
    if (remaining == null) return;
    final dt = now.difference(_lastFrameAt).inMicroseconds;
    _lastFrameAt = now;
    final detections = dailyDetections(
      frame.detections,
      developerControls: widget.developerControls,
      speakThreshold: widget.settings.speakThreshold,
    );
    late final summary = _summarize(detections);
    if (widget.settings.feedbackEnabled &&
        _mode == SourceMode.camera &&
        (_lastFeedbackFrame == null ||
            now.difference(_lastFeedbackFrame!) >=
                const Duration(seconds: 1))) {
      _lastFeedbackFrame = now;
      _feedback.event('detection', {'summary': summary});
    }

    // **不再按阈值过滤**：阈值已在来源内部生效（原生侧丢弃低分框，
    // 假源同样按 threshold 过滤）。两处各过滤一次时，不一致的表现是
    // 「滑动条不生效」或「框数对不上」，且不报错。
    _lastResultAt = now.subtract(FrameFreshness.lifetime - remaining);
    _armResultExpiry(remaining);
    final question = _answeredQuestion;
    if (question != null && _answerFor(question, detections) != _answer) {
      _clearAnswer();
      unawaited(_voice.stopOwned(SpeechChannel.environment));
    }
    // Also retry after a delayed TTS setup or a screen-reader route change.
    // The status helper serializes itself and reads only the active generation.
    if (_pendingStatusAnnouncement != null) {
      unawaited(_announcePendingStatus());
    }
    _announcer.enabled =
        _speakEnabled &&
        _scene.allowsObjectSpeech &&
        _voice.owner != SpeechChannel.sceneStatus &&
        _canSpeak &&
        _speechStop == null &&
        !_controlsOpen &&
        !_reading &&
        _answer == null &&
        _pendingStatusAnnouncement == null;
    if (_announcer.enabled &&
        !_announcer.isSpeaking &&
        widget.settings.objectSpeech &&
        _announcer.onFrame(detections) != null) {
      // 讀屏路線沒有 TTS 開始回呼，不計入延遲量度。
      if (!_screenReader) {
        _latency.submitted(receivedAt: now, nativeMs: frame.inferenceMs);
      }
      unawaited(
        _announcer.lastSpeech!.catchError((Object e) {
          if (!mounted) return;
          _stopSpeech();
          setState(() {
            _speechReady = false;
            _ttsError = '語音播報失敗：$e';
          });
        }),
      );
    }

    setState(() {
      _detections = detections;
      _readback = summary;
      _inferenceMs = frame.inferenceMs;
      if (dt > 0) {
        // 指数平滑：瞬时值抖动太大，看不出真实帧率。
        final inst = 1e6 / dt;
        _fps = _fps == 0 ? inst : _fps * 0.8 + inst * 0.2;
      }
    });
  }

  void _armResultExpiry([Duration remaining = FrameFreshness.lifetime]) {
    _resultExpiry?.cancel();
    final generation = _sourceGeneration;
    _resultExpiry = Timer(remaining, () {
      if (!_isCurrent(generation)) return;
      _clearAnswer();
      _announcer.enabled = false;
      unawaited(_voice.stopOwned(SpeechChannel.environment));
      setState(() {
        _detections = const [];
        _lastResultAt = null;
        _fps = 0;
        _readback = '結果已過期，正在重新取得。可暫停後重試或返回首頁。';
      });
      if (_canSpeak && _speakEnabled && !_controlsOpen && !_reading) {
        unawaited(
          _voice
              .speakStatus(
                _readback,
                isCurrent: () =>
                    _isCurrent(generation) &&
                    _lastResultAt == null &&
                    !_controlsOpen &&
                    _speakEnabled,
              )
              .catchError((Object _) {
                if (_isCurrent(generation)) {
                  setState(() => _ttsError = '未能播放狀態提示，請檢查語音設定。');
                }
              }),
        );
      }
    });
  }

  @override
  void dispose() {
    _feedback.dispose();
    _scenePreparationRetry?.cancel();
    _scene.removeListener(_sceneChanged);
    _resultExpiry?.cancel();
    _photoTimer?.cancel();
    widget.settings.removeListener(_applySettings);
    WidgetsBinding.instance.removeObserver(this);
    _active = false;
    _releaseForegroundWait();
    ++_sourceGeneration;
    _diagTimer?.cancel();
    _stopSpeech();
    final stopping = _stopVision();
    _transition = _transition.then((_) => stopping);
    _scene.dispose();
    _settingsFocus.dispose();
    super.dispose();
  }

  String get _statusLabel {
    if (_statusError != null) return '辨識暫時不可用';
    if (_sourceReady) return _mode == SourceMode.mock ? '模擬辨識中' : '辨識中';
    if (_requestedRunning) return '準備中';
    return _hasStarted ? '已暫停' : '尚未開始';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Row(
                children: <Widget>[
                  IconButton(
                    tooltip: context.tr(
                      widget.developerControls ? '返回測試列表' : '返回首頁',
                    ),
                    constraints: const BoxConstraints(
                      minWidth: 56,
                      minHeight: 56,
                    ),
                    onPressed: widget.onBack,
                    icon: const Icon(Icons.arrow_back),
                  ),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: AppText(
                        '即時物件辨識',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('ask-recognition'),
                    onPressed: _recognizing ? _ask : null,
                    child: Text(
                      widget.settings.language == AppLanguage.english
                          ? 'Ask'
                          : '問一下',
                    ),
                  ),
                  PromptSettingsButton(settings: widget.settings),
                ],
              ),
            ),
            if (widget.settings.feedbackEnabled && _mode == SourceMode.camera)
              CaptureFeedbackButton(trace: _feedback),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Semantics(
                key: const ValueKey<String>('vision-status-pill'),
                liveRegion: !_sourceReady && _statusError == null,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: AppText(
                    '$_statusLabel · ${_speakEnabled ? "自動播報已開啟" : "自動播報已關閉"}',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ),
              ),
            ),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  ExcludeSemantics(child: _previewArea()),
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: Container(
                      width: double.infinity,
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.sizeOf(context).height * 0.28,
                      ),
                      padding: const EdgeInsets.all(16),
                      color: AppColors.background.withValues(alpha: 0.94),
                      child: SingleChildScrollView(
                        key: const ValueKey('vision-main-scroll'),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Semantics(
                              liveRegion:
                                  _screenReader &&
                                  _speakEnabled &&
                                  !_controlsOpen &&
                                  !MediaQuery.supportsAnnounceOf(context),
                              child: AppText(
                                _answer ?? _readback,
                                key: const ValueKey('current-result'),
                              ),
                            ),
                            if (_ttsError != null)
                              AppText(
                                _ttsError!,
                                style: const TextStyle(
                                  color: AppColors.warning,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (_sceneFeature)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * 0.24,
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SwitchListTile(
                          key: const ValueKey('live-scene-auto'),
                          dense: true,
                          title: const AppText('場景模式'),
                          subtitle: _scene.objectFallback
                              ? AppText(_fallbackMessage)
                              : null,
                          value: _scene.automatic,
                          onChanged:
                              !_controlsOpen &&
                                  (_scene.automatic ||
                                      _scene.available &&
                                          !_scene.restricted &&
                                          _scene.attempts <
                                              _scene.maxSessionAttempts)
                              ? (value) {
                                  if (value) {
                                    unawaited(_startScene());
                                  } else {
                                    _scene.setAutomatic(false);
                                  }
                                }
                              : null,
                        ),
                        if (!_scene.available &&
                            _sourceReady &&
                            _requestedRunning &&
                            _mode == SourceMode.camera)
                          OutlinedButton(
                            key: const ValueKey('live-scene-prepare'),
                            onPressed: _preparingScene ? null : _prepareScene,
                            child: Text(
                              _preparingScene ? '正在準備場景分析…' : '重試場景準備',
                            ),
                          ),
                        Text(
                          _scene.status,
                          key: const ValueKey('live-scene-status'),
                        ),
                        Text(
                          '後端：${_scene.backendStatus}；拒絕原因：${_scene.rejectionDescription}',
                          key: const ValueKey('live-scene-outcome'),
                        ),
                        if (_scene.text != null)
                          Text(
                            _scene.text!,
                            key: const ValueKey('live-scene-result'),
                          ),
                        Text('播音：${_scene.speechStatus}'),
                        if (_scene.serverLimits != null)
                          Text(
                            '伺服器累計 ${_scene.serverLimits!.count}／${_scene.serverLimits!.maxRequests} 次；當前許可餘下 ${_scene.serverLimits!.windowRemaining} 次；仍受費用上限限制。',
                          ),
                        ExpansionTile(
                          key: const ValueKey('live-scene-diagnostics'),
                          title: const Text('場景測試資料'),
                          children: [
                            TextButton(
                              key: const ValueKey('live-scene-test-speech'),
                              onPressed: _scene.canTestSpeech
                                  ? _scene.testSpeech
                                  : null,
                              child: const Text('本機語音測試（不取相／不上傳）'),
                            ),
                            TextButton.icon(
                              key: const ValueKey(
                                'live-scene-copy-diagnostics',
                              ),
                              onPressed: () => Clipboard.setData(
                                ClipboardData(text: _scene.diagnostics),
                              ),
                              icon: const Icon(Icons.copy),
                              label: const Text('複製測試資料'),
                            ),
                            Padding(
                              padding: const EdgeInsets.all(8),
                              child: Text(_scene.diagnostics),
                            ),
                          ],
                        ),
                        if (_scene.preparationCode != null)
                          ExpansionTile(
                            title: const Text('場景準備資料'),
                            children: [Text('初始化狀態：${_scene.preparationCode}')],
                          ),
                        if (_scene.attempts > 0)
                          Text(
                            '本次使用已嘗試 ${_scene.attempts}／${_scene.maxSessionAttempts} 次；估算 US\$${_scene.estimatedUsd.toStringAsFixed(6)}${_scene.usageUnknown ? '（另有未知用量）' : ''}，不是帳單硬上限。',
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('recognition-start-pause'),
                      onPressed: _requestedRunning
                          ? _pauseRecognition
                          : _startRecognition,
                      child: AppText(
                        _requestedRunning
                            ? '暫停辨識'
                            : _statusError != null
                            ? '重新嘗試'
                            : '繼續辨識',
                      ),
                    ),
                  ),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey<String>('vision-settings-button'),
                      focusNode: _settingsFocus,
                      onPressed: _showControls,
                      icon: const Icon(Icons.tune_rounded),
                      label: const AppText('更多操作'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showControls() async {
    if (_controlsOpen || !mounted) return;
    _controlsOpen = true;
    _stopSpeech();
    bool replay = false;
    bool openAccount = false;
    try {
      replay =
          await showModalBottomSheet<bool>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            showDragHandle: true,
            backgroundColor: AppColors.surface,
            barrierColor: Colors.black.withValues(alpha: 0.58),
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
            ),
            builder: (sheetContext) => _LiveControlsSheet(
              contentBuilder: (refresh) => Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        FilledButton.tonalIcon(
                          key: const ValueKey('read-current-result'),
                          onPressed: _sourceReady
                              ? () => Navigator.of(sheetContext).pop(true)
                              : null,
                          icon: const Icon(Icons.replay_rounded),
                          label: const AppText('重播目前結果'),
                        ),
                        if (_photos != null) ...[
                          const SizedBox(height: 12),
                          FilledButton.tonalIcon(
                            onPressed:
                                _photos!.canCapture &&
                                    _sourceReady &&
                                    _mode == SourceMode.camera
                                ? () async {
                                    await _capturePhoto('manual_report');
                                    refresh();
                                  }
                                : null,
                            icon: const Icon(Icons.add_a_photo_outlined),
                            label: const AppText('回報辨識問題並擷取照片'),
                          ),
                          if (_photos!.message != null)
                            Semantics(
                              liveRegion: true,
                              child: AppText(_photos!.message!),
                            ),
                          const PhotoEntry(),
                        ],
                        if (widget.onAccount != null) ...[
                          const SizedBox(height: 12),
                          AccountEntry(
                            onManage: () {
                              openAccount = true;
                              Navigator.of(sheetContext).pop(false);
                            },
                          ),
                        ],
                        const SizedBox(height: 12),
                        const AppText('後置相機朝向要辨識的環境，保持手機穩定。沒有結果不代表前方安全。'),
                      ],
                    ),
                  ),
                  _statusBar(),
                  if (widget.developerControls) _metricStrip(),
                  _controlPanel(refresh: refresh),
                ],
              ),
            ),
          ) ??
          false;
    } finally {
      _controlsOpen = false;
      _announcer.reset();
      if (mounted) _settingsFocus.requestFocus();
    }
    if (openAccount && mounted) {
      widget.onAccount?.call();
      return;
    }
    if (replay && mounted) {
      await _readCurrentResult();
    } else {
      await _announcePendingStatus();
    }
  }

  // ------------------------------------------------------------- 预览区域

  Widget _previewArea() {
    return LayoutBuilder(
      key: const ValueKey('recognition-preview'),
      builder: (context, constraints) {
        final viewSize = Size(constraints.maxWidth, constraints.maxHeight);
        // [VisionSource.frameSize] 与检测框坐标同属一个**已转正**的坐标系
        // （旋转已由原生在采样时逐像素完成），所以这里直接用，
        // 映射时也不再施加旋转——见 [mapDetectionsToScreen] 的说明。
        final fit = DisplayFit.contain(frame: _frameSize, view: viewSize);
        final mapped = mapDetectionsToScreen(detections: _detections, fit: fit);
        // 供 _logHud 报告「映射后的屏幕矩形」——只赋值，不触发重建。
        _lastFit = fit;
        _lastMapped = mapped;

        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            if (_mode == SourceMode.camera && _requestedRunning)
              const VisionPreview()
            else
              _mockScene(),
            // 叠加层不能拦截手势，否则下方的预览收不到事件。
            IgnorePointer(
              child: CustomPaint(
                painter: DetectionBoxPainter(
                  mapped: mapped,
                  showLabels: _showLabels,
                  englishLabels:
                      widget.settings.language == AppLanguage.english,
                  fontFamily: Theme.of(context)
                      .textTheme
                      .bodyMedium
                      ?.fontFamily,
                  textScaler: MediaQuery.textScalerOf(context),
                ),
              ),
            ),
            if (!_sourceReady)
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.background.withValues(alpha: 0.80),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (_requestedRunning && _statusError == null)
                        const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      else
                        const Icon(
                          Icons.error_outline_rounded,
                          color: AppColors.danger,
                          size: 20,
                        ),
                      const SizedBox(width: 10),
                      Flexible(child: AppText(_statusLabel)),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  /// 假数据模式下的背景：网格 + 十字线，让框的位移更容易看出来。
  Widget _mockScene() {
    return CustomPaint(painter: _GridPainter());
  }

  // ------------------------------------------------------------- 状态条

  Widget _statusBar() {
    final hasError = !_sourceReady && _statusError != null;
    final (color, icon, label) = switch ((_sourceReady, hasError)) {
      (true, _) => (AppColors.success, Icons.check_circle_rounded, '辨識中'),
      (_, true) => (AppColors.danger, Icons.error_rounded, '需要處理'),
      _ => (AppColors.warning, Icons.hourglass_top_rounded, '準備中'),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: AppColors.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: const Icon(
                  Icons.visibility_rounded,
                  size: 24,
                  color: AppColors.primary,
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    const AppText(
                      '即時環境辨識',
                      style: TextStyle(
                        color: AppColors.text,
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 2),
                    AppText(
                      _mode == SourceMode.camera ? '後置相機・裝置端 AI' : '模擬資料・介面測試',
                      style: const TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                constraints: const BoxConstraints(minHeight: 34),
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  border: Border.all(color: color.withValues(alpha: 0.65)),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(icon, size: 14, color: color),
                    const SizedBox(width: 5),
                    AppText(
                      label,
                      style: TextStyle(
                        color: color,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (!_sourceReady)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: AppText(
                _status,
                style: TextStyle(color: color, fontSize: 12),
                softWrap: true,
              ),
            ),
          // 失败原因单独一块，**完整**显示，且长按可复制。
          // 理由：这类错误只在真机上出现，用户没有 logcat 可用；
          // 把完整文本摆在屏幕上、允许复制，比让他去翻日志现实得多。
          if (hasError)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: GestureDetector(
                onLongPress: () async {
                  await Clipboard.setData(ClipboardData(text: _statusError!));
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: AppText('錯誤詳情已複製'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                },
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.4),
                    border: Border.all(color: color.withValues(alpha: 0.5)),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: AppText(
                              '${_source?.displayName ?? "來源"}初始化失敗（長按複製）',
                              style: TextStyle(
                                color: color,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Icon(Icons.copy, size: 13, color: color),
                        ],
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        _statusError!,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 10,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------- 控制面板

  void _selectModel(bool pilot) {
    setState(() => _pilotModel = pilot);
    if (_mode == SourceMode.camera) _switchSource(_mode);
  }

  void _setDetectionThreshold(double value) {
    setState(() => _threshold = value);
    _source?.threshold = value;
  }

  Widget _controlPanel({required VoidCallback refresh}) {
    final speechWarning =
        _ttsError ??
        (_ttsLanguage != null && !_speaker.isCantonese && !_screenReader
            ? '目前使用 $_ttsLanguage，並非粵語'
            : null);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (widget.developerControls) ..._developerSettings(refresh),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: _controlToggle(
                  tooltip: _speakEnabled ? '關閉播報' : '開啟播報',
                  label: '自動播報',
                  icon: _speakEnabled
                      ? Icons.volume_up_rounded
                      : Icons.volume_off_rounded,
                  enabled: _speakEnabled,
                  onTap: () {
                    setState(() => _speakEnabled = !_speakEnabled);
                    if (!_speakEnabled) _stopSpeech();
                    refresh();
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _controlToggle(
                  tooltip: _showLabels ? '隱藏標籤' : '顯示標籤',
                  label: '物件標籤',
                  icon: _showLabels
                      ? Icons.label_rounded
                      : Icons.label_off_rounded,
                  enabled: _showLabels,
                  onTap: () {
                    setState(() => _showLabels = !_showLabels);
                    refresh();
                  },
                ),
              ),
            ],
          ),
          if (speechWarning != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: AppText(
                speechWarning,
                style: const TextStyle(color: AppColors.warning, fontSize: 12),
              ),
            ),

          const SizedBox(height: 8),
          if (widget.developerControls) _technicalDetails(),
        ],
      ),
    );
  }

  Widget _controlToggle({
    required String tooltip,
    required String label,
    required IconData icon,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return Semantics(
      button: true,
      toggled: enabled,
      label: context.tr(label),
      child: Tooltip(
        message: tooltip,
        child: Material(
          color: enabled
              ? AppColors.primary.withValues(alpha: 0.14)
              : AppColors.surface,
          shape: RoundedRectangleBorder(
            side: BorderSide(
              color: enabled ? AppColors.primary : AppColors.border,
            ),
            borderRadius: BorderRadius.circular(16),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 56),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Icon(
                      icon,
                      size: 21,
                      color: enabled ? AppColors.primary : AppColors.textMuted,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: AppText(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: enabled
                              ? AppColors.primary
                              : AppColors.textMuted,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Keeps the modal controls in sync with camera diagnostics without rebuilding
/// or resizing the preview behind it.
class _LiveControlsSheet extends StatefulWidget {
  const _LiveControlsSheet({required this.contentBuilder});

  final Widget Function(VoidCallback refresh) contentBuilder;

  @override
  State<_LiveControlsSheet> createState() => _LiveControlsSheetState();
}

class _LiveControlsSheetState extends State<_LiveControlsSheet> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (mounted) setState(() {});
    });
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.82,
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 12, 10),
            child: Row(
              children: <Widget>[
                const Icon(
                  Icons.tune_rounded,
                  color: AppColors.primary,
                  size: 24,
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: AppText(
                    '更多操作',
                    style: TextStyle(
                      color: AppColors.text,
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: context.tr('關閉更多操作'),
                  constraints: const BoxConstraints(
                    minWidth: 56,
                    minHeight: 56,
                  ),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: AppColors.border),
          Expanded(
            child: SingleChildScrollView(
              key: const ValueKey<String>('vision-controls-scroll'),
              padding: const EdgeInsets.only(bottom: 12),
              child: widget.contentBuilder(_refresh),
            ),
          ),
        ],
      ),
    );
  }
}

/// 假数据模式的背景网格，让框的位移幅度可直接目视比较。
class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = const Color(0xFF23303C)
      ..strokeWidth = 1;
    const step = 40.0;
    for (var x = 0.0; x <= size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), p);
    }
    for (var y = 0.0; y <= size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), p);
    }
    final c = Paint()
      ..color = const Color(0xFF2F4256)
      ..strokeWidth = 2;
    canvas.drawLine(
      Offset(size.width / 2, 0),
      Offset(size.width / 2, size.height),
      c,
    );
    canvas.drawLine(
      Offset(0, size.height / 2),
      Offset(size.width, size.height / 2),
      c,
    );
    // 四角标记，用来核对框的边界夹紧是否正确
    final corner = Paint()
      ..color = const Color(0xFF3E566E)
      ..strokeWidth = 3;
    const l = 18.0;
    canvas.drawLine(Offset.zero, const Offset(l, 0), corner);
    canvas.drawLine(Offset.zero, const Offset(0, l), corner);
    canvas.drawLine(
      Offset(size.width, size.height),
      Offset(size.width - l, size.height),
      corner,
    );
    canvas.drawLine(
      Offset(size.width, size.height),
      Offset(size.width, size.height - l),
      corner,
    );
    canvas.drawCircle(
      Offset(size.width / 2, size.height / 2),
      3,
      Paint()..color = const Color(0xFF4C6B87),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _CantoneseSceneSpeaker implements Speaker {
  _CantoneseSceneSpeaker(
    this.coordinator,
    this.available,
    this.isCurrent,
    this.onEvent,
  );
  final SpeechCoordinator coordinator;
  final bool Function() available;
  final bool Function(String) isCurrent;
  final void Function(SceneSpeechEvent) onEvent;
  @override
  Future<void> speak(String text) async {
    if (!available()) throw const SceneFailure('speech-unavailable');
    if (coordinator.owner == SpeechChannel.scene) {
      await coordinator.channel(SpeechChannel.scene).stop();
    }
    await coordinator.speakScene(
      text,
      isCurrent: () => isCurrent(text),
      onEvent: (event) {
        if (isCurrent(text)) onEvent(event);
      },
    );
  }

  @override
  Future<void> stop() async {
    await coordinator.channel(SpeechChannel.scene).stop();
    await coordinator.stopOwned(SpeechChannel.sceneStatus);
  }

  @override
  Future<List<String>> languages() => coordinator.output.languages();
}
