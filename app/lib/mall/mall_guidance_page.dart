import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import '../route_memory/route_observation_source.dart';
import '../settings/app_settings.dart';
import '../tts/flutter_tts_speaker.dart';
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
  });

  final AppSettings settings;
  final MallStore store;
  final MallSavedMap saved;
  final String startId, shopId;
  final WidgetBuilder? previewBuilder;

  @override
  State<MallGuidancePage> createState() => _MallGuidancePageState();
}

class _MallGuidancePageState extends State<MallGuidancePage>
    with WidgetsBindingObserver {
  late MallSavedMap _saved = widget.saved;
  late final _navigation = MallNavigation(
    _saved.map,
    startId: widget.startId,
    shopId: widget.shopId,
  );
  late final _camera = MallCamera();
  late final Map<String, Uint8List> _references;
  late final Map<String, Uint8List> _entranceImages;
  late final FlutterTtsSpeaker _speaker;
  late MallCue _displayCue;
  late Timer _timer;
  bool _polling = false, _wasRunning = false, _ending = false, _saving = false;
  String? _walkingStatus, _unsavedClosure;
  int _speechEpoch = 0;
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
      for (final id in _navigation.referenceIds)
        id: _saved.media[features[id]]!,
    };
    final doorViews = {
      for (final edgeId in shop.entrances.keys)
        _saved.map.segments[edgeId]!.endViewId,
    };
    _entranceImages = {
      for (final v in _saved.views)
        if (doorViews.contains(v.viewId)) v.viewId: _saved.media[v.imageSha]!,
    };
    _speaker = FlutterTtsSpeaker(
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
    _speechEpoch++;
    unawaited(_speaker.stop());
    super.dispose();
  }

  Future<void> _start() async {
    _navigation.seekPosition(restartCamera: true, now: _camera.now);
    _walkingStatus = null;
    _refresh();
    await _camera.start(_saved.map.id, _saved.version, walking: true);
  }

  void _cameraChanged() {
    if (!mounted) return;
    if (_wasRunning && !_camera.running && !_ending) {
      _navigation.cameraPaused();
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
      unawaited(_say(_message(_displayCue)));
    }
  }

  Future<void> _poll() async {
    if (!mounted || !_camera.running || _ending) return;
    _navigation.tick(_camera.now);
    _refresh();
    if (_polling) return;
    _polling = true;
    try {
      final result = await _camera.observe(
        _references,
        entranceImages: _entranceImages,
        hasSigns: _navigation.hasSigns,
      );
      if (!mounted || _ending || !_camera.running || result == null) return;
      if (_walkingStatus != result.walkingStatus) {
        setState(() => _walkingStatus = result.walkingStatus);
      }
      _navigation.observe(result.observation, now: _camera.now);
      _refresh();
    } finally {
      _polling = false;
    }
  }

  Future<void> _say(String text) async {
    final ticket = ++_speechEpoch;
    final accessible = MediaQuery.accessibleNavigationOf(context);
    try {
      if (accessible) {
        if (MediaQuery.supportsAnnounceOf(context)) {
          await SemanticsService.sendAnnouncement(
            View.of(context),
            text,
            Directionality.of(context),
          );
        }
      } else {
        await _speaker.stop();
        if (mounted && ticket == _speechEpoch) await _speaker.speak(text);
      }
    } catch (_) {
      // The same status remains available to read in the page.
    }
  }

  void _refresh() {
    final next = _navigation.cue;
    if (!mounted || next == _displayCue) return;
    final oldDirection = _displayCue.direction;
    setState(() => _displayCue = next);
    _speechEpoch++;
    if (oldDirection != null && next.kind == MallCueKind.checking) {
      unawaited(
        _say(
          t(
            '方向提示已暫停，正核對沿途位置。',
            'Directions paused while your position is checked.',
          ),
        ),
      );
      return;
    }
    if (next.kind == MallCueKind.checking || next.kind == MallCueKind.ended) {
      if (!MediaQuery.accessibleNavigationOf(context)) {
        unawaited(_speaker.stop());
      }
    } else {
      unawaited(_say(_message(next)));
    }
  }

  String _message(MallCue cue) {
    final point = cue.landmark;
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
            ? t('正辨認已揀起點同面向。', 'Checking the selected start and heading.')
            : t(
                '方向提示已暫停，正重新辨認位置同面向。最近確認位置係 $point。',
                'Directions paused. Checking your position and facing. Last confirmed at $point.',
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
      MallCueKind.lost => t(
        '暫時未確認你喺邊。上一個確認位置係 $point。方向提示已暫停。',
        'Position unavailable. Last confirmed at $point. Directions paused.',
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
    final announce = MediaQuery.accessibleNavigationOf(context);
    return PopScope<MallSavedMap>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_end());
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(shop.name),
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
                liveRegion: announce && !MediaQuery.supportsAnnounceOf(context),
                child: Text(
                  _message(_displayCue),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              if (_walkingStatus == 'denied' || _walkingStatus == 'unavailable')
                Text(
                  t(
                    '步行訊號未能使用，未能更新沿途位置。可喺系統設定允許動作與健身。',
                    'Walking data is unavailable. Your position along the route cannot update. You can allow Motion & Fitness in Settings.',
                  ),
                ),
              if (_camera.running) ...[
                MallPreview(
                  key: const ValueKey('mall-guidance-preview'),
                  builder: widget.previewBuilder,
                ),
                if (_displayCue.kind == MallCueKind.arrived)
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
                      _refresh();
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
                onPressed: () => _say(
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
