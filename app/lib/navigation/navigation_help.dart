import 'package:flutter/material.dart';

import '../account/account_controller.dart';
import '../account/account_models.dart';
import '../account/account_ui.dart';
import '../l10n/app_language.dart';

/// The page withdraws directions before this dialog opens. Closing the dialog
/// never restarts sensors or guidance.
class NavigationHelpButton extends StatelessWidget {
  const NavigationHelpButton({
    super.key,
    required this.pause,
    required this.resumeHint,
    this.onClose,
  });

  final VoidCallback pause;
  final VoidCallback? onClose;
  final String resumeHint;

  Future<void> _open(BuildContext context) async {
    if (ModalRoute.of(context)?.isCurrent != true) return;
    final account = context
        .getInheritedWidgetOfExactType<AccountScope>()
        ?.notifier;
    pause();
    try {
      await showDialog<void>(
        context: context,
        builder: (_) =>
            _ContactDialog(account: account, resumeHint: resumeHint),
      );
    } finally {
      onClose?.call();
    }
  }

  @override
  Widget build(BuildContext context) => IconButton(
    key: const ValueKey('navigation-help'),
    tooltip: context.tr('暫停導航並求助'),
    style: IconButton.styleFrom(minimumSize: const Size.square(52)),
    onPressed: () => _open(context),
    icon: const Icon(Icons.phone_in_talk_outlined),
  );
}

class _ContactDialog extends StatefulWidget {
  const _ContactDialog({required this.account, required this.resumeHint});
  final AccountController? account;
  final String resumeHint;

  @override
  State<_ContactDialog> createState() => _ContactDialogState();
}

class _ContactDialogState extends State<_ContactDialog> {
  late final _uid = widget.account?.identity?.uid;
  EmergencyContact? _target;
  String? _result;
  bool _calling = false;

  bool _matches(AccountController account, EmergencyContact target) =>
      _uid != null &&
      account.identity?.uid == _uid &&
      account.auth.current?.uid == _uid &&
      !account.deletionPending &&
      account.contact?.name == target.name &&
      account.contact?.phone == target.phone;

  Future<void> _call(AccountController account, EmergencyContact target) async {
    if (!mounted ||
        _calling ||
        ModalRoute.of(context)?.isCurrent != true ||
        !account.canCallContact ||
        !_matches(account, target)) {
      return;
    }
    setState(() {
      _calling = true;
      _result = null;
    });
    await account.callContact();
    if (!mounted) return;
    setState(() {
      _calling = false;
      if (_matches(account, target)) _result = account.message;
    });
  }

  Widget _noContact(BuildContext context) => _dialog(context, const [
    AppText('目前沒有可用的緊急聯絡人。可使用電話 App 聯絡親友，或請身邊的人協助。'),
    AppText('可稍後在「設定與使用教學」登入並設定緊急聯絡人。'),
  ]);

  @override
  Widget build(BuildContext context) {
    final account = widget.account;
    if (account == null || _uid == null) return _noContact(context);
    return ListenableBuilder(
      listenable: account,
      builder: (context, _) {
        // A cached contact may load after help opens. Never silently replace
        // a contact already shown, even if the profile refreshes mid-dialog.
        final target = _target ??= account.contact;
        if (_uid != account.identity?.uid ||
            account.deletionPending ||
            (target != null && !_matches(account, target))) {
          return _dialog(context, [
            Semantics(
              liveRegion: true,
              child: const AppText('帳號或聯絡人已更改。請關閉再開求助，重新核對聯絡人。'),
            ),
          ]);
        }
        if (target == null) return _noContact(context);
        return _dialog(context, [
          Text(target.name, style: Theme.of(context).textTheme.titleLarge),
          Text(target.phone),
          const AppText('聯絡按鈕只開啟系統撥號，不會自動發送短訊或位置，亦不代表對方已接聽。'),
          ContactDialButton(
            contact: target,
            buttonKey: const ValueKey('navigation-call-contact'),
            onPressed: !_calling && account.canCallContact
                ? () => _call(account, target)
                : null,
          ),
          if (_result case final message?)
            Semantics(liveRegion: true, child: AppText(message)),
        ]);
      },
    );
  }

  Widget _dialog(BuildContext context, List<Widget> details) => AlertDialog(
    title: const AppText('求助，導航已暫停'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final detail in details) ...[detail, const SizedBox(height: 12)],
        AppText(widget.resumeHint),
      ],
    ),
    actions: [
      TextButton(
        autofocus: true,
        onPressed: () => Navigator.pop(context),
        child: const AppText('關閉求助'),
      ),
    ],
  );
}
