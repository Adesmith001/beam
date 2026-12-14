import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/beam_file_browser_page.dart';
import 'package:localsend_app/pages/receive_history_page.dart';
import 'package:localsend_app/pages/selected_files_page.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/app_owned_file_source.dart';
import 'package:localsend_app/util/native/file_picker.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/widget/beam_glass_panel.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

class FilesTab extends StatelessWidget {
  final VoidCallback onChooseDevice;

  const FilesTab({required this.onChooseDevice, super.key});

  Future<void> _browseAppFiles(BuildContext context) async {
    try {
      final source = AppOwnedFileSource(await getApplicationDocumentsDirectory());
      if (!context.mounted) {
        return;
      }
      final file = await Navigator.of(context).push<CrossFile>(MaterialPageRoute(builder: (_) => BeamFileBrowserPage(source: source)));
      if (file != null && context.mounted) {
        await context.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [file], converter: Future.value));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.folderUnavailable)));
      }
    }
  }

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
          BeamGlassPanel(
            child: Column(
              children: [
                if (checkPlatformCanReceiveShareIntent())
                  ListTile(
                    leading: Icon(Icons.folder_copy_outlined, color: colors.primary),
                    title: Text(t.beam.appFiles),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async => _browseAppFiles(context),
                  ),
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
