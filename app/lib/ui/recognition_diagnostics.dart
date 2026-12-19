part of 'demo_page.dart';

extension _RecognitionDiagnostics on _DemoPageState {
  Widget _metricStrip() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
    child: Row(
      spacing: 8,
      children: [
        _metricCard(
          Icons.speed_rounded,
          _fps.toStringAsFixed(1),
          _mode == SourceMode.mock ? '模擬 FPS' : '更新 FPS',
        ),
        _metricCard(
          Icons.bolt_rounded,
          '${_inferenceMs.toStringAsFixed(0)} ms',
          '推理耗時',
        ),
        _metricCard(
          Icons.center_focus_strong_rounded,
          '${_detections.length}',
          '辨識物件',
        ),
      ],
    ),
  );

  Widget _metricCard(IconData icon, String value, String label) => Expanded(
    child: Container(
      constraints: const BoxConstraints(minHeight: 68),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(icon, size: 16, color: AppColors.primary),
              const SizedBox(width: 5),
              Flexible(
                child: AppText(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.fade,
                  softWrap: false,
                  style: const TextStyle(
                    color: AppColors.text,
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          AppText(
            label,
            maxLines: 1,
            style: const TextStyle(color: AppColors.textMuted, fontSize: 10),
          ),
        ],
      ),
    ),
  );

  List<Widget> _developerSettings(VoidCallback refresh) => [
    const AppText('辨識模型'),
    const SizedBox(height: 8),
    SegmentedButton<bool>(
      key: const ValueKey('recognition-model'),
      segments: const <ButtonSegment<bool>>[
        ButtonSegment(value: true, label: AppText('新版十類')),
        ButtonSegment(value: false, label: AppText('原版九類')),
      ],
      selected: <bool>{_pilotModel},
      onSelectionChanged: (selection) {
        _selectModel(selection.single);
        refresh();
      },
    ),
    const SizedBox(height: 8),
    AppText(
      _pilotModel
          ? '10月27日試用版：門辨識仍偏弱，圍欄未有獨立驗證；可切換原版比較。'
          : '原版保留上樓梯及落樓梯，可作辨識比較。',
    ),
    const SizedBox(height: 16),
    Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              const Icon(
                Icons.tune_rounded,
                color: AppColors.primary,
                size: 20,
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: AppText(
                  '辨識信心門檻',
                  style: TextStyle(
                    color: AppColors.text,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: AppColors.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: AppText(
                  _threshold.toStringAsFixed(2),
                  style: const TextStyle(
                    color: AppColors.primary,
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
          Semantics(
            label: context.tr('辨識信心門檻'),
            value: _threshold.toStringAsFixed(2),
            child: Slider(
              key: const ValueKey<String>('detection-threshold'),
              value: _threshold,
              min: 0.05,
              max: 0.95,
              divisions: 18,
              label: _threshold.toStringAsFixed(2),
              onChanged: (v) {
                _setDetectionThreshold(v);
                refresh();
              },
            ),
          ),
        ],
      ),
    ),
    const SizedBox(height: 10),
    _glass(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          AppText(
            '語音播報門檻 · ${widget.settings.speakThreshold.toStringAsFixed(2)}',
            style: const TextStyle(
              color: AppColors.text,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          const AppText(
            '較低會播報更多物件；較高會減少播報。物件亦須達到上方辨識門檻。',
            style: TextStyle(color: AppColors.textMuted, fontSize: 12),
          ),
          Slider(
            key: const ValueKey<String>('speech-threshold'),
            semanticFormatterCallback: (v) => '語音播報門檻 ${(v * 100).round()}%',
            value: widget.settings.speakThreshold,
            min: 0.05,
            max: 0.95,
            divisions: 18,
            label: widget.settings.speakThreshold.toStringAsFixed(2),
            onChanged: (value) {
              _stopSpeech();
              unawaited(widget.settings.setSpeakThreshold(value));
              refresh();
            },
          ),
        ],
      ),
    ),
    const SizedBox(height: 10),
    Row(
      children: <Widget>[
        Expanded(
          child: SegmentedButton<SourceMode>(
            showSelectedIcon: false,
            segments: <ButtonSegment<SourceMode>>[
              ButtonSegment<SourceMode>(
                value: SourceMode.camera,
                label: AppText('相機'),
                icon: Icon(Icons.photo_camera, size: 16),
              ),
              ButtonSegment<SourceMode>(
                value: SourceMode.mock,
                label: AppText('模擬資料'),
                icon: Icon(Icons.grid_on, size: 16),
              ),
            ],
            selected: <SourceMode>{_mode},
            onSelectionChanged: (s) async {
              // 不再按种类写两个分支去调各自的启动函数：
              // 切换来源统一走 _switchSource，它内部同等地处理
              // 「停旧的、起新的、重接流与诊断」。
              if (s.first == _mode) return;
              await _switchSource(s.first);
              refresh();
            },
          ),
        ),
      ],
    ),
  ];

  Widget _technicalDetails() {
    final border = RoundedRectangleBorder(
      side: const BorderSide(color: AppColors.border),
      borderRadius: BorderRadius.circular(16),
    );
    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        key: const PageStorageKey<String>('technical-details'),
        tilePadding: const EdgeInsets.symmetric(horizontal: 14),
        childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
        collapsedBackgroundColor: AppColors.surface,
        backgroundColor: AppColors.surface,
        collapsedShape: border,
        shape: border,
        leading: const Icon(
          Icons.developer_mode_rounded,
          color: AppColors.textMuted,
        ),
        title: const AppText(
          '技術資料',
          style: TextStyle(
            color: AppColors.text,
            fontSize: 14,
            fontWeight: FontWeight.w700,
          ),
        ),
        subtitle: const AppText(
          '答辯及問題診斷使用',
          style: TextStyle(color: AppColors.textMuted, fontSize: 11),
        ),
        children: <Widget>[
          _perfPanel(),
          if (_announcer.history.isNotEmpty) _announceLog(),
          if (!_isIOS)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _fitDebug(
                _lastFit ??
                    DisplayFit.contain(frame: _frameSize, view: _frameSize),
              ),
            ),
        ],
      ),
    );
  }

  /// 几何一致性检查：**分析流尺寸**与**预览流尺寸**是否一致。
  ///
  /// ## 为什么需要这条
  ///
  /// 预览由 CameraX 自己缩放显示，而框的位置由 Dart 用分析流的尺寸算出。
  /// 两条流的宽高比若不同，画面与框就会**系统性错位**——而且不报错。
  /// 这是「预览和框对不上」这类问题最难查的一种成因，所以显式检查。
  ///
  /// 返回 null 表示一致（或无数据可判）。
  String? _geometryWarning() {
    final d = _diagnostics;
    if (d == null || d.frameWidth <= 0 || d.frameHeight <= 0) return null;
    // d.frameWidth/Height 是**原始**帧尺寸；来源报的 frameSize 已是旋转后，
    // 所以比较时把来源的也转回原始尺寸。
    final raw = rotatedFrameSize(_frameSize, _rotationDegrees);
    final same =
        raw.width.round() == d.frameWidth &&
        raw.height.round() == d.frameHeight;
    if (same) return null;
    return '幾何不一致：畫框用 ${raw.width.round()}x${raw.height.round()}，'
        '分析流實際 ${d.frameWidth}x${d.frameHeight} → 框會整體偏移';
  }

  Widget _perfPanel() {
    final style = const TextStyle(
      color: Colors.white,
      fontSize: 12,
      fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
    );
    Widget line(String text, [Color color = Colors.white]) =>
        AppText(text, style: style.copyWith(color: color));

    Widget detail(
      String field,
      String text, {
      Color color = Colors.redAccent,
      double width = 200,
      double fontSize = 9,
    }) => Padding(
      padding: const EdgeInsets.only(top: 2),
      child: SizedBox(
        width: width,
        child: SelectableText(
          text,
          // Keep the scroll offset separate from the tile's expanded flag.
          key: PageStorageKey<String>(field),
          style: style.copyWith(color: color, fontSize: fontSize),
        ),
      ),
    );

    final geo = _geometryWarning();
    final diagnostics = _diagnostics;
    return _glass(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          line(
            '${_mode == SourceMode.mock ? "模擬更新率" : "更新率"}  ${_fps.toStringAsFixed(1)} FPS',
          ),
          line(
            '${_mode == SourceMode.mock ? "模擬耗時" : "推理耗時"}  ${_inferenceMs.toStringAsFixed(1)} ms',
          ),
          line('檢測框   ${_detections.length}'),
          if (geo != null) detail('geometry', geo, width: 210),
          // ---- 诊断计数：这几个数字直接指出链路卡在哪一环 ----
          // 「分析帧」为 0（红色）说明相机分析回路根本没跑起来；
          // 「最高分」低于阈值（橙色）说明模型没给出高分，问题在模型或输入；
          // 「跳过」非空则直接写出被跳过的原因。
          if (diagnostics != null) ...<Widget>[
            line(
              '分析幀   ${diagnostics.analyzedFrames}',
              diagnostics.analyzedFrames == 0 ? Colors.redAccent : Colors.white,
            ),
            if (diagnostics.analyzeErrors > 0)
              line('分析錯誤 ${diagnostics.analyzeErrors}', Colors.redAccent),
            line(
              '分數     ${diagnostics.frameMinScore.toStringAsFixed(2)}'
              '~${diagnostics.frameMaxScore.toStringAsFixed(2)}',
              // Scores above one indicate a decoding error.
              diagnostics.frameMaxScore > 1.0
                  ? Colors.redAccent
                  : diagnostics.frameMaxScore >= _drawThreshold
                  ? Colors.greenAccent
                  : Colors.orangeAccent,
            ),
            if (diagnostics.invalidDetections > 0)
              detail(
                'invalid',
                '無效 ${diagnostics.invalidDetections}\n'
                    '${_invalidReasonText(diagnostics.invalidByReason)}\n'
                    '${diagnostics.invalidSample}',
              ),
            if (diagnostics.decodeStats.isNotEmpty)
              detail(
                'decode',
                diagnostics.decodeStats,
                color: Colors.lightGreenAccent,
                width: 210,
                fontSize: 8,
              ),
            // 只在出现无效检测时显示输入和输出，以免刷屏。
            if (diagnostics.invalidDetections > 0) ...[
              if (diagnostics.inputStats.isNotEmpty)
                detail(
                  'input',
                  '輸入 ${diagnostics.inputStats}',
                  color: Colors.cyan,
                ),
              if (diagnostics.outputStats.isNotEmpty)
                detail(
                  'output',
                  '輸出 ${diagnostics.outputStats}',
                  color: Colors.cyan,
                ),
            ],
            if (diagnostics.bufferState.isNotEmpty)
              detail(
                'buffer',
                diagnostics.bufferState,
                color: Colors.cyanAccent,
                fontSize: 8,
              ),
            if (diagnostics.analyzeErrors > 0 &&
                diagnostics.analyzeError.isNotEmpty)
              detail('error', diagnostics.analyzeError, width: 190),
            if (diagnostics.skippedReason.isNotEmpty)
              detail(
                'skipped',
                diagnostics.skippedReason,
                color: Colors.orangeAccent,
                width: 190,
              ),
          ],
          line(
            '語音     ${_ttsLanguage ?? "尚未就緒"}',
            _speaker.isCantonese ? Colors.greenAccent : Colors.orangeAccent,
          ),
          // 两个阈值分开展示，因为它们管的事不同：
          // 上面那根滑条决定**画不画**，这一行是**说不说**的下限。
          // 不写出来，用户会以为「滑条拉低了怎么还不念」是坏了。
          line(
            '播報門檻 ≥ ${_announcer.minSpeakScore.toStringAsFixed(2)}（低分只畫框）',
            Colors.white70,
          ),
        ],
      ),
    );
  }

  /// 显示这一帧的坐标假设。框画偏时**第一眼**要看这里：
  /// 帧尺寸或旋转角错了，映射必然错，而且不会有任何报错。
  Widget _fitDebug(DisplayFit fit) {
    final style = const TextStyle(color: Colors.white70, fontSize: 10);
    return _glass(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final text in [
            '幀 ${_frameSize.width.toInt()}x${_frameSize.height.toInt()}',
            '旋轉 $_rotationDegrees°',
            'scale ${fit.scale.toStringAsFixed(3)}',
            '留邊 ${fit.dx.toStringAsFixed(0)},${fit.dy.toStringAsFixed(0)}',
          ])
            AppText(text, style: style),
        ],
      ),
    );
  }

  /// 把无效检测的分类计数渲染成一行短文本，例如 `score_out_of_range=8400`。
  ///
  /// 单独成方法而不是写成嵌套插值：嵌套引号极易出错，而这里又只是字符串拼接。
  String _invalidReasonText(Map<String, int> m) {
    if (m.isEmpty) return '(未分類)';
    return m.entries.map((e) => '${e.key}=${e.value}').join(' ');
  }

  Widget _glass({required Widget child}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceRaised,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(16),
      ),
      child: child,
    );
  }

  /// 播报决策日志。展示「为什么播/为什么跳过」，
  /// 是两级防抖真的在工作的直接证据。
  Widget _announceLog() {
    final recent = _announcer.history.reversed.take(3);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (final a in recent)
            AppText(
              '${a.at.hour.toString().padLeft(2, '0')}:'
              '${a.at.minute.toString().padLeft(2, '0')}:'
              '${a.at.second.toString().padLeft(2, '0')}  '
              '${a.label.nameZh}  ${a.reason}',
              style: TextStyle(
                fontSize: 11,
                color: a.reason.contains('跳過')
                    ? Colors.white38
                    : Colors.greenAccent,
              ),
            ),
        ],
      ),
    );
  }

  /// 把 HUD 上的关键数字同步打一行到 logcat（仅 Debug 构建）。
  ///
  /// ## 为什么要有这一行
  ///
  /// 诊断信息原本只画在屏幕上，于是「真机验证」只能靠人眼看屏幕复述数字：
  /// 无法无人值守、无法留证、也无法在远程排查时比对。
  /// 截图虽然能留证，但要读屏幕上的小字仍需人工（或 OCR）。
  ///
  /// 这一行让整条链路变成**可被程序读取**的：帧率、耗时至 UI 的检测框数、
  /// 原生分析帧数、最高分、无效值分类、几何输入、张量布局全在同一行里。
  /// 于是「跑一次真机」= 装包 + 抓 logcat，不需要任何人盯屏幕。
  ///
  /// 字段名刻意用 ASCII，方便 grep：
  ///
  ///     HUD fps=.. inf=..ms det=.. analyzed=.. nativeDet=.. maxScore=.. ...
  ///
  /// 其中 `boxes=` 是**映射之后的屏幕矩形**（最多 3 个），
  /// `paint=` 是画布会实际画出的框数——它按 `DetectionBoxPainter` 的规则
  /// （`rect.width/height < 2` 视为噪点而跳过）算出来。
  /// 这一项直接回答最初那句「HUD 有数字、屏幕上一个框都没有」：
  /// `det>0` 而 `paint=0` 就说明矩形退化或被裁掉，而不是「类别没对上」。
  void _logHud() {
    if (!kDebugMode) return;
    final d = _diagnostics;
    final reasons = d == null || d.invalidByReason.isEmpty
        ? '-'
        : d.invalidByReason.entries.map((e) => '${e.key}=${e.value}').join(',');
    final paint = _lastMapped
        .where((m) => m.rect.width >= 2 && m.rect.height >= 2)
        .length;
    final boxes = _lastMapped
        .take(3)
        .map(
          (m) =>
              '(${m.rect.left.round()},${m.rect.top.round()},'
              '${m.rect.width.round()}x${m.rect.height.round()})',
        )
        .join(' ');
    debugPrint(
      'HUD fps=${_fps.toStringAsFixed(1)} '
      'inf=${_inferenceMs.toStringAsFixed(1)}ms '
      'det=${_detections.length} '
      'paint=$paint '
      'speakMin=${_announcer.minSpeakScore.toStringAsFixed(2)} '
      'boxes=[$boxes] '
      'analyzed=${d?.analyzedFrames ?? -1} '
      'nativeDet=${d?.detectionCount ?? -1} '
      'maxScore=${(d?.frameMaxScore ?? 0).toStringAsFixed(3)} '
      'invalid=${d?.invalidDetections ?? -1} '
      'reasons=$reasons '
      'fit=${_lastFit?.scale.toStringAsFixed(3) ?? '-'} '
      'frame=${d?.frameWidth ?? 0}x${d?.frameHeight ?? 0} '
      'rot=$_rotationDegrees '
      'src=${_frameSize.width.toInt()}x${_frameSize.height.toInt()} '
      'decode=${d?.decodeStats ?? '-'} '
      'skip=${(d?.skippedReason.isNotEmpty ?? false) ? d!.skippedReason : '-'} '
      'err=${(d?.analyzeError.isNotEmpty ?? false) ? d!.analyzeError : '-'}',
    );
  }
}
