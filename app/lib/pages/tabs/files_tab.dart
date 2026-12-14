import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/beam_file_browser_page.dart';
import 'package:localsend_app/pages/receive_history_page.dart';
import 'package:localsend_app/pages/selected_files_page.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/android_beam_file_source.dart';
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

  Future<void> _addFiles(BuildContext context, List<CrossFile> files) async {
    if (files.isNotEmpty) {
      await context.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: files, converter: Future.value));
    }
  }

  Future<void> _showBrowser(BuildContext context, BeamFileBrowserPage page) async {
    final file = await Navigator.of(context).push<CrossFile>(MaterialPageRoute(builder: (_) => page));
    if (file != null && context.mounted) {
      await _addFiles(context, [file]);
    }
  }

  Future<void> _browseAppFiles(BuildContext context) async {
    try {
      final source = AppOwnedFileSource(await getApplicationDocumentsDirectory());
      if (!context.mounted) {
        return;
      }
      await _showBrowser(context, BeamFileBrowserPage(source: source));
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.folderUnavailable)));
      }
    }
  }

  Future<void> _browseAndroidFolders(BuildContext context) {
    return _showBrowser(
      context,
      BeamFileBrowserPage(
        title: t.beam.connectedFolders,
        source: androidBeamDocuments,
        onAuthorizeFolder: (_) async => await pickAndroidBeamFolder() != null,
      ),
    );
  }

  Future<void> _showAndroidMedia(BuildContext context) async {
    final choices = <({String label, AndroidBeamMediaKind? kind})>[
      (label: t.beam.photos, kind: AndroidBeamMediaKind.photos),
      (label: t.beam.videos, kind: AndroidBeamMediaKind.videos),
      (label: t.beam.audio, kind: AndroidBeamMediaKind.audio),
      (label: t.beam.choosePhotosAndVideos, kind: null),
    ];
    final choice = await showDialog<({String label, AndroidBeamMediaKind? kind})>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(t.sendTab.picker.media),
        children: [
          for (final choice in choices)
            SimpleDialogOption(
              onPressed: () => Navigator.of(dialogContext).pop(choice),
              child: Text(choice.label),
            ),
        ],
      ),
    );
    if (choice == null || !context.mounted) {
      return;
    }
    try {
      final kind = choice.kind;
      if (kind == null) {
        final files = await pickAndroidBeamVisualMedia();
        if (context.mounted) {
          await _addFiles(context, files);
        }
        return;
      }
      final existingAccess = await getAndroidBeamMediaAccess(kind);
      final access = existingAccess == AndroidBeamMediaAccess.denied ? await requestAndroidBeamMediaAccess(kind) : existingAccess;
      if (!context.mounted) {
        return;
      }
      if (access == AndroidBeamMediaAccess.denied) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(t.beam.mediaAccessDenied),
            action: SnackBarAction(label: t.general.settings, onPressed: () async => openAndroidBeamMediaSettings()),
          ),
        );
        return;
      }
      await _showBrowser(
        context,
        BeamFileBrowserPage(
          title: choice.label,
          source: androidBeamMedia(kind),
          notice: access == AndroidBeamMediaAccess.partial ? t.beam.limitedMediaAccess : null,
        ),
      );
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
    final isAndroid = checkPlatform([TargetPlatform.android]);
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
                if (isAndroid)
                  ListTile(
                    leading: Icon(Icons.folder_open, color: colors.primary),
                    title: Text(t.beam.connectedFolders),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async => _browseAndroidFolders(context),
                  ),
                for (final source in sources)
                  ListTile(
                    leading: Icon(source.icon, color: colors.primary),
                    title: Text(source.label),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: isAndroid && source == FilePickerOption.media
                        ? () async => _showAndroidMedia(context)
                        : () async => ref.global.dispatchAsync(PickFileAction(option: source, context: context)),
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
