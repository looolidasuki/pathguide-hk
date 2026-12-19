import 'package:flutter/material.dart';

import '../settings/app_settings.dart';
import 'mall_map.dart';
import 'mall_recording.dart';
import 'mall_widgets.dart';

enum MallPointKind { start, waypoint, door }

const mallDirectionButtons = [
  (MallDirection.left, '左', 'Left'),
  (MallDirection.straight, '直行', 'Straight'),
  (MallDirection.right, '右', 'Right'),
];

typedef MallPointEntry = ({
  String name,
  String? existingNodeId,
  MallDirection facing,
  MallDoorDetails? door,
});

// This selection describes a saved orientation, not a turn instruction.
String mallStartFacing(AppSettings settings, MallDirection direction) =>
    switch (direction) {
      MallDirection.left => mallText(
        settings,
        '拍攝方向左邊',
        'Left of the photographed direction',
      ),
      MallDirection.straight => mallText(
        settings,
        '沿拍攝方向',
        'Along the photographed direction',
      ),
      MallDirection.right => mallText(
        settings,
        '拍攝方向右邊',
        'Right of the photographed direction',
      ),
    };

class MallPointDialog extends StatefulWidget {
  const MallPointDialog({
    super.key,
    required this.settings,
    required this.kind,
    required this.nodes,
    required this.shops,
    required this.photoLabels,
    required this.nearbySignLabels,
  });
  final AppSettings settings;
  final MallPointKind kind;
  final List<MallNode> nodes;
  final List<MallShop> shops;
  final List<String> photoLabels, nearbySignLabels;
  @override
  State<MallPointDialog> createState() => _MallPointDialogState();
}

class _MallPointDialogState extends State<MallPointDialog> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(
    text: widget.photoLabels.firstOrNull,
  );
  final _detail = TextEditingController();
  final _aliases = TextEditingController();
  static const _new = 'new';
  String _node = _new, _shop = _new;
  MallDirection _facing = MallDirection.straight;
  MallSide? _side;
  bool get _start => widget.kind == MallPointKind.start;
  bool get _door => widget.kind == MallPointKind.door;
  String t(String zh, String en) => mallText(widget.settings, zh, en);

  @override
  void dispose() {
    for (final controller in [_name, _detail, _aliases]) {
      controller.dispose();
    }
    super.dispose();
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    bool required = true,
    String? hint,
  }) => TextFormField(
    controller: controller,
    decoration: InputDecoration(labelText: label, hintText: hint),
    maxLength: 120,
    validator: (value) => required && !MallMap.validLabel(value!.trim())
        ? t('請填寫', 'Required')
        : null,
  );

  void _submit() {
    if (!_form.currentState!.validate()) return;
    final name = _name.text.trim();
    Navigator.pop(context, (
      name: name,
      facing: _facing,
      existingNodeId: _node == _new ? null : _node,
      door: !_door
          ? null
          : MallDoorDetails(
              name: name,
              side: _side!,
              detail: _detail.text.trim(),
              aliases: _aliases.text
                  .split(RegExp('[,，、]'))
                  .map((value) => value.trim())
                  .where((value) => value.isNotEmpty)
                  .toSet()
                  .toList(),
              existingShopId: _shop == _new ? null : _shop,
            ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final nodes = widget.nodes;
    final shops = widget.shops;
    return AlertDialog(
      title: Text(switch (widget.kind) {
        MallPointKind.start => t('確認起點', 'Confirm starting point'),
        MallPointKind.waypoint => t('確認分叉', 'Confirm junction'),
        MallPointKind.door => t('確認店名同入口', 'Confirm shop name and entrance'),
      }),
      scrollable: true,
      content: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (nodes.isNotEmpty)
              DropdownButtonFormField<String>(
                initialValue: _node,
                isExpanded: true,
                decoration: InputDecoration(labelText: t('位置', 'Position')),
                items: [
                  DropdownMenuItem(
                    value: _new,
                    child: Text(t('新位置', 'New position')),
                  ),
                  for (final node in nodes)
                    DropdownMenuItem(value: node.id, child: Text(node.name)),
                ],
                onChanged: (value) => setState(() => _node = value!),
              ),
            if (!_door && _node == _new) ...[
              _PhotoNameOptions(
                settings: widget.settings,
                photoLabels: widget.photoLabels,
                onSelected: (label) => _name.text = label,
              ),
              _field(
                _name,
                _start ? t('起點名稱', 'Start name') : t('位置名稱', 'Position name'),
                hint: _start
                    ? t('例如 A 入口內側', 'For example, inside entrance A')
                    : null,
              ),
            ],
            if (_start) ...[
              Text(
                t(
                  '起點方向（以相片嘅拍攝方向為準）',
                  'Starting direction relative to the photo',
                ),
              ),
              const SizedBox(height: 8),
              SegmentedButton<MallDirection>(
                style: SegmentedButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 8,
                  ),
                ),
                showSelectedIcon: false,
                segments: [
                  for (final (direction, zh, en) in mallDirectionButtons)
                    ButtonSegment(
                      value: direction,
                      label: Text(
                        t(zh, en),
                        textAlign: TextAlign.center,
                        semanticsLabel: mallStartFacing(
                          widget.settings,
                          direction,
                        ),
                      ),
                    ),
                ],
                selected: {_facing},
                onSelectionChanged: (value) =>
                    setState(() => _facing = value.single),
              ),
            ],
            if (_door) ...[
              if (shops.isNotEmpty)
                DropdownButtonFormField<String>(
                  initialValue: _shop,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: t('店舖', 'Shop')),
                  items: [
                    DropdownMenuItem(
                      value: _new,
                      child: Text(t('新店舖', 'New shop')),
                    ),
                    for (final shop in shops)
                      DropdownMenuItem(
                        value: shop.id,
                        child: Text(
                          shop.detail.isEmpty
                              ? shop.name
                              : '${shop.name} · ${shop.detail}',
                        ),
                      ),
                  ],
                  onChanged: (id) {
                    final shop = shops
                        .where((shop) => shop.id == id)
                        .firstOrNull;
                    setState(() {
                      _shop = id!;
                      _name.text =
                          shop?.name ?? widget.photoLabels.firstOrNull ?? '';
                      _detail.text = shop?.detail ?? '';
                      _aliases.text = shop?.aliases.join(', ') ?? '';
                    });
                  },
                ),
              if (_shop == _new)
                _PhotoNameOptions(
                  settings: widget.settings,
                  photoLabels: widget.photoLabels,
                  nearbyLabels: widget.nearbySignLabels,
                  isShopName: true,
                  onSelected: (label) => _name.text = label,
                ),
              _field(_name, t('店名', 'Shop name')),
              _field(
                _detail,
                t('舖號或附近路標', 'Unit or nearby landmark'),
                required: false,
              ),
              _field(
                _aliases,
                t('別名，用逗號分隔', 'Aliases, separated by commas'),
                required: false,
              ),
              DropdownButtonFormField<MallSide>(
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: t('行近時入口喺你邊一側', 'Entrance side as you approached'),
                ),
                items: [
                  for (final side in MallSide.values)
                    DropdownMenuItem(
                      value: side,
                      child: Text(mallSide(widget.settings, side)),
                    ),
                ],
                onChanged: (value) => _side = value,
                validator: (value) => value == null
                    ? t('請揀入口一側', 'Choose the entrance side')
                    : null,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(t('確認記低', 'Confirm and record')),
        ),
      ],
    );
  }
}

