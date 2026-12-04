import 'package:flutter/material.dart';

import '../route_memory/route_package.dart';
import '../settings/app_settings.dart';
import 'mall_guidance_page.dart';
import 'mall_map.dart';
import 'mall_record_page.dart';
import 'mall_recording.dart';
import 'mall_store.dart';
import 'mall_widgets.dart';

class MallPage extends StatefulWidget {
  const MallPage({
    super.key,
    required this.settings,
    this.openStore,
    this.previewBuilder,
  });

  final AppSettings settings;
  final Future<MallStore> Function()? openStore;
  final WidgetBuilder? previewBuilder;

  @override
  State<MallPage> createState() => _MallPageState();
}

class _MallPageState extends State<MallPage> {
  late Future<(MallStore, List<RouteLibraryEntry>)> _library = _load();
  bool _opening = false;
  String? _notice;
  String t(String zh, String en) => mallText(widget.settings, zh, en);

  Future<(MallStore, List<RouteLibraryEntry>)> _load() async {
    final store = await (widget.openStore?.call() ?? MallStore.open());
    return (store, await store.list());
  }

  void _refreshLibrary() {
    final next = _load();
    setState(() {
      _library = next;
    });
  }

  Future<void> _open(MallStore store, RouteLibraryEntry entry) async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _notice = null;
    });
    try {
      final saved = await store.read(entry);
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => _MallSearchPage(
            settings: widget.settings,
            store: store,
            initial: saved,
            previewBuilder: widget.previewBuilder,
          ),
        ),
      );
      if (mounted) _refreshLibrary();
    } catch (_) {
      if (mounted) {
        _notice = t(
          '未能開啟呢個商場嘅已錄路網。',
          'The recorded map for this mall could not be opened.',
        );
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(t('商場搵舖', 'Find a shop'))),
    body: SafeArea(
      child: FutureBuilder(
        future: _library,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final library = snapshot.data;
          if (library == null) {
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(t('未能開啟本機商場路網。', 'Could not open local mall maps.')),
                OutlinedButton(
                  onPressed: _refreshLibrary,
                  child: Text(t('重試', 'Retry')),
                ),
              ],
            );
          }
          final (store, entries) = library;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_notice != null)
                Semantics(liveRegion: true, child: Text(_notice!)),
              if (entries.isEmpty)
                Text(t('呢部手機未有商場路網。', 'This phone has no mall maps yet.')),
              for (final entry in entries)
                ListTile(
                  title: Text(entry.name),
                  subtitle: entry.problem == null
                      ? null
                      : Text(t('資料未能核對', 'Map could not be verified')),
                  trailing: const Icon(Icons.chevron_right),
                  enabled: !_opening && entry.problem == null,
                  onTap: entry.problem == null
                      ? () => _open(store, entry)
                      : null,
                ),
              FilledButton(
                onPressed: _opening
                    ? null
                    : () async {
                        final saved = await _record(
                          context,
                          widget.settings,
                          store,
                          widget.previewBuilder,
                          existingNames: entries.map((entry) => entry.name),
                        );
                        if (mounted && saved != null) _refreshLibrary();
                      },
                child: Text(t('新增商場並錄路', 'Add mall and record')),
              ),
            ],
          );
        },
      ),
    ),
  );
}

Future<MallSavedMap?> _record(
  BuildContext context,
  AppSettings settings,
  MallStore store,
  WidgetBuilder? previewBuilder, {
  MallSavedMap? existing,
  Iterable<String> existingNames = const [],
}) async {
  final draft = await showDialog<MallRecording>(
    context: context,
    builder: (_) => _MallSetupDialog(
      settings: settings,
      existing: existing,
      existingNames: existingNames,
    ),
  );
  if (!context.mounted || draft == null) return null;
  return Navigator.of(context).push<MallSavedMap>(
    MaterialPageRoute(
      builder: (_) => MallRecordPage(
        settings: settings,
        recording: draft,
        store: store,
        previewBuilder: previewBuilder,
      ),
    ),
  );
}

class _MallSetupDialog extends StatefulWidget {
  const _MallSetupDialog({
    required this.settings,
    required this.existingNames,
    this.existing,
  });
  final AppSettings settings;
  final MallSavedMap? existing;
  final Iterable<String> existingNames;

  @override
  State<_MallSetupDialog> createState() => _MallSetupDialogState();
}

