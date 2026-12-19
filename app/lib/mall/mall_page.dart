import 'package:flutter/material.dart';

import '../route_memory/route_package.dart';
import '../settings/app_settings.dart';
import 'mall_guidance_page.dart';
import 'mall_map.dart';
import 'mall_record_page.dart';
import 'mall_recording.dart';
import 'mall_store.dart';
import 'mall_widgets.dart';

/// In-memory selection for one outdoor trip. No camera data or GPS coordinates.
typedef MallPlan = ({
  String mapId,
  int version,
  int revision,
  String startId,
  String shopId,
  String summary,
});

class MallPage extends StatefulWidget {
  const MallPage({
    super.key,
    required this.settings,
    this.openStore,
    this.planning = false,
    this.fromOutdoor = false,
    this.initialPlan,
    this.previewBuilder,
  });

  final AppSettings settings;
  final Future<MallStore> Function()? openStore;
  final bool planning;
  final bool fromOutdoor;
  final MallPlan? initialPlan;
  final WidgetBuilder? previewBuilder;

  @override
  State<MallPage> createState() => _MallPageState();
}

class _MallPageState extends State<MallPage> {
  late Future<(MallStore, List<RouteLibraryEntry>)> _library = _load();
  late MallPlan? _pending = widget.initialPlan;
  late bool _handoffPending = widget.fromOutdoor;
  bool _opening = false;
  String? _notice;
  String t(String zh, String en) => mallText(widget.settings, zh, en);

  Future<(MallStore, List<RouteLibraryEntry>)> _load() async {
    final store = await (widget.openStore?.call() ?? MallStore.open());
    final entries = await store.list();
    final plan = _pending;
    if (plan != null && mounted) {
      _pending = null;
      final entry = entries
          .where((e) => e.id == plan.mapId && e.problem == null)
          .firstOrNull;
      if (entry == null) {
        _notice = t(
          '未能核對預選商場，請重新選擇。',
          'Could not verify your selected mall. Choose again.',
        );
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && ModalRoute.of(context)?.isCurrent == true) {
            _open(store, entry, plan: plan);
          }
        });
        WidgetsBinding.instance.ensureVisualUpdate();
      }
    }
    return (store, entries);
  }

  void _refreshLibrary() {
    final next = _load();
    setState(() {
      _library = next;
    });
  }

  Future<void> _open(
    MallStore store,
    RouteLibraryEntry entry, {
    MallPlan? plan,
  }) async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _notice = null;
    });
    try {
      final saved = await store.read(entry);
      if (!mounted) return;
      if (plan != null &&
          (saved.version != plan.version ||
              saved.revision != plan.revision ||
              !saved.map.startingApproaches.contains(plan.startId) ||
              saved.map.planRoute(plan.startId, plan.shopId) == null)) {
        _notice = t(
          '商場路網已更改，請重新選擇起點及店舖。',
          'Mall map changed. Choose your start and shop again.',
        );
        return;
      }
      _handoffPending = false;
      final selection = await Navigator.of(context).push<MallPlan>(
        MaterialPageRoute(
          builder: (_) => _MallSearchPage(
            planning: widget.planning,
            initialPlan: plan,
            settings: widget.settings,
            store: store,
            initial: saved,
            previewBuilder: widget.previewBuilder,
          ),
        ),
      );
      if (!mounted) return;
      if (widget.planning && selection != null) {
        Navigator.of(context).pop(selection);
      } else {
        _refreshLibrary();
      }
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

  Widget _handoffNotice(String next) => Semantics(
    liveRegion: true,
    child: Text(
      t(
            '戶外導航已結束。室內導航未開始。',
            'Outdoor guidance ended. Indoor guidance has not started. ',
          ) +
          next,
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        widget.planning
            ? t('預選室內路線', 'Plan indoor route')
            : t('商場搵舖', 'Find a shop'),
      ),
    ),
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
                if (_handoffPending)
                  _handoffNotice(
                    t(
                      '未能開啟本機商場路網。請重試或返回。',
                      'Could not open local mall maps. Retry or go back.',
                    ),
                  )
                else
                  Text(t('未能開啟本機商場路網。', 'Could not open local mall maps.')),
                OutlinedButton(
                  onPressed: _refreshLibrary,
                  child: Text(t('重試', 'Retry')),
                ),
              ],
            );
          }
          final (store, entries) = library;
          // A valid preselection gets its own handoff notice on the search page.
          final showHandoff =
              _handoffPending &&
              (widget.initialPlan == null || _notice != null);
          final usable = entries.any((entry) => entry.problem == null);
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (widget.planning)
                Text(
                  t(
                    '請自行核對戶外目的地同商場入口。預選唔會啟動相機或更改戶外目的地。',
                    'Check the outdoor destination and mall entrance yourself. Planning will not start the camera or change your outdoor destination.',
                  ),
                ),
              if (showHandoff)
                _handoffNotice(
                  !usable
                      ? t(
                          '未有可用商場路網。請返回或請同行者錄路。',
                          'No usable mall map. Go back or ask a companion to record a route.',
                        )
                      : _notice ??
                            t(
                              '請揀商場，再核對樓層、起點同面向。',
                              'Choose a mall, then check the floor, start and facing.',
                            ),
                )
              else if (_notice != null)
                Semantics(liveRegion: true, child: Text(_notice!)),
              if (entries.isEmpty && !showHandoff)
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
              if (!widget.planning)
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
    required this.planning,
    this.initialPlan,
    required this.settings,
    required this.store,
    required this.initial,
    this.previewBuilder,
  });
  final AppSettings settings;
  final MallStore store;
  final MallSavedMap initial;
  final bool planning;
  final MallPlan? initialPlan;
  final WidgetBuilder? previewBuilder;

  @override
  State<_MallSearchPage> createState() => _MallSearchPageState();
}

