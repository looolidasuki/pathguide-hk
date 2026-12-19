import 'dart:async';

import '../vision/detection.dart';
import '../vision/labels.dart';
import '../vision/frame_region.dart';
import '../vision/result_summary.dart';

/// Default speech confidence threshold, independently adjustable from drawing.
/// 0.70 is a legacy default from the old bin model. It has not been calibrated
/// for the nine-class model and is not a probability of correctness.
const double kMinSpeakScore = 0.70;

/// 真正发声的接口。抽出来是为了让 [Announcer] 的取舍逻辑能被单测覆盖——
/// 播报判定的 bug（该说的没说、不该说的重复说）在真机上极难复现和定位。
abstract class Speaker {
  Future<void> speak(String text);
  Future<void> stop();

  /// 可用语言标签，用于确认粤语包是否存在。
  Future<List<String>> languages();
}

/// Distinguish a completed output request from one dropped by priority.
/// Screen reader submission does not confirm audible playback.
abstract interface class CoordinatedSpeaker implements Speaker {
  Future<bool> trySpeak(String text, {required bool Function() isCurrent});
}

/// 什么都说不做的扬声器，供桌面调试与测试使用。
class NullSpeaker implements Speaker {
  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<List<String>> languages() async => const <String>[];
}

/// 一条待播报记录，供 UI 与测试观察。
class Announcement {
  const Announcement({
    required this.label,
    required this.score,
    required this.text,
    required this.at,
    required this.reason,
  });

  final Label label;
  final double score;
  final String text;
  final DateTime at;

  /// 为什么播报（或为什么不播报）。写进 UI 便于现场解释，
  /// 也是答辩时证明「防抖真的在干活」的证据。
  final String reason;
}

/// Select a short summary from the latest frame; never queue camera results.
/// New classes bypass the repeat cooldown. An in-flight utterance finishes
/// before another frame is considered, so results cannot interrupt each other.
class Announcer {
  Announcer({
    required Speaker speaker,
    this.perClassCooldown = const Duration(seconds: 5),
    this.globalCooldown = const Duration(seconds: 5),
    this.minSpeakScore = kMinSpeakScore,
    this.maxLabelsPerAnnouncement = 3,
    DateTime Function()? clock,
    // prefer_initializing_formals 建议改成 `required this._speaker`，
    // 但那会把下划线私有名暴露成公开参数标签，宁可保留显式赋值。
    // ignore: prefer_initializing_formals
  }) : _speaker = speaker,
       _clock = clock ?? DateTime.now;

  final Speaker _speaker;

  /// 同一个类别的重复播报冷却。
  final Duration perClassCooldown;

  /// Repeat pacing; a newly observed class bypasses this interval.
  final Duration globalCooldown;
  final int maxLabelsPerAnnouncement;

  /// 低于此分数的检出**不播报**（仍会画在屏幕上）。见 [kMinSpeakScore]。
  double minSpeakScore;

  final DateTime Function() _clock;

  final _lastByRegion = <(int, FrameRegion), DateTime>{};
  DateTime? _lastAny;

  /// 已播报历史（保留最近 50 条），供 UI 展示。
  final List<Announcement> history = <Announcement>[];

  /// 最近一次播报的完成 future。
  ///
  /// 对外暴露它有两个必要理由：
  /// 1. **可测试**：`_speak` 是异步的，`onFrame` 返回时 Speaker 还没被调用，
  ///    测试若立刻断言就会看到空列表（本项目实际踩过）；
  /// 2. 调用方需要知道「上一句说完了没有」才能决定是否打断。
  Future<void>? get lastSpeech => _lastSpeech;
  Future<void>? _lastSpeech;

  bool _speaking = false;
  bool get isSpeaking => _speaking;

  /// 是否启用播报。关掉后仍会记录「本该播报」的决策，便于演示防抖逻辑。
  bool _enabled = true;
  int _speechGeneration = 0;
  bool get enabled => _enabled;
  set enabled(bool value) {
    if (!value && _enabled) ++_speechGeneration;
    _enabled = value;
  }

  /// Withdraw both pending and playing observations when their evidence expires.
  Future<void> cancel() {
    enabled = false;
    ++_speechGeneration;
    return _speaker.stop();
  }

