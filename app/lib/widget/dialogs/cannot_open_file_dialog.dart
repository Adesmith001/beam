import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/widget/dialogs/custom_bottom_sheet.dart';
import 'package:routerino/routerino.dart';

class CannotOpenFileDialog extends StatelessWidget {
  final String path;
  final VoidCallback? onDeleteTap;

  const CannotOpenFileDialog({required this.path, this.onDeleteTap, super.key});

  static Future<void> open(BuildContext context, String path, void Function()? onDeleteTap) async {
    if (checkPlatformIsDesktop()) {
      await showDialog(
        context: context,
        builder: (_) => AlertDialog(
          title: Text(t.dialogs.cannotOpenFile.title),
          content: Text(t.dialogs.cannotOpenFile.content(file: path)),
          actions: [
            if (onDeleteTap != null)
              TextButton(
                onPressed: () {
                  onDeleteTap();
                  context.pop();
                },
                child: Text(t.receiveHistoryPage.entryActions.deleteFromHistory),
              ),
            TextButton(
              onPressed: () => context.pop(),
              child: Text(t.general.close),
            ),
          ],
        ),
      );
    } else {
      await context.pushBottomSheet(() => CannotOpenFileDialog(path: path, onDeleteTap: onDeleteTap));
    }
  }

  @override
  Widget build(BuildContext context) {
    return CustomBottomSheet(
      title: t.dialogs.cannotOpenFile.title,
      description: t.dialogs.cannotOpenFile.content(file: path),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (onDeleteTap != null)
            TextButton(
              onPressed: () {
                onDeleteTap!();
                Navigator.of(context).pop();
              },
              child: Text(t.receiveHistoryPage.entryActions.deleteFromHistory),
            ),
          ElevatedButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(t.general.close),
          ),
        ],
      ),
    );
  }
}
