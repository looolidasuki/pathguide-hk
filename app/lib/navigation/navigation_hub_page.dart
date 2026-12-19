import 'package:flutter/material.dart';

import '../settings/app_settings.dart';

class NavigationHubPage extends StatelessWidget {
  const NavigationHubPage({
    super.key,
    required this.settings,
    required this.onOutdoor,
    required this.onIndoor,
    required this.onBack,
  });

  final AppSettings settings;
  final VoidCallback onOutdoor, onBack;
  final VoidCallback? onIndoor;

  String t(String zh, String en) =>
      settings.language == AppLanguage.english ? en : zh;

  @override
  Widget build(BuildContext context) => _NavigationMenu(
    listKey: const ValueKey('navigation-hub'),
    title: t('路線導航', 'Navigation'),
    backLabel: t('返回首頁', 'Back to home'),
    onBack: onBack,
    entries: [
      _entry(
        t('戶外導航', 'Outdoor navigation'),
        t('搜尋步行目的地。', 'Search for a walking destination.'),
        Icons.directions_walk,
        Colors.blue.shade800,
        onOutdoor,
      ),
      _entry(
        t('室內導航', 'Indoor navigation'),
        onIndoor == null
            ? t(
                '室內導航目前先支援 iPhone。',
                'Indoor navigation is available on iPhone.',
              )
            : t(
                '用已錄商場路網搵舖，或者由同行者錄路。',
                'Find a shop or have a companion record the mall.',
              ),
        Icons.storefront_outlined,
        Colors.indigo.shade800,
        onIndoor,
      ),
    ],
  );
}

class OutdoorNavigationHubPage extends StatelessWidget {
  const OutdoorNavigationHubPage({
    super.key,
    required this.settings,
    required this.onSearch,
    required this.onBack,
    this.onRecord,
    this.onLibrary,
  });

  final AppSettings settings;
  final VoidCallback onSearch, onBack;
  final VoidCallback? onRecord, onLibrary;

  String t(String zh, String en) =>
      settings.language == AppLanguage.english ? en : zh;

  @override
  Widget build(BuildContext context) => _NavigationMenu(
    listKey: const ValueKey('outdoor-navigation-hub'),
    title: t('戶外導航', 'Outdoor navigation'),
    backLabel: t('返回路線導航', 'Back to navigation'),
    onBack: onBack,
    entries: [
      _entry(
        t('搜尋目的地', 'Search destination'),
        t('搜尋地址，預覽步行路線再開始。', 'Find a place and preview the walking route.'),
        Icons.search,
        Colors.deepOrange.shade800,
        onSearch,
      ),
      if (onRecord != null)
        _entry(
          t('錄製戶外路線', 'Record outdoor route'),
          t('用 GPS 記低實際行過嘅路。', 'Use GPS to record the path you walk.'),
          Icons.radio_button_checked,
          Colors.blue.shade800,
          onRecord,
        ),
      if (onLibrary != null)
        _entry(
          t('已錄戶外路線', 'Recorded outdoor routes'),
          t('開啟已保存嘅路線重行。', 'Open a saved walk to retrace it.'),
          Icons.map_outlined,
          Colors.green.shade800,
          onLibrary,
        ),
    ],
  );
}

class _NavigationMenu extends StatelessWidget {
  const _NavigationMenu({
    required this.listKey,
    required this.title,
    required this.backLabel,
    required this.onBack,
    required this.entries,
  });

  final Key listKey;
  final String title, backLabel;
  final VoidCallback onBack;
  final List<Widget> entries;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: ListView(
      key: listKey,
      padding: const EdgeInsets.all(20),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: IconButton(
            onPressed: onBack,
            tooltip: backLabel,
            icon: const Icon(Icons.arrow_back),
          ),
        ),
        Semantics(
          header: true,
          child: Text(title, style: Theme.of(context).textTheme.headlineMedium),
        ),
        const SizedBox(height: 16),
        ...entries,
      ],
    ),
  );
}

Widget _entry(
  String title,
  String detail,
  IconData icon,
  Color color,
  VoidCallback? action,
) => Padding(
  padding: const EdgeInsets.only(bottom: 12),
  child: FilledButton(
    style: FilledButton.styleFrom(
      backgroundColor: color,
      foregroundColor: Colors.white,
      minimumSize: const Size.fromHeight(76),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    ),
    onPressed: action,
    child: Row(
      children: [
        ExcludeSemantics(child: Icon(icon, size: 28)),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 4),
              Text(detail),
            ],
          ),
        ),
      ],
    ),
  ),
);
