import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_file_index.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/beam_file_browser_page.dart';
import 'package:localsend_app/pages/beam_file_search_page.dart';
import 'package:localsend_app/pages/receive_history_page.dart';
import 'package:localsend_app/pages/selected_files_page.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/android_beam_file_source.dart';
import 'package:localsend_app/util/native/app_owned_file_source.dart';
import 'package:localsend_app/util/native/directories.dart';
import 'package:localsend_app/util/native/file_picker.dart';
import 'package:localsend_app/util/native/ios_beam_file_source.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/widget/beam_glass_panel.dart';
import 'package:localsend_app/widget/dialogs/loading_dialog.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

enum _IosMediaAction { browse, pick, manageAccess }

class FilesTab extends StatelessWidget {
  final VoidCallback onChooseDevice;

  const FilesTab({required this.onChooseDevice, super.key});

  Future<void> _addClipboardText(BuildContext context) async {
    try {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (!context.mounted) return;
      if (text == null || text.trim().isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.clipboardEmpty)));
        return;
      }
      if (text.length > 1000000) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.clipboardTooLarge)));
        return;
      }
      context.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: text));
    } catch (_) {
      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.general.error)));
    }
  }

  Future<void> _addFiles(BuildContext context, List<CrossFile> files) async {
    if (context.mounted && files.isNotEmpty) {
      await context.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: files, converter: Future.value));
    }
  }

  Future<void> _showBrowser(BuildContext context, Widget page) async {
    final file = await Navigator.of(context).push<CrossFile>(MaterialPageRoute(builder: (_) => page));
    if (file != null && context.mounted) {
      await _addFiles(context, [file]);
    }
  }

  Future<void> _searchFiles(BuildContext context) async {
    try {
      final documents = await getBeamAppFilesDirectory();
      final support = await getApplicationSupportDirectory();
      final sources = <BeamFileIndexSource>[
        BeamFileIndexSource(id: 'beam', label: t.beam.appFiles, source: AppOwnedFileSource(documents)),
      ];
      if (checkPlatform([TargetPlatform.android])) {
        sources.add(BeamFileIndexSource(id: 'android-folders', label: t.beam.connectedFolders, source: androidBeamDocuments));
        for (final kind in AndroidBeamMediaKind.values) {
          final access = await getAndroidBeamMediaAccess(kind);
          if (access != AndroidBeamMediaAccess.denied) {
            final (label, category) = switch (kind) {
              AndroidBeamMediaKind.photos => (t.beam.photos, BeamFileCategory.photos),
              AndroidBeamMediaKind.videos => (t.beam.videos, BeamFileCategory.videos),
              AndroidBeamMediaKind.audio => (t.beam.audio, BeamFileCategory.audio),
            };
            sources.add(BeamFileIndexSource(id: 'android-${kind.name}', label: label, source: androidBeamMedia(kind), category: category));
          }
        }
      } else if (checkPlatform([TargetPlatform.iOS])) {
        sources.add(BeamFileIndexSource(id: 'ios-folders', label: t.beam.connectedFolders, source: iosBeamDocuments));
        final photos = await iosBeamPhotoLibraryIfAuthorized();
        if (photos != null) {
          sources.add(BeamFileIndexSource(id: 'ios-photos', label: t.beam.photos, source: photos));
        }
      }
      if (context.mounted) {
        await _showBrowser(
          context,
          BeamFileSearchPage(
            sources: sources,
            historyFile: File(path.join(support.path, 'beam-search-history.json')),
            onAddFiles: (files) => _addFiles(context, files),
          ),
        );
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.unavailableSources)));
      }
    }
  }

  Future<void> _browseAppFiles(BuildContext context) async {
    try {
      final source = AppOwnedFileSource(await getBeamAppFilesDirectory());
      if (!context.mounted) {
        return;
      }
      await _showBrowser(context, BeamFileBrowserPage(source: source, onAddFiles: (files) => _addFiles(context, files)));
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
        onAddFiles: (files) => _addFiles(context, files),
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
        final selection = await _withPickerProgress(context, pickAndroidBeamVisualMedia);
        if (context.mounted) {
          await _addFiles(context, selection.files);
          if (selection.failures > 0 && context.mounted) {
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(t.beam.fileUnavailable)));
          }
        } else {
          await discardAndroidPickerStagedFiles(selection.files);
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
          onAddFiles: (files) => _addFiles(context, files),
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

  String? _iosSourceError(String? code) => switch (code) {
    'reauthorizeFolder' => t.beam.reconnectFolder,
    'photoPermission' => t.beam.mediaAccessDenied,
    'cloudOnly' => t.beam.cloudOnly,
    'compoundAsset' => t.beam.compoundAsset,
    'iosVersion' => t.beam.photoPickerVersion,
    _ => null,
  };

  String? _iosErrorLabel(Object error) => error is PlatformException ? _iosSourceError(error.code) : null;

  Future<void> _browseIosFolders(BuildContext context) {
    return _showBrowser(
      context,
      BeamFileBrowserPage(
        onAddFiles: (files) => _addFiles(context, files),
        title: t.beam.connectedFolders,
        source: iosBeamDocuments,
        onAuthorizeFolder: (folder) async => await pickIosBeamFolder(replacingId: folder?.id) != null,
        unavailableLabel: (entry) => _iosSourceError(iosBeamDocuments.unavailableReason(entry)),
        errorLabel: _iosErrorLabel,
      ),
    );
  }

  Future<void> _pickIosFiles(BuildContext context) async {
    try {
      if (!await _confirmIosPicker(context, t.sendTab.picker.file) || !context.mounted) return;
      final selection = await _withPickerProgress(context, pickIosBeamDocuments);
      if (context.mounted) {
        await _addFiles(context, selection.files);
        if (selection.failures > 0 && context.mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(t.beam.fileUnavailable)));
        }
      } else {
        await discardPreparedFiles(iosBeamDocuments, selection.files);
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(_iosErrorLabel(error) ?? t.beam.fileUnavailable)));
      }
    }
  }

  Future<bool> _confirmIosPicker(BuildContext context, String title) async =>
      await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(title),
          content: Text(t.beam.pickerMayDownload),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(t.general.cancel)),
            FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text(t.general.continueStr)),
          ],
        ),
      ) ==
      true;

  Future<T> _withPickerProgress<T>(BuildContext context, Future<T> Function() pick) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<void>(context: context, builder: (_) => const LoadingDialog(), barrierDismissible: false);
    unawaited(navigator.push(route));
    try {
      return await pick();
    } finally {
      if (route.isActive) navigator.removeRoute(route);
    }
  }

  Future<void> _showIosMedia(BuildContext context) async {
    final choices = {
      _IosMediaAction.browse: t.beam.browsePhotoLibrary,
      _IosMediaAction.pick: t.beam.choosePhotosAndVideos,
      _IosMediaAction.manageAccess: t.beam.managePhotoAccess,
    };
    final choice = await showDialog<_IosMediaAction>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(t.sendTab.picker.media),
        children: [
          for (final entry in choices.entries)
            SimpleDialogOption(
              onPressed: () => Navigator.of(dialogContext).pop(entry.key),
              child: Text(entry.value),
            ),
        ],
      ),
    );
    if (choice == null || !context.mounted) {
      return;
    }
    try {
      switch (choice) {
        case _IosMediaAction.browse:
          final source = await openIosBeamPhotoLibrary();
          if (context.mounted) {
            await _showBrowser(
              context,
              BeamFileBrowserPage(
                onAddFiles: (files) => _addFiles(context, files),
                title: t.beam.photos,
                source: source,
                notice: source.isLimited ? t.beam.limitedMediaAccess : null,
                unavailableLabel: (entry) => _iosSourceError(source.unavailableReason(entry)),
                errorLabel: _iosErrorLabel,
              ),
            );
          }
        case _IosMediaAction.pick:
          final confirmed = await _confirmIosPicker(context, t.beam.choosePhotosAndVideos);
          if (confirmed && context.mounted) {
            final selection = await _withPickerProgress(context, pickIosBeamPhotos);
            if (context.mounted) {
              await _addFiles(context, selection.files);
              if (selection.failures > 0 && context.mounted) {
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(t.beam.fileUnavailable)));
              }
            } else {
              await discardPreparedFiles(iosBeamDocuments, selection.files);
            }
          }
        case _IosMediaAction.manageAccess:
          await manageIosBeamPhotoAccess();
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(_iosErrorLabel(error) ?? t.beam.folderUnavailable)));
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
    final isIos = checkPlatform([TargetPlatform.iOS]);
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
                ListTile(
                  leading: Icon(Icons.search, color: colors.primary),
                  title: Text(t.beam.searchFiles),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async => _searchFiles(context),
                ),
                ListTile(
                  leading: Icon(Icons.folder_copy_outlined, color: colors.primary),
                  title: Text(t.beam.appFiles),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async => _browseAppFiles(context),
                ),
                if (isAndroid || isIos)
                  ListTile(
                    leading: Icon(Icons.folder_open, color: colors.primary),
                    title: Text(t.beam.connectedFolders),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: isIos ? () async => _browseIosFolders(context) : () async => _browseAndroidFolders(context),
                  ),
                for (final source in sources)
                  ListTile(
                    leading: Icon(source.icon, color: colors.primary),
                    title: Text(source.label),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: switch (source) {
                      FilePickerOption.media when isAndroid => () async => _showAndroidMedia(context),
                      FilePickerOption.media when isIos => () async => _showIosMedia(context),
                      FilePickerOption.file when isIos => () async => _pickIosFiles(context),
                      _ => () async => ref.global.dispatchAsync(PickFileAction(option: source, context: context)),
                    },
                  ),
                ListTile(
                  leading: Icon(Icons.content_paste, color: colors.primary),
                  title: Text(t.beam.addClipboardText),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async => _addClipboardText(context),
                ),
                ListTile(
                  leading: Icon(Icons.paste, color: colors.primary),
                  title: Text(t.sendTab.picker.clipboard),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async => ref.global.dispatchAsync(PickFileAction(option: FilePickerOption.clipboard, context: context)),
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
