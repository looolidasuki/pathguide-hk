import 'package:flutter/material.dart';

Future<bool> showConfirmationDialog(
  BuildContext context,
  String message, {
  String? title,
  required String Function(String zh, String en) translate,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: title == null ? null : Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(translate('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(translate('確認', 'Confirm')),
          ),
        ],
      ),
    ) ==
    true;
