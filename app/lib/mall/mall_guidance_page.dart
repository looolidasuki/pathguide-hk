import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../ui/screen_reader.dart';
import '../route_memory/route_observation_source.dart';
import '../navigation/navigation_help.dart';
import '../navigation/route_speech.dart';
import '../settings/app_settings.dart';
import '../tts/flutter_tts_speaker.dart';
import 'mall_adaptation_store.dart';
import 'mall_camera.dart';
import 'mall_map.dart';
import 'mall_navigation.dart';
import 'mall_recording.dart';
import 'mall_store.dart';
import 'mall_widgets.dart';

class MallGuidancePage extends StatefulWidget {
  const MallGuidancePage({
    super.key,
    required this.settings,
    required this.store,
    required this.saved,
    required this.startId,
    required this.shopId,
    this.previewBuilder,
    this.adaptationStore,
  });

  final AppSettings settings;
  final MallStore store;
  final MallSavedMap saved;
  final String startId, shopId;
  final WidgetBuilder? previewBuilder;
  final MallAdaptationStore? adaptationStore;

  @override
  State<MallGuidancePage> createState() => _MallGuidancePageState();
}

class _MallGuidancePageState extends State<MallGuidancePage>
    with WidgetsBindingObserver, RouteSpeech<MallGuidancePage> {
  late MallSavedMap _saved = widget.saved;
  late final _navigation = MallNavigation(
    _saved.map,
    startId: widget.startId,
    shopId: widget.shopId,
  );
  late final _camera = MallCamera();
  late final Map<String, Uint8List> _references;
  late Map<String, List<Uint8List>> _multiReferences;
  late final Map<String, Uint8List> _entranceImages;
  MallAdaptationStore? _adaptationStore;
  final Set<String> _sessionAdmittedViews = {};
  @override
  late final FlutterTtsSpeaker routeSpeaker;
  late MallCue _displayCue;
  late Timer _timer;
  bool _helpOpen = false;
  Future<bool>? _helpStop;
  bool _polling = false, _wasRunning = false, _ending = false, _saving = false;
  String? _walkingStatus, _unsavedClosure;
  @override
  bool get speechAllowed => !_helpOpen;
  AppSettings get settings => widget.settings;
  MallShop get shop => _saved.map.shops[widget.shopId]!;
  String t(String zh, String en) => mallText(settings, zh, en);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _displayCue = _navigation.cue;
    final features = {
      for (final view in _saved.views) view.viewId: view.featureSha,
    };
    _references = {
      for (final id in _navigation.allReferenceIds)
        id: _saved.media[features[id]]!,
    };
    _multiReferences = {
      for (final entry in _references.entries) entry.key: [entry.value],
    };
    final doorViews = {
      for (final edgeId in shop.entrances.keys)
        _saved.map.segments[edgeId]!.endViewId,
    };
    _entranceImages = {
      for (final v in _saved.views)
        if (doorViews.contains(v.viewId)) v.viewId: _saved.media[v.imageSha]!,
    };
    routeSpeaker = FlutterTtsSpeaker(
      cantoneseOnly: settings.language == AppLanguage.chinese,
      language: settings.language,
      speechRate: settings.speechSpeed.rate,
    );
    _camera.addListener(_cameraChanged);
    _timer = Timer.periodic(const Duration(milliseconds: 800), (_) => _poll());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_start());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer.cancel();
    _camera.removeListener(_cameraChanged);
    _camera.dispose();
    unawaited(stopSpeech());
    super.dispose();
  }

  Future<MallAdaptationStore?> _tryOpenAdaptationStore() async {
    try {
      return await MallAdaptationStore.open();
    } catch (_) {
      return null;
    }
  }

  void _applyAdaptationSnapshot(MallAdaptationSnapshot snapshot) {
    _multiReferences = snapshot.mergeWithBase(_references);
    final weights = <String, int>{
      for (final segId in snapshot.segmentSteps.keys)
        segId: ?snapshot.medianSteps(segId),
    };
    _navigation.updateSegmentWeights(weights);
  }

  Future<void> _recordAdaptation(
    MallConfirmationEvent conf,
    Uint8List feature,
  ) async {
    final store = _adaptationStore;
    if (store == null || _ending) return;
    try {
      final updated = await store.recordConfirmation(
        mallId: _saved.map.id,
        viewId: conf.viewId,
        feature: feature,
        distance: conf.distance,
        completedSegmentId: conf.completedSegmentId,
        segmentSteps: conf.segmentSteps,
        sessionAdmittedViews: _sessionAdmittedViews,
      );
      if (!mounted || _ending) return;
      _applyAdaptationSnapshot(updated);
    } catch (_) {
      // Adaptation is strictly best-effort and never interrupts guidance.
    }
  }

  Future<void> _start() async {
    final store = widget.adaptationStore ?? await _tryOpenAdaptationStore();
    if (store != null && mounted && !_ending) {
      _adaptationStore = store;
      final snapshot = await store.load(_saved.map.id);
      if (mounted && !_ending) {
        _applyAdaptationSnapshot(snapshot);
      }
    }
    await _camera.start(_saved.map.id, _saved.version, walking: true);
    if (!mounted || _ending) return;
    if (!_camera.running) {
      final status = mallCameraStatus(settings, _camera.status);
      if (status != null) await say(status);
      return;
    }
    _navigation.seekPosition(restartCamera: true, now: _camera.now);
    _walkingStatus = null;
    _refresh(force: true);
  }

  void _cameraChanged() {
    if (!mounted) return;
    if (_wasRunning && !_camera.running && !_ending) {
      _navigation.cameraPaused(now: _camera.now);
      _refresh();
    }
    _wasRunning = _camera.running;
    setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        mounted &&
        _displayCue.kind == MallCueKind.cameraPaused) {
      unawaited(say(_message(_displayCue)));
    }
  }

  String? get _walkingWarning => switch (_walkingStatus) {
    'denied' => t(
      '步行訊號未能使用，導航已暫停。請喺設定允許動作與健身，再重新辨認位置，或返回。',
      'Guidance paused. Allow Motion & Fitness in Settings, then recheck your position, or go back.',
    ),
    'unavailable' => t(
      '步行訊號未能使用，導航已暫停。可暫停再開相機重試，或返回。',
      'Walking data unavailable. Guidance paused. Restart the camera to retry, or go back.',
    ),
    'pending' => t(
      '等候動作與健身授權，暫時未能導航。',
      'Waiting for Motion & Fitness permission. Guidance paused.',
    ),
    _ => null,
  };

  Future<void> _poll() async {
    if (!mounted || !_camera.running || _ending) return;
    if (_walkingWarning == null) {
      _navigation.tick(_camera.now);
      _refresh();
    }
    if (_polling) return;
    _polling = true;
    try {
      final floorRefs = {
        for (final id in _navigation.referenceIds) id: _multiReferences[id]!,
      };
      final result = await _camera.observe(
        floorRefs,
        entranceImages: _entranceImages,
        hasSigns:
            _navigation.hasSigns ||
            _navigation.cue.kind == MallCueKind.exitLiftChecking,
      );
      if (!mounted || _ending || !_camera.running || result == null) return;
      final previousWarning = _walkingWarning;
      final status = switch (result.walkingStatus) {
        'available' || 'pending' || 'denied' => result.walkingStatus,
        _ => 'unavailable',
      };
      if (_walkingStatus != status) {
        setState(() => _walkingStatus = status);
      }
      if (_walkingWarning != previousWarning) {
        _navigation.seekPosition(now: _camera.now);
        _refresh(force: true);
        return;
      }
      if (_walkingWarning != null) return;
      _navigation.observe(result.observation, now: _camera.now);
      if (_navigation.lastConfirmation case final conf?
          when _adaptationStore != null) {
        unawaited(_recordAdaptation(conf, result.feature));
      }
      _refresh();
    } finally {
      _polling = false;
    }
  }

  void _repeatGuidance() {
    if (_ending) return;
    String? status;
    if (_camera.running) {
      if (_walkingWarning == null) _navigation.tick(_camera.now);
      if (_navigation.cue != _displayCue) {
        _refresh();
        return;
      }
    } else {
      status = _camera.status == RouteCaptureStatus.paused
          ? _pausedHint
          : mallCameraStatus(settings, _camera.status);
    }
    final current = _navigation.cue;
    if (current != _displayCue) {
      setState(() => _displayCue = current);
    }
    if (status == null &&
        (current.kind == MallCueKind.lost ||
            current.kind == MallCueKind.inLift ||
            current.kind == MallCueKind.exitLiftChecking ||
            current.kind == MallCueKind.cameraPaused)) {
      invalidateSpeech();
      unawaited(say(_message(current)));
      return;
    }
    unawaited(say(status ?? _message(current)));
  }

  Future<void> _pickOtherExitFloor(MallConnector conn) async {
    final plannedFloorId = _saved.map.nodes[conn.toNodeId]!.floorId;
    final otherFloors = [
      for (final floor in _saved.map.floors.values)
        if (floor.id != plannedFloorId) floor,
    ];
    final choice = await showDialog<String?>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(t('選擇實際所在樓層', 'Select your actual floor')),
        children: [
          for (final floor in otherFloors)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(floor.id),
              child: Text(floor.label),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop(''),
            child: Text(t('未錄樓層／唔肯定', 'Unrecorded floor / Not sure')),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    _navigation.confirmExitFloor(
      choice.isEmpty ? null : choice,
      now: _camera.now,
    );
    _refresh(force: true);
  }

  void _pauseForHelp() {
    _helpOpen = true;
    unawaited(stopSpeech());
    _navigation.cameraPaused(now: _camera.now);
    _refresh();
    _helpStop = _camera.stop(reason: RouteCaptureStatus.paused);
  }

  String get _pausedHint => t(
    '相機已暫停。請停低，按「開相機辨認位置」重新核對位置同面向。',
    'Camera paused. Stop and tap “Start camera to check position” to verify your position and facing.',
  );

  void _closeHelp() {
    _helpOpen = false;
    final ticket = speechEpoch;
    final stopped = _helpStop;
    _helpStop = null;
    // Let the underlying route regain focus and wait for the camera stop
    // acknowledgement. A newer interaction supersedes this announcement.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await stopped;
      if (!mounted ||
          _ending ||
          _helpOpen ||
          _camera.running ||
          ticket != speechEpoch ||
          ModalRoute.of(context)?.isCurrent != true ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      _repeatGuidance();
    });
  }

  void _refresh({bool force = false}) {
    final next = _navigation.cue;
    if (!mounted || (!force && next == _displayCue)) return;
    final oldDirection = _displayCue.direction;
    setState(() => _displayCue = next);
    invalidateSpeech();
    if (oldDirection != null && next.kind == MallCueKind.checking) {
      final paused = t(
        '方向提示已暫停，正核對沿途位置。',
        'Directions paused while your position is checked.',
      );
      unawaited(say(paused));
    } else if (next.kind == MallCueKind.checking ||
        next.kind == MallCueKind.ended) {
      if (!MediaQuery.accessibleNavigationOf(context)) {
        unawaited(routeSpeaker.stop());
      }
    } else {
      unawaited(say(_message(next)));
    }
  }

  String _message(MallCue cue) {
    if (cue.kind == MallCueKind.seeking && _walkingWarning != null) {
      return _walkingWarning!;
    }
    final point = cue.landmark;
    String startLabel() => mallStartLabel(settings, _saved.map, widget.startId);
    final turn = cue.direction == null
        ? ''
        : mallDirection(settings, cue.direction!);
    return switch (cue.kind) {
      MallCueKind.cameraPaused => t(
        '相機已中斷，方向提示已暫停。請停低，開相機重新辨認位置同面向。',
        'Camera interrupted. Directions paused. Stop and restart the camera to check your position and facing.',
      ),
      MallCueKind.seeking =>
        point == null
            ? t(
                '正核對起點：${startLabel()}。請企定，保持鏡頭向前。',
                'Checking the recorded start: ${startLabel()}. Stand still with the camera facing forward.',
              )
            : t(
                '方向提示已暫停，正重新辨認位置同面向。最近確認位置係 $point。',
                'Directions paused. Checking your position and facing. Last confirmed at $point.',
              ),
      MallCueKind.alignmentHelp => t(
        '未認到起點。錄製資料係${startLabel()}。請停低，核對樓層同面向，確保鏡頭冇遮擋。可以按重新辨認位置，或者返回再揀起點。',
        'Start not confirmed. Recorded start: ${startLabel()}. Stop, check the floor and facing, and uncover the camera. Recheck position or go back to choose another start.',
      ),
      MallCueKind.recovered => t(
        '已重新確認 $point 同面向。恢復去 ${shop.name} 嘅導航。',
        'Position and facing confirmed again at $point. Guidance to ${shop.name} resumed.',
      ),
      MallCueKind.located => t(
        '已確認 $point。開始去 ${shop.name}。',
        'Confirmed $point. Guidance to ${shop.name} has started.',
      ),
      MallCueKind.checking => t('正核對沿途畫面。', 'Checking the recorded views.'),
      MallCueKind.prepareTurn => t(
        '就到 $point，準備$turn。',
        'Approaching $point. Prepare to $turn.',
      ),
      MallCueKind.turn => t(
        '到 $point，喺呢度$turn。',
        'At $point. ${turn.substring(0, 1).toUpperCase()}${turn.substring(1)} here.',
      ),
      MallCueKind.enterLift => t(
        '到升降機 $point，喺呢度$turn入𨋢，準備去 ${_navigation.plannedFloorLabel ?? ''}。入𨋢後按「已入升降機」。',
        'At lift $point. ${turn.isEmpty ? 'Enter lift' : '${turn.substring(0, 1).toUpperCase()}${turn.substring(1)} into the lift'} for ${_navigation.plannedFloorLabel ?? ''}. Tap “Boarded lift” once inside.',
      ),
      MallCueKind.inLift => t(
        '乘搭 $point 中。上一層位置及步行方向已清除，出𨋢後請核對實際樓層同出口，按「已出升降機」。',
        'Riding $point. Previous floor position and walking directions cleared. After exiting, verify the actual floor and exit, then tap “Exited lift”.',
      ),
      MallCueKind.exitLiftChecking => t(
        '已出升降機，方向提示暫停。請對準出口固定景物並核對實際樓層（預計 ${_navigation.plannedFloorLabel ?? ''}）。',
        'Exited lift. Directions paused. Aim at the fixed exit landmark and confirm the actual floor (planned: ${_navigation.plannedFloorLabel ?? ''}).',
      ),
      MallCueKind.rerouted => t(
        '已確認 $point，改用另一條已錄路線去 ${shop.name}。喺呢度$turn。',
        'Confirmed $point. Using another recorded route to ${shop.name}. ${turn.substring(0, 1).toUpperCase()}${turn.substring(1)} here.',
      ),
      MallCueKind.unmapped =>
        point == null
            ? t(
                '由所揀起點去 ${shop.name} 嘅路段未錄齊。',
                'The recorded route from this starting point to ${shop.name} is incomplete.',
              )
            : t(
                '已確認 $point。由呢度去 ${shop.name} 嘅後段未錄。方向提示已暫停。',
                'Confirmed $point. The rest of the route to ${shop.name} is unrecorded. Directions paused.',
              ),
      MallCueKind.lost =>
        point == null
            ? t(
                '暫時未確認你喺邊。方向提示已暫停。請停低，核對實際樓層同面向，按重新辨認位置。未能確認就請同行者協助。',
                'Position unavailable. Directions paused. Stop, check your actual floor and facing, and recheck position. Ask your companion for help if unsure.',
              )
            : t(
                '暫時未確認你喺邊。上一個確認位置係 $point。方向提示已暫停。請停低，核對面向，按重新辨認位置。未能確認就請同行者協助。',
                'Position unavailable. Last confirmed at $point. Directions paused. Stop, check your facing and recheck position. Ask your companion for help if unsure.',
              ),
      MallCueKind.passageClosed => t(
        '有路段封閉。方向提示已暫停，請停低重新辨認位置。',
        'A passage is closed. Directions paused. Stop and recheck your position.',
      ),
      MallCueKind.arrived => t(
        '已到 ${shop.name} 記錄嘅入口位置。入口喺${mallSide(settings, cue.side!)}。',
        'You have reached the recorded entrance for ${shop.name}. It is ${mallSide(settings, cue.side!)}.',
      ),
      MallCueKind.checkingEntrance => t(
        '請停低，保持行近店門時嘅面向，等候核對入口。',
        'Stop and stay facing in the direction of approach while the entrance is checked.',
      ),
      MallCueKind.ended => t('導航已結束。', 'Guidance ended.'),
    };
  }

  Future<void> _block(String id) async {
    setState(() => _unsavedClosure = id);
    _navigation.blockPassage(id, now: _camera.now);
    _refresh();
    await _saveClosure();
  }

  Future<void> _saveClosure() async {
    final id = _unsavedClosure;
    if (id == null || _saving) return;
    setState(() => _saving = true);
    try {
      final saved = await widget.store.setPassageStatus(
        _saved,
        id,
        blocked: true,
      );
      if (mounted) {
        setState(() {
          _saved = saved;
          _unsavedClosure = null;
        });
        _navigation.updatePassages(saved.map, now: _camera.now);
        _refresh();
      }
    } catch (_) {
      // The live navigation engine already excludes this passage.
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _end() async {
    if (_ending || _saving) return;
    setState(() => _ending = true);
    _navigation.end();
    _refresh();
    final stopped = await _camera.stop();
    if (!mounted) return;
    if (!stopped) {
      setState(() => _ending = false);
      return;
    }
    if (_unsavedClosure case final id?) {
      _saved = MallSavedMap(
        _saved.map.withPassageStatus(id, blocked: true),
        _saved.version,
        _saved.revision,
        _saved.views,
        _saved.media,
      );
    }
    Navigator.of(context).pop(_saved);
  }

  @override
  Widget build(BuildContext context) {
    final waitingForCamera = [
      RouteCaptureStatus.starting,
      RouteCaptureStatus.stopping,
    ].contains(_camera.status);
    final cameraStatus = mallCameraStatus(settings, _camera.status);
    final reportId = _navigation.passageToReport;
    final report = _saved.map.segments[reportId];
    final last = _navigation.lastConfirmed;
    return PopScope<MallSavedMap>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_end());
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(shop.name),
          actions: [
            if (!_ending)
              NavigationHelpButton(
                pause: _pauseForHelp,
                onClose: _closeHelp,
                resumeHint: '關閉求助後，按「開相機辨認位置」重新核對位置同面向。',
              ),
          ],
          leading: IconButton(
            tooltip: t('結束導航並返回', 'End guidance and go back'),
            onPressed: _end,
            icon: const Icon(Icons.arrow_back),
          ),
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (cameraStatus != null) Text(cameraStatus),
              Semantics(
                liveRegion: context.needsLiveRegion,
                child: Text(
                  _message(_displayCue),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              OutlinedButton.icon(
                onPressed: _ending ? null : _repeatGuidance,
                icon: const Icon(Icons.replay),
                label: Text(t('重聽下一步', 'Repeat next instruction')),
              ),
              if (_camera.running) ...[
                MallPreview(
                  key: const ValueKey('mall-guidance-preview'),
                  builder: widget.previewBuilder,
                ),
                if (_displayCue.kind == MallCueKind.enterLift)
                  FilledButton(
                    onPressed: () {
                      _navigation.boardLift(now: _camera.now);
                      _refresh(force: true);
                    },
                    child: Text(t('已入升降機', 'Boarded lift')),
                  )
                else if (_displayCue.kind == MallCueKind.inLift)
                  FilledButton(
                    onPressed: () {
                      _navigation.exitLift(now: _camera.now);
                      _refresh(force: true);
                    },
                    child: Text(t('已出升降機，核對出口', 'Exited lift, check exit')),
                  )
                else if (_displayCue.kind == MallCueKind.exitLiftChecking) ...[
                  if (_navigation.activeLiftConnector case final conn?) ...[
                    FilledButton(
                      onPressed: () {
                        final targetFloor =
                            _saved.map.nodes[conn.toNodeId]!.floorId;
                        _navigation.confirmExitFloor(
                          targetFloor,
                          now: _camera.now,
                        );
                        _refresh();
                      },
                      child: Text(
                        t(
                          '確認已到 ${_navigation.plannedFloorLabel ?? ''}',
                          'Confirm actual floor: ${_navigation.plannedFloorLabel ?? ''}',
                        ),
                      ),
                    ),
                    OutlinedButton(
                      onPressed: () => _pickOtherExitFloor(conn),
                      child: Text(t('我喺其他樓層', 'I am on another floor')),
                    ),
                  ],
                ] else if (_displayCue.kind == MallCueKind.arrived)
                  FilledButton(
                    onPressed: () {
                      _navigation.recheckEntrance(_camera.now);
                      _refresh();
                    },
                    child: Text(t('再確認入口', 'Check entrance again')),
                  )
                else ...[
                  OutlinedButton(
                    onPressed: () {
                      _navigation.seekPosition(now: _camera.now);
                      _refresh(force: true);
                    },
                    child: Text(t('重新辨認位置', 'Recheck position')),
                  ),
                  if (report != null && _unsavedClosure == null)
                    OutlinedButton(
                      onPressed: () => _block(report.id),
                      child: Text(
                        t(
                          '標記 ${_saved.map.nodes[report.fromId]!.name} 至 ${_saved.map.nodes[report.toId]!.name} 封閉',
                          'Mark ${_saved.map.nodes[report.fromId]!.name} to ${_saved.map.nodes[report.toId]!.name} closed',
                        ),
                      ),
                    ),
                ],
                OutlinedButton(
                  onPressed: () =>
                      _camera.stop(reason: RouteCaptureStatus.paused),
                  child: Text(t('暫停導航相機', 'Pause guidance camera')),
                ),
              ] else if (_camera.status == RouteCaptureStatus.stopUnconfirmed)
                OutlinedButton(
                  onPressed: _camera.stop,
                  child: Text(t('重試停止相機', 'Retry stopping camera')),
                )
              else if (!waitingForCamera &&
                  !_ending &&
                  _displayCue.kind != MallCueKind.ended)
                OutlinedButton(
                  onPressed: _camera.supported ? _start : null,
                  child: Text(t('開相機辨認位置', 'Start camera to check position')),
                ),
              OutlinedButton(
                onPressed: () => say(
                  [
                    if (last != null)
                      t(
                        '最近確認位置係 ${last.name}。',
                        'Last confirmed position was ${last.name}.',
                      )
                    else
                      t('暫時未確認你喺邊。', 'Your position has not been confirmed.'),
                    if (_navigation.visibleSign case final sign?)
                      t('鏡頭見到店招 $sign。', 'The camera sees the sign $sign.'),
                  ].join(' '),
                ),
                child: Text(t('我喺邊', 'Where am I?')),
              ),
              if (_unsavedClosure != null) ...[
                Text(
                  t(
                    '封路紀錄未能儲存。請重試，保留到下次開 App。',
                    'The closure could not be saved. Retry to retain it after reopening the app.',
                  ),
                ),
                OutlinedButton(
                  onPressed: _saving ? null : _saveClosure,
                  child: Text(t('重試儲存封路', 'Retry saving closure')),
                ),
              ],
              FilledButton(
                onPressed: _ending || _saving ? null : _end,
                child: Text(t('結束導航', 'End guidance')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