class _MallSetupDialogState extends State<_MallSetupDialog> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController(), _floor = TextEditingController();
  late String? _floorId = widget.existing?.map.floors.keys.first;
  String t(String zh, String en) => mallText(widget.settings, zh, en);

  @override
  void dispose() {
    _name.dispose();
    _floor.dispose();
    super.dispose();
  }

  void _continue() {
    if (!_form.currentState!.validate()) return;
    final map = widget.existing?.map;
    final label = _floor.text.trim();
    final known = map?.floors.values
        .where((floor) => floor.label.toLowerCase() == label.toLowerCase())
        .firstOrNull;
    final floor =
        map?.floors[_floorId] ??
        known ??
        MallFloor(MallRecording.newId(), label);
    Navigator.of(context).pop(
      MallRecording(
        id: map?.id ?? MallRecording.newId(),
        name: map?.name ?? _name.text.trim(),
        floor: floor,
        existing: widget.existing,
      ),
    );
  }

  Widget _label(TextEditingController controller, String label) =>
      TextFormField(
        controller: controller,
        decoration: InputDecoration(labelText: label),
        maxLength: 120,
        validator: (value) {
          final label = value!.trim();
          if (!MallMap.validLabel(label)) return t('請填寫', 'Required');
          if (controller == _name &&
              widget.existingNames.any(
                (name) => name.toLowerCase() == label.toLowerCase(),
              )) {
            return t(
              '請開返同名商場嘅路網補錄。',
              'Open the existing mall map to add recordings.',
            );
          }
          return null;
        },
      );

  @override
  Widget build(BuildContext context) {
    final map = widget.existing?.map;
    return AlertDialog(
      title: Text(t('商場同樓層', 'Mall and floor')),
      scrollable: true,
      content: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (map == null)
              _label(_name, t('商場名稱', 'Mall name'))
            else ...[
              Text(map.name),
              DropdownButtonFormField<String>(
                initialValue: _floorId ?? 'new',
                isExpanded: true,
                decoration: InputDecoration(labelText: t('樓層', 'Floor')),
                items: [
                  for (final floor in map.floors.values)
                    DropdownMenuItem(value: floor.id, child: Text(floor.label)),
                  DropdownMenuItem(
                    value: 'new',
                    child: Text(t('新增樓層', 'Add a floor')),
                  ),
                ],
                onChanged: (value) =>
                    setState(() => _floorId = value == 'new' ? null : value),
              ),
            ],
            if (_floorId == null) _label(_floor, t('樓層名稱', 'Floor name')),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: _continue,
          child: Text(t('繼續錄路', 'Continue to recording')),
        ),
      ],
    );
  }
}

class _MallSearchPage extends StatefulWidget {
  const _MallSearchPage({
    required this.settings,
    required this.store,
    required this.initial,
    this.previewBuilder,
  });
  final AppSettings settings;
  final MallStore store;
  final MallSavedMap initial;
  final WidgetBuilder? previewBuilder;

  @override
  State<_MallSearchPage> createState() => _MallSearchPageState();
}

class _MallSearchPageState extends State<_MallSearchPage> {
  late MallSavedMap _saved = widget.initial;
  late String _start = _saved.map.starts.keys.first;
  String? _shop;
  String _query = '';
  MallMap get _map => _saved.map;
  String t(String zh, String en) => mallText(widget.settings, zh, en);

  void _update(MallSavedMap? saved) {
    if (!mounted || saved == null) return;
    setState(() {
      _saved = saved;
      if (!_map.startingApproaches.contains(_start)) {
        _start = _map.starts.keys.first;
        _shop = null;
      }
    });
  }

  String _startLabel(String approachId) {
    final node = _map.anchorNode(approachId)!;
    final start = _map.starts[approachId];
    final from = _map.nodes[_map.segments[approachId]?.fromId]?.name;
    final facing =
        start?.facing ??
        t('由 $from 行近嘅面向', 'Facing as you approach from $from');
    return '${_map.floors[node.floorId]!.label} · ${node.name} · $facing';
  }

  String _shopLabel(MallShop shop) => [
    shop.name,
    _map.floors[shop.floorId]!.label,
    if (shop.detail.isNotEmpty) shop.detail,
  ].join(' · ');