  /// 处理一帧检测结果，决定是否播报。
  ///
  /// 返回值是**本帧实际发起播报**的那一条（没有则为 null）。
  Announcement? onFrame(List<Detection> detections, {bool force = false}) {
    if (maxLabelsPerAnnouncement <= 0 || detections.isEmpty || _speaking) {
      return null;
    }

    final now = _clock();
    final candidates =
        frameObjects(
          detections,
          minScore: minSpeakScore,
          onRejected: (label, score) => _record(
            label,
            score,
            '-',
            now,
            '跳過：分數 ${score.toStringAsFixed(2)} 無效或低於播報門檻 ${minSpeakScore.toStringAsFixed(2)}',
          ),
        )..removeWhere((c) {
          final reason = _rejectReason((c.label.id, c.region), now, force);
          if (reason == null) return false;
          _record(c.label, c.score, '-', now, '跳過：$reason');
          return true;
        });

    // Within one priority, pick each class's best region before repeats.
    // Apply cooldown first so skipped regions remain eligible on later frames.
    candidates.sort((a, b) {
      if (a.region != b.region) {
        if (a.region == FrameRegion.center) return -1;
        if (b.region == FrameRegion.center) return 1;
      }
      final score = b.score.compareTo(a.score);
      if (score != 0) return score;
      final id = a.label.id.compareTo(b.label.id);
      return id != 0 ? id : a.region.index.compareTo(b.region.index);
    });
    final selected = <FrameObject>[];
    for (final rank in [0, 1, 2]) {
      final seen = <int>{};
      final repeats = <FrameObject>[];
      for (final c in candidates) {
        if (_rank(c.label) != rank) continue;
        (seen.add(c.label.id) ? selected : repeats).add(c);
        if (selected.length == maxLabelsPerAnnouncement) break;
      }
      selected.addAll(repeats.take(maxLabelsPerAnnouncement - selected.length));
      if (selected.length == maxLabelsPerAnnouncement) break;
    }
    if (selected.isEmpty) return null;
    final text = selected
        .map((c) => '${c.region.zh}${announceTextFor(c.label)}')
        .join('、');
    final generation = _speechGeneration;
    _lastSpeech = _speak(text).then((delivered) {
      if (generation != _speechGeneration) return;
      final at = _clock();
      for (final c in selected) {
        if (delivered) {
          _lastByRegion[(c.label.id, c.region)] = at;
          _lastByRegion[(c.label.id, FrameRegion.unknown)] = at;
          _lastAny = at;
        }
        _record(
          c.label,
          c.score,
          text,
          at,
          !delivered
              ? '跳過：未完成播報'
              : force
              ? '強制播報'
              : '正常播報',
        );
      }
    });
    return Announcement(
      label: selected.last.label,
      score: selected.last.score,
      text: text,
      at: now,
      reason: '待播報',
    );
  }

  String? _rejectReason((int, FrameRegion) key, DateTime now, bool force) {
    if (force) return null;
    final last = _lastByRegion[key];
    if (last != null && now.difference(last) < perClassCooldown) {
      return '同類冷卻未過';
    }
    final any = _lastAny;
    if (last != null && any != null && now.difference(any) < globalCooldown) {
      return '全局冷卻未過';
    }
    return null;
  }

  /// 排序权重：P0 先，其次 P1，最后其余。与 `kAnnouncementOrder` 同源。
  static int _rank(Label label) => switch (label.priority) {
    'P0' => 0,
    'P1' => 1,
    _ => 2,
  };

  void _record(
    Label label,
    double score,
    String text,
    DateTime at,
    String reason,
  ) {
    history.add(
      Announcement(
        label: label,
        score: score,
        text: text,
        at: at,
        reason: reason,
      ),
    );
    if (history.length > 50) history.removeAt(0);
  }

  Future<bool> _speak(String text) async {
    if (!enabled) return false;
    final generation = _speechGeneration;
    _speaking = true;
    try {
      final speaker = _speaker;
      if (speaker is CoordinatedSpeaker) {
        return await speaker.trySpeak(
          text,
          isCurrent: () => enabled && generation == _speechGeneration,
        );
      }
      await speaker.stop();
      // 暫停後即使重新啟用，也不能把上一個場景的待播語音讀出。
      if (!enabled || generation != _speechGeneration) return false;
      await speaker.speak(text);
      return true;
    } finally {
      _speaking = false;
    }
  }

  /// 清空冷却状态。切换视频/重新开始时用，否则新场景的第一个目标
  /// 会被上一个场景遗留的冷却压掉。
  void reset() {
    ++_speechGeneration;
    _lastByRegion.clear();
    _lastAny = null;
    history.clear();
    _lastSpeech = null;
  }
}

/// Category only, independent of camera orientation.
String announceTextFor(Label label) => label.nameZh;