class _PhotoNameOptions extends StatelessWidget {
  const _PhotoNameOptions({
    required this.settings,
    required this.photoLabels,
    required this.onSelected,
    this.isShopName = false,
    this.nearbyLabels = const [],
  });

  final AppSettings settings;
  final List<String> photoLabels, nearbyLabels;
  final ValueChanged<String> onSelected;
  final bool isShopName;

  @override
  Widget build(BuildContext context) {
    String t(String zh, String en) => mallText(settings, zh, en);
    final alternatives = {...photoLabels.skip(1), ...nearbyLabels}
      ..remove(photoLabels.firstOrNull);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          photoLabels.isEmpty
              ? t(
                  '相片未讀到文字，可以手動輸入。',
                  'No text was read. You can enter a name manually.',
                )
              : t(
                  '已填入相片讀到嘅文字，請核對。',
                  'Check the name filled in from the photo.',
                ),
        ),
        if (alternatives.isNotEmpty)
          Wrap(
            spacing: 8,
            children: [
              for (final label in alternatives.take(4))
                ActionChip(
                  label: Text(
                    isShopName
                        ? t('用「$label」做店名', 'Use “$label” as shop name')
                        : t('用「$label」做位置名稱', 'Use “$label” as position name'),
                  ),
                  onPressed: () => onSelected(label),
                ),
            ],
          ),
      ],
    );
  }
}

class MallSignNameDialog extends StatefulWidget {
  const MallSignNameDialog({
    super.key,
    required this.settings,
    required this.sign,
    required this.duringRecording,
  });
  final AppSettings settings;
  final MallSignDraft sign;
  final bool duringRecording;
  @override
  State<MallSignNameDialog> createState() => _MallSignNameDialogState();
}

class _MallSignNameDialogState extends State<MallSignNameDialog> {
  late final _value = TextEditingController(text: widget.sign.suggestion);
  String t(String zh, String en) => mallText(widget.settings, zh, en);

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(t('覆核店名', 'Review sign name')),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.sign.confirmedName == null)
          _PhotoNameOptions(
            settings: widget.settings,
            photoLabels: widget.sign.capture.recognizedLabels,
            isShopName: true,
            onSelected: (label) => setState(() => _value.text = label),
          ),
        TextField(
          controller: _value,
          maxLength: 120,
          decoration: InputDecoration(labelText: t('店名', 'Shop name')),
          onChanged: (_) => setState(() {}),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(
          widget.duringRecording
              ? t('稍後覆核', 'Review later')
              : t('取消', 'Cancel'),
        ),
      ),
      FilledButton(
        onPressed: MallMap.validLabel(_value.text.trim())
            ? () => Navigator.pop(context, _value.text.trim())
            : null,
        child: Text(t('採用店名', 'Use this name')),
      ),
    ],
  );
}
