import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/pages/receive_page.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/selection/selected_receiving_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/file_type_ext.dart';
import 'package:localsend_app/util/native/directories.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/util/native/receive_destination.dart';
import 'package:localsend_app/widget/custom_checkbox.dart';
import 'package:localsend_app/widget/custom_dropdown_button.dart';
import 'package:localsend_app/widget/custom_icon_button.dart';
import 'package:localsend_app/widget/dialogs/file_name_input_dialog.dart';
import 'package:localsend_app/widget/dialogs/quick_actions_dialog.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';

class ReceiveOptionsPage extends StatelessWidget {
  final ReceivePageVm vm;

  const ReceiveOptionsPage(this.vm);

  @override
  Widget build(BuildContext context) {
    final ref = context.ref;
    final receiveSession = ref.watch(serverProvider.select((s) => s?.session));
    if (receiveSession == null) {
      return Scaffold(
        body: Container(),
      );
    }
    final selectState = ref.watch(selectedReceivingFilesProvider);
    final selectedBytes = vm.files.where((file) => selectState.containsKey(file.id)).fold(0, (size, file) => size + file.size);

    return Scaffold(
      appBar: AppBar(
        title: Text(t.receiveOptionsPage.title),
      ),
      body: ResponsiveListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 20),
        itemCount: vm.files.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            // header
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: Text(t.receiveOptionsPage.destination, style: Theme.of(context).textTheme.titleLarge)),
                    if (checkPlatformWithFolderSelect())
                      Padding(
                        padding: const EdgeInsets.only(left: 10),
                        child: CustomIconButton(
                          onPressed: () async {
                            final directory = await pickReceiveDestinationFolder();
                            if (directory != null) {
                              ref.notifier(serverProvider).setSessionDestinationDir(directory);
                            }
                          },
                          child: const Icon(Icons.edit),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 5),
                Text(
                  '${t.receivePage.subTitle(n: selectState.length)} · ${selectedBytes.asReadableFileSize}',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 5),
                Text(
                  checkPlatformWithFolderSelect()
                      ? describeReceiveDestination(receiveSession.destinationDirectory, t.receiveOptionsPage.appDirectory)
                      : t.receiveOptionsPage.appDirectory,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                if (checkPlatform([TargetPlatform.android, TargetPlatform.iOS]) || checkPlatformIsDesktop())
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Wrap(
                      spacing: 8,
                      children: [
                        TextButton.icon(
                          icon: const Icon(Icons.folder),
                          label: Text(t.beam.appFiles),
                          onPressed: () async {
                            final directory = await getBeamAppFilesDirectory();
                            if (context.mounted && ref.read(serverProvider)?.session?.sessionId == receiveSession.sessionId) {
                              ref.notifier(serverProvider).setSessionDestinationDir(directory.path);
                            }
                          },
                        ),
                        if (checkPlatformWithFolderSelect())
                          TextButton(
                            onPressed: () async {
                              final defaultDir = ref.read(settingsProvider).destination ?? await getDefaultDestinationDirectory();
                              if (context.mounted) {
                                ref.notifier(serverProvider).setSessionDestinationDir(defaultDir);
                              }
                            },
                            child: Text(t.settingsTab.receive.downloads),
                          ),
                      ],
                    ),
                  ),
                if (checkPlatformWithGallery())
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 20),
                      Text(t.receiveOptionsPage.saveToGallery, style: Theme.of(context).textTheme.titleLarge),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          CustomDropdownButton<bool>(
                            value: receiveSession.saveToGallery,
                            expanded: false,
                            items: [false, true].map((b) {
                              return DropdownMenuItem(
                                value: b,
                                alignment: Alignment.center,
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(minWidth: 80),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 10),
                                    child: Text(b ? t.general.on : t.general.off),
                                  ),
                                ),
                              );
                            }).toList(),
                            onChanged: receiveSession.containsDirectories ? null : (b) => ref.notifier(serverProvider).setSessionSaveToGallery(b),
                          ),
                          if (receiveSession.containsDirectories && !receiveSession.saveToGallery) ...[
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(t.receiveOptionsPage.saveToGalleryOff, style: const TextStyle(color: Colors.grey)),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Text(t.general.files, style: Theme.of(context).textTheme.titleLarge),
                    const SizedBox(width: 10),
                    Tooltip(
                      message: t.dialogs.quickActions.title,
                      child: CustomIconButton(
                        onPressed: () async {
                          await showDialog(context: context, builder: (_) => const QuickActionsDialog());
                        },
                        child: const Icon(Icons.tips_and_updates),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Tooltip(
                      message: t.general.reset,
                      child: CustomIconButton(
                        onPressed: () => ref.notifier(selectedReceivingFilesProvider).setFiles(vm.files),
                        child: const Icon(Icons.undo),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
              ],
            );
          }

          final file = vm.files[index - 1];
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(file.fileType.icon, size: 46),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        selectState[file.id] ?? file.fileName,
                        style: const TextStyle(fontSize: 16),
                        maxLines: 1,
                        overflow: TextOverflow.fade,
                        softWrap: false,
                      ),
                      Text(
                        '${!selectState.containsKey(file.id) ? t.general.skipped : (selectState[file.id] == file.fileName ? t.general.unchanged : t.general.renamed)} - ${file.size.asReadableFileSize}',
                        style: TextStyle(
                          color: !selectState.containsKey(file.id)
                              ? Colors.grey
                              : (selectState[file.id] == file.fileName ? Theme.of(context).colorScheme.onSecondaryContainer : Colors.orange),
                        ),
                      ),
                    ],
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CustomIconButton(
                      onPressed: selectState[file.id] == null
                          ? null
                          : () async {
                              final result = await showDialog<String>(
                                context: context,
                                builder: (_) => FileNameInputDialog(
                                  originalName: file.fileName,
                                  initialName: selectState[file.id]!,
                                ),
                              );
                              if (result != null) {
                                ref.notifier(selectedReceivingFilesProvider).rename(file.id, result);
                              }
                            },
                      child: const Icon(Icons.edit),
                    ),
                    CustomCheckbox(
                      value: selectState.containsKey(file.id),
                      activeColor: Theme.of(context).colorScheme.onSurface,
                      checkColor: Theme.of(context).colorScheme.surface,
                      onChanged: (selected) {
                        if (selected == true) {
                          ref.notifier(selectedReceivingFilesProvider).select(file);
                        } else {
                          ref.notifier(selectedReceivingFilesProvider).unselect(file.id);
                        }
                      },
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