  Widget _result(MallShop shop) {
    final differentFloor = _map.anchorNode(_start)!.floorId != shop.floorId;
    final route = _map.route(_start, shop.id);
    final coverage = differentFloor
        ? t('只提供同層路線。', 'Routes are available on the same floor.')
        : route == null
        ? t('由所揀起點未有已核實開放路線。', 'No verified open route from this start.')
        : t('${route.length} 段已核實路段', '${route.length} verified segments');
    return ListTile(
      title: Text(_shopLabel(shop)),
      subtitle: Text(coverage),
      selected: _shop == shop.id,
      onTap: route == null ? null : () => setState(() => _shop = shop.id),
    );
  }

  Future<void> _guide(MallShop shop) async {
    final saved = await Navigator.of(context).push<MallSavedMap>(
      MaterialPageRoute(
        builder: (_) => MallGuidancePage(
          settings: widget.settings,
          store: widget.store,
          saved: _saved,
          startId: _start,
          shopId: shop.id,
          previewBuilder: widget.previewBuilder,
        ),
      ),
    );
    _update(saved);
  }

  Future<void> _reopen(MallSegment segment) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t('重新開放呢個方向？', 'Reopen this direction?')),
        content: Text(
          t(
            '請先到現場核實由 ${_map.nodes[segment.fromId]!.name} 至 ${_map.nodes[segment.toId]!.name} 可以通行。',
            'Verify on site that the passage from ${_map.nodes[segment.fromId]!.name} to ${_map.nodes[segment.toId]!.name} is open.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t('已核實開放', 'Verified open')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      _update(
        await widget.store.setPassageStatus(_saved, segment.id, blocked: false),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            t('未能更新路段，請重試。', 'Could not update the passage. Retry.'),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final shop = _map.shops[_shop];
    final route = shop == null ? null : _map.route(_start, shop.id);
    final results = _map.search(_query);
    return Scaffold(
      appBar: AppBar(title: Text(_map.name)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            DropdownButtonFormField<String>(
              initialValue: _start,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: t('已錄起點同面向', 'Recorded start and facing'),
              ),
              selectedItemBuilder: (_) => [
                for (final start in _map.startingApproaches)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _startLabel(start),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              items: [
                for (final start in _map.startingApproaches)
                  DropdownMenuItem(
                    value: start,
                    child: Text(_startLabel(start)),
                  ),
              ],
              onChanged: (value) => setState(() {
                _start = value!;
                _shop = null;
              }),
            ),
            const SizedBox(height: 12),
            TextField(
              decoration: InputDecoration(
                labelText: t(
                  '搜尋店名、別名或舖號',
                  'Search names, aliases or unit numbers',
                ),
                prefixIcon: const Icon(Icons.search),
              ),
              onChanged: (value) => setState(() {
                _query = value;
                _shop = null;
              }),
            ),
            if (route != null && shop != null) ...[
              Semantics(
                liveRegion: true,
                child: Text(
                  t('去${shop.name}嘅路線已計好。', 'Route to ${shop.name} is ready.'),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              for (final segment in route)
                Text(
                  t(
                    '經 ${_map.nodes[segment.toId]!.name}',
                    'Via ${_map.nodes[segment.toId]!.name}',
                  ),
                ),
              FilledButton(
                onPressed: () => _guide(shop),
                child: Text(t('開始導航', 'Start guidance')),
              ),
            ],
            if (results.isEmpty)
              Text(t('搵唔到符合嘅已錄店舖。', 'No recorded shops match.')),
            for (final result in results) _result(result),
            OutlinedButton(
              onPressed: () async => _update(
                await _record(
                  context,
                  widget.settings,
                  widget.store,
                  widget.previewBuilder,
                  existing: _saved,
                ),
              ),
              child: Text(t('補錄本商場', 'Extend this mall map')),
            ),
            for (final segment in _map.segments.values.where(
              (edge) => edge.blocked,
            ))
              ListTile(
                title: Text(
                  t(
                    '${_map.nodes[segment.fromId]!.name} 至 ${_map.nodes[segment.toId]!.name} 已封閉',
                    '${_map.nodes[segment.fromId]!.name} to ${_map.nodes[segment.toId]!.name} is closed',
                  ),
                ),
                subtitle: Text(t('核實後重新開放', 'Reopen after checking')),
                onTap: () => _reopen(segment),
              ),
          ],
        ),
      ),
    );
  }
}