class _MallSearchPageState extends State<_MallSearchPage> {
  late MallSavedMap _saved = widget.initial;
  late String _start =
      widget.initialPlan?.startId ?? _saved.map.starts.keys.first;
  late String? _shop = widget.initialPlan?.shopId;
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

  String _startLabel(String approachId) =>
      mallStartLabel(widget.settings, _map, approachId);

  String _shopLabel(MallShop shop) => [
    shop.name,
    _map.floors[shop.floorId]!.label,
    if (shop.detail.isNotEmpty) shop.detail,
  ].join(' · ');

  Widget _result(MallShop shop) {
    final differentFloor = _map.anchorNode(_start)!.floorId != shop.floorId;
    final route = _map.planRoute(_start, shop.id);
    final coverage = route == null
        ? (differentFloor
              ? (_map.connectors.isEmpty
                    ? t('只提供同層路線。', 'Routes are available on the same floor.')
                    : t(
                        '跨層店舖，暫未有已核實升降機路線。',
                        'Different floor. No verified lift route yet.',
                      ))
              : t(
                  '由所揀起點未有已核實開放路線。',
                  'No verified open route from this start.',
                ))
        : differentFloor
        ? t(
            '跨層已核實路線 · ${route.length} 步',
            'Verified cross-floor route · ${route.length} steps',
          )
        : t('${route.length} 段已核實路段', '${route.length} verified segments');
    return ListTile(
      title: Text(_shopLabel(shop)),
      subtitle: Text(coverage),
      selected: _shop == shop.id,
      onTap: route == null ? null : () => setState(() => _shop = shop.id),
    );
  }

  Future<void> _guide(MallShop shop) async {
    if (widget.planning) {
      final MallPlan plan = (
        mapId: _map.id,
        version: _saved.version,
        revision: _saved.revision,
        startId: _start,
        shopId: shop.id,
        summary: t(
          '${_map.name}，起點：${_startLabel(_start)}。目的地：${_shopLabel(shop)}。',
          '${_map.name}. Start: ${_startLabel(_start)}. Destination: ${_shopLabel(shop)}.',
        ),
      );
      Navigator.of(context).pop(plan);
      return;
    }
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
    final route = shop == null ? null : _map.planRoute(_start, shop.id);
    final results = _map.search(_query);
    return Scaffold(
      appBar: AppBar(title: Text(_map.name)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (widget.initialPlan != null)
              Semantics(
                liveRegion: true,
                child: Text(
                  t(
                    '戶外導航已結束。請核對商場、樓層及起點。按開始導航後會重新辨認位置同面向。',
                    'Outdoor guidance ended. Check the mall, floor and start. Start guidance to verify your position and facing again.',
                  ),
                ),
              ),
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
              for (final step in route)
                Text(
                  switch (step) {
                    MallWalkStep(:final segment) => t(
                      '經 ${_map.nodes[segment.toId]!.name}',
                      'Via ${_map.nodes[segment.toId]!.name}',
                    ),
                    MallLiftStep(:final connector) => t(
                      '搭 ${_map.lifts[connector.liftId]!.name} 去 ${_map.floors[_map.nodes[connector.toNodeId]!.floorId]!.label}',
                      'Take ${_map.lifts[connector.liftId]!.name} to ${_map.floors[_map.nodes[connector.toNodeId]!.floorId]!.label}',
                    ),
                  },
                ),
              FilledButton(
                onPressed: () => _guide(shop),
                child: Text(
                  widget.planning
                      ? t('選用這段室內路線', 'Use this indoor route')
                      : t('開始導航', 'Start guidance'),
                ),
              ),
            ],
            if (results.isEmpty)
              Text(t('搵唔到符合嘅已錄店舖。', 'No recorded shops match.')),
            for (final result in results) _result(result),
            if (!widget.planning)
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
            if (!widget.planning)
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
