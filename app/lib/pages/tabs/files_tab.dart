import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/pages/receive_history_page.dart';
import 'package:localsend_app/pages/selected_files_page.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/file_picker.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

class FilesTab extends StatelessWidget {
  final VoidCallback onChooseDevice;

  const FilesTab({required this.onChooseDevice, super.key});

  @override
  Widget build(BuildContext context) {
    final ref = context.ref;
    final files = ref.watch(selectedSendingFilesProvider);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final options = FilePickerOption.getOptionsForPlatform();
    final sources = [FilePickerOption.file, FilePickerOption.media, FilePickerOption.folder].where(options.contains);

    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: AlignmentDirectional.topEnd,
          radius: 0.9,
          colors: [colors.primary.withValues(alpha: 0.12), colors.surface],
        ),
      ),
      child: ResponsiveListView(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
        children: [
          Text(
            t.general.files,
            style: theme.textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 20),
          ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
              child: Material(
                color: colors.surface.withValues(alpha: 0.7),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(24),
                  side: BorderSide(color: colors.outlineVariant),
                ),
                child: Column(
                  children: [
                    for (final source in sources)
                      ListTile(
                        leading: Icon(source.icon, color: colors.primary),
                        title: Text(source.label),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async => ref.global.dispatchAsync(PickFileAction(option: source, context: context)),
                      ),
                    ListTile(
                      leading: Icon(Icons.history, color: colors.primary),
                      title: Text(t.receiveHistoryPage.title),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () async => context.push(() => const ReceiveHistoryPage()),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (files.isNotEmpty) ...[
            const SizedBox(height: 24),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t.sendTab.selection.files(files: files.length)),
              subtitle: Text(t.sendTab.selection.size(size: files.fold(0, (sum, file) => sum + file.size).asReadableFileSize)),
              trailing: TextButton(
                onPressed: () async => context.push(() => const SelectedFilesPage()),
                child: Text(t.general.edit),
              ),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: onChooseDevice,
              icon: const Icon(Icons.arrow_forward),
              label: Text(t.general.continueStr),
            ),
          ],
        ],
      ),
    );
  }
}
