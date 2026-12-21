import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_file_operations.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/beam_folder_selection.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/open_file.dart';
import 'package:localsend_app/widget/beam_file_thumbnail.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/util/file_path_helper.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:path/path.dart' as path;

enum _Layout { list, grid, gallery }

enum _Sort { name, size, modified, type }

enum _EntryAction { details, open, rename, copy, move, delete, addFolder }

class BeamFileBrowserPage extends StatefulWidget {
  final BeamFileSource source;
  final Future<void> Function(List<CrossFile>)? onAddFiles;
  final String? title;
  final String? notice;
  final List<BeamFileEntry> initialFolders;
  final Future<bool> Function(BeamFileEntry? folder)? onAuthorizeFolder;
  final String? Function(BeamFileEntry entry)? unavailableLabel;
  final String? Function(Object error)? errorLabel;

  const BeamFileBrowserPage({
    required this.source,
    this.onAddFiles,
    this.title,
    this.notice,
    this.initialFolders = const [],
    this.onAuthorizeFolder,
    this.unavailableLabel,
    this.errorLabel,
    super.key,
  });

  @override
  State<BeamFileBrowserPage> createState() => _BeamFileBrowserPageState();
}

class _BeamFileBrowserPageState extends State<BeamFileBrowserPage> {
  late final _folders = [...widget.initialFolders];
  late Future<List<BeamFileEntry>> _entries = widget.source.list(directoryId: _folders.lastOrNull?.id);
  bool _busy = false;
  bool _selecting = false;
  final _selected = <String, BeamFileEntry>{};
  _Layout _layout = _Layout.list;
  _Sort _sort = _Sort.name;
  bool _descending = false;

  BeamFileOperations? get _operations {
    final source = widget.source;
    return source is BeamFileOperations ? source as BeamFileOperations : null;
  }

  void _openFolder(BeamFileEntry folder) {
    setState(() {
      _folders.add(folder);
      _entries = widget.source.list(directoryId: folder.id);
    });
  }

  void _goUp() {
    setState(() {
      _folders.removeLast();
      _entries = widget.source.list(directoryId: _folders.lastOrNull?.id);
    });
  }

  void _reload() {
    setState(() => _entries = widget.source.list(directoryId: _folders.lastOrNull?.id));
  }

  void _jumpToFolder(int depth) {
    setState(() {
      _folders.removeRange(depth, _folders.length);
      _entries = widget.source.list(directoryId: _folders.lastOrNull?.id);
    });
  }

  Future<void> _select(BeamFileEntry entry) async {
    setState(() => _busy = true);
    try {
      final file = await widget.source.prepareSend(entry);
      if (mounted) {
        Navigator.of(context).pop(file);
      } else {
        await discardPreparedFiles(widget.source, [file]);
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.errorLabel?.call(error) ?? t.beam.fileUnavailable)));
        _reload();
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _authorizeFolder([BeamFileEntry? folder]) async {
    final authorize = widget.onAuthorizeFolder;
    if (authorize == null || _busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      if (await authorize(folder) && mounted) {
        _folders.clear();
        _reload();
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.errorLabel?.call(error) ?? t.beam.folderUnavailable)));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<String?> _askName(String title, String label, {String? initialName}) {
    var name = initialName ?? '';
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          autofocus: true,
          initialValue: initialName,
          decoration: InputDecoration(labelText: label),
          onChanged: (value) => name = value,
          onFieldSubmitted: (value) => Navigator.of(context).pop(value.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t.general.cancel)),
          FilledButton(onPressed: () => Navigator.of(context).pop(name.trim()), child: Text(t.general.save)),
        ],
      ),
    );
  }

  Future<void> _runOperation(Future<void> Function() run) async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      await run();
      if (mounted) {
        _reload();
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.operationFailed)));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _createFolder() async {
    final operations = _operations;
    final name = await _askName(t.beam.createFolder, t.beam.folderName);
    if (operations != null && name != null && name.isNotEmpty && mounted) {
      await _runOperation(() => operations.createFolder(_folders.lastOrNull?.id, name));
    }
  }

  Future<void> _doEntryAction(BeamFileEntry entry, _EntryAction action) async {
    final operations = _operations;
    switch (action) {
      case _EntryAction.addFolder:
        await _addBatch([entry]);
      case _EntryAction.details:
        await _showDetails(entry);
      case _EntryAction.open:
        await _open(entry);
      case _EntryAction.rename:
        final name = await _askName(t.beam.rename, t.beam.fileName, initialName: entry.name);
        if (name != null && name.isNotEmpty && name != entry.name && operations != null && mounted) {
          await _runOperation(() => operations.rename(entry, name));
        }
      case _EntryAction.copy || _EntryAction.move:
        final destination = await Navigator.of(context).push<({String? folderId})>(
          MaterialPageRoute(
            builder: (_) => _BeamFolderPicker(source: widget.source, excludedId: entry.isDirectory ? entry.id : null),
          ),
        );
        if (destination != null && operations != null && mounted) {
          await _runOperation(
            () => action == _EntryAction.copy ? operations.copyInto(entry, destination.folderId) : operations.moveInto(entry, destination.folderId),
          );
        }
      case _EntryAction.delete:
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(t.general.delete),
            content: Text(t.beam.confirmDelete(name: entry.name)),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(t.general.cancel)),
              FilledButton(onPressed: () => Navigator.of(context).pop(true), child: Text(t.general.delete)),
            ],
          ),
        );
        if (confirmed == true && operations != null && mounted) {
          await _runOperation(() => operations.delete(entry));
        }
    }
  }

  Future<void> _addBatch(Iterable<BeamFileEntry> entries) async {
    final add = widget.onAddFiles;
    if (add == null || _busy) return;
    setState(() => _busy = true);
    final files = <CrossFile>[];
    var added = false;
    try {
      var skippedEmptyFolders = false;
      for (final entry in entries) {
        if (entry.isDirectory) {
          files.addAll(await prepareBeamFolder(widget.source, entry, onEmptyFolder: (_) => skippedEmptyFolders = true));
        } else {
          files.add(await widget.source.prepareSend(entry));
        }
      }
      if (files.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(skippedEmptyFolders ? t.beam.emptyFoldersSkipped : t.beam.emptyFolder)));
        }
        setState(() {
          _selected.clear();
          _selecting = false;
        });
        added = true;
        return;
      }
      if (!validBeamTransferPaths(files.map((file) => file.name))) {
        throw const FormatException('Conflicting relative paths');
      }
      if (!mounted) return;
      await add(files);
      added = true;
      if (mounted) {
        setState(() {
          _selected.clear();
          _selecting = false;
        });
        if (skippedEmptyFolders) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.emptyFoldersSkipped)));
        }
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.folderSelectionFailed)));
      }
    } finally {
      if (!added) await discardPreparedFiles(widget.source, files);
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _open(BeamFileEntry entry) async {
    setState(() => _busy = true);
    try {
      final operations = _operations;
      final filePath = operations != null ? await operations.openPath(entry) : (await widget.source.prepareSend(entry)).path;
      if (filePath != null && mounted) {
        await openFile(context, entry.name.guessFileType(), filePath);
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.errorLabel?.call(error) ?? t.beam.fileUnavailable)));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _showDetails(BeamFileEntry entry) {
    final modified = entry.modified?.toLocal();
    return showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      builder: (context) => SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!entry.isDirectory)
              SizedBox(
                height: 140,
                child: BeamFileThumbnail(source: widget.source, entry: entry),
              ),
            Text(entry.name, style: Theme.of(context).textTheme.titleLarge),
            if (entry.size case final size?) Text(size.asReadableFileSize),
            if (modified != null) Text(MaterialLocalizations.of(context).formatFullDate(modified)),
          ],
        ),
      ),
    );
  }

  String _layoutLabel(_Layout layout) => switch (layout) {
    _Layout.list => t.beam.layoutList,
    _Layout.grid => t.beam.layoutGrid,
    _Layout.gallery => t.beam.layoutGallery,
  };

  String _sortLabel(_Sort sort) => switch (sort) {
    _Sort.name => t.beam.sortName,
    _Sort.size => t.beam.sortSize,
    _Sort.modified => t.beam.sortModified,
    _Sort.type => t.beam.sortType,
  };

  List<BeamFileEntry> _displayedEntries(List<BeamFileEntry> entries) {
    final result = _layout == _Layout.gallery
        ? entries.where((entry) => entry.isDirectory || {FileType.image, FileType.video}.contains(entry.name.guessFileType())).toList()
        : [...entries];
    result.sort((first, second) {
      if (first.isDirectory != second.isDirectory) {
        return first.isDirectory ? -1 : 1;
      }
      final byName = first.name.toLowerCase().compareTo(second.name.toLowerCase());
      final order = switch (_sort) {
        _Sort.name => byName,
        _Sort.size => (first.size ?? -1).compareTo(second.size ?? -1),
        _Sort.modified => (first.modified?.millisecondsSinceEpoch ?? -1).compareTo(second.modified?.millisecondsSinceEpoch ?? -1),
        _Sort.type => path.extension(first.name).toLowerCase().compareTo(path.extension(second.name).toLowerCase()),
      };
      final comparison = order == 0 ? byName : order;
      return _descending ? -comparison : comparison;
    });
    return result;
  }

  Widget _entryMenu(BeamFileEntry entry) {
    return PopupMenuButton<_EntryAction>(
      tooltip: t.beam.fileOptions,
      enabled: !_busy && entry.isAvailable,
      onSelected: (action) async => _doEntryAction(entry, action),
      itemBuilder: (_) => [
        if (entry.isDirectory && widget.onAddFiles != null) PopupMenuItem(value: _EntryAction.addFolder, child: Text(t.beam.addFolder)),
        PopupMenuItem(value: _EntryAction.details, child: Text(t.beam.fileDetails)),
        if (!entry.isDirectory) PopupMenuItem(value: _EntryAction.open, child: Text(t.general.open)),
        if (_operations != null) ...[
          PopupMenuItem(value: _EntryAction.rename, child: Text(t.beam.rename)),
          PopupMenuItem(value: _EntryAction.copy, child: Text(t.general.copy)),
          PopupMenuItem(value: _EntryAction.move, child: Text(t.beam.move)),
          PopupMenuItem(value: _EntryAction.delete, child: Text(t.general.delete)),
        ],
      ],
    );
  }

  VoidCallback? _activate(BeamFileEntry entry) {
    if (_busy) {
      return null;
    }
    if (!entry.isAvailable) {
      return entry.isDirectory && widget.onAuthorizeFolder != null ? () => _authorizeFolder(entry) : null;
    }
    if (_selecting) {
      return () => setState(() {
        if (_selected.remove(entry.id) == null) _selected[entry.id] = entry;
      });
    }
    return entry.isDirectory ? () => _openFolder(entry) : () async => _select(entry);
  }

  @override
  Widget build(BuildContext context) {
    final folder = _folders.lastOrNull;
    return PopScope<CrossFile>(
      canPop: folder == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _folders.isNotEmpty) {
          _goUp();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          leading: folder == null ? null : BackButton(onPressed: _goUp),
          title: Text(folder?.name ?? widget.title ?? t.beam.appFiles),
          actions: [
            if (widget.onAddFiles != null)
              IconButton(
                tooltip: _selecting ? t.general.cancel : t.beam.selectMultiple,
                icon: Icon(_selecting ? Icons.close : Icons.checklist),
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _selecting = !_selecting;
                        _selected.clear();
                      }),
              ),
            if (_operations != null)
              IconButton(tooltip: t.beam.createFolder, onPressed: _busy ? null : _createFolder, icon: const Icon(Icons.create_new_folder_outlined)),
            if (widget.onAuthorizeFolder != null)
              IconButton(
                tooltip: t.beam.connectFolder,
                onPressed: _busy ? null : _authorizeFolder,
                icon: const Icon(Icons.add_link),
              ),
            PopupMenuButton<Object>(
              icon: const Icon(Icons.tune),
              itemBuilder: (_) => [
                for (final layout in _Layout.values)
                  CheckedPopupMenuItem(value: layout, checked: layout == _layout, child: Text(_layoutLabel(layout))),
                const PopupMenuDivider(),
                for (final sort in _Sort.values) CheckedPopupMenuItem(value: sort, checked: sort == _sort, child: Text(_sortLabel(sort))),
                CheckedPopupMenuItem(value: _descending, checked: _descending, child: Text(t.beam.sortDescending)),
              ],
              onSelected: (value) => setState(() {
                switch (value) {
                  case _Layout layout:
                    _layout = layout;
                  case _Sort sort:
                    _sort = sort;
                  case bool descending:
                    _descending = !descending;
                }
              }),
            ),
          ],
        ),
        body: Column(
          children: [
            if (widget.notice case final notice?)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                child: Text(notice),
              ),
            if (_folders.isNotEmpty)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    TextButton(onPressed: () => _jumpToFolder(0), child: Text(widget.title ?? t.beam.appFiles)),
                    for (var i = 0; i < _folders.length; i++) ...[
                      const Icon(Icons.chevron_right, size: 18),
                      TextButton(onPressed: i == _folders.length - 1 ? null : () => _jumpToFolder(i + 1), child: Text(_folders[i].name)),
                    ],
                  ],
                ),
              ),
            Expanded(child: _buildEntries(folder)),
            if (_selecting)
              SafeArea(
                child: FilledButton(
                  onPressed: _busy || _selected.isEmpty ? null : () => _addBatch(_selected.values.toList()),
                  child: Text(t.beam.addSelected(count: _selected.length)),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildEntries(BeamFileEntry? folder) {
    final canAuthorize = widget.onAuthorizeFolder != null;
    return FutureBuilder<List<BeamFileEntry>>(
      future: _entries,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(widget.errorLabel?.call(snapshot.error!) ?? t.beam.folderUnavailable, textAlign: TextAlign.center),
                  TextButton(onPressed: _busy ? null : _reload, child: Text(t.beam.retry)),
                  if (canAuthorize && folder != null)
                    TextButton(onPressed: _busy ? null : () => _authorizeFolder(folder), child: Text(t.beam.reconnectFolder)),
                ],
              ),
            ),
          );
        }
        final entries = _displayedEntries(snapshot.requireData);
        if (entries.isEmpty) {
          return Center(child: Text(canAuthorize && folder == null ? t.beam.noConnectedFolders : t.beam.emptyFolder));
        }
        if (_layout != _Layout.list) {
          return GridView.builder(
            padding: const EdgeInsets.all(12),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 180, mainAxisExtent: 150),
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final entry = entries[index];
              return Card(
                color: _selected.containsKey(entry.id) ? Theme.of(context).colorScheme.secondaryContainer : null,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: _activate(entry),
                  child: Column(
                    children: [
                      Expanded(
                        child: _layout == _Layout.gallery
                            ? BeamFileThumbnail(key: ValueKey(entry.id), source: widget.source, entry: entry)
                            : Center(child: Icon(beamFileIcon(entry), size: 32)),
                      ),
                      Padding(
                        padding: const EdgeInsetsDirectional.only(start: 10),
                        child: Row(
                          children: [
                            Expanded(child: Text(entry.name, maxLines: 2, overflow: TextOverflow.ellipsis)),
                            _entryMenu(entry),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        }
        return ResponsiveListView.builder(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final entry = entries[index];
            final canReconnect = !entry.isAvailable && entry.isDirectory && canAuthorize;
            return ListTile(
              selected: _selected.containsKey(entry.id),
              enabled: !_busy && (entry.isAvailable || canReconnect),
              leading: Icon(beamFileIcon(entry)),
              title: Text(entry.name),
              subtitle: entry.isAvailable
                  ? (entry.size == null ? null : Text(entry.size!.asReadableFileSize))
                  : Text(canReconnect ? t.beam.reconnectFolder : widget.unavailableLabel?.call(entry) ?? t.beam.fileUnavailable),
              trailing: _entryMenu(entry),
              onTap: _activate(entry),
            );
          },
        );
      },
    );
  }
}

class _BeamFolderPicker extends StatefulWidget {
  final BeamFileSource source;
  final String? excludedId;

  const _BeamFolderPicker({required this.source, this.excludedId});

  @override
  State<_BeamFolderPicker> createState() => _BeamFolderPickerState();
}

class _BeamFolderPickerState extends State<_BeamFolderPicker> {
  final _folders = <BeamFileEntry>[];
  late Future<List<BeamFileEntry>> _entries = widget.source.list();

  @override
  Widget build(BuildContext context) {
    final folder = _folders.lastOrNull;
    return Scaffold(
      appBar: AppBar(
        title: Text(folder?.name ?? t.beam.chooseDestination),
        leading: folder == null
            ? null
            : BackButton(
                onPressed: () => setState(() {
                  _folders.removeLast();
                  _entries = widget.source.list(directoryId: _folders.lastOrNull?.id);
                }),
              ),
      ),
      body: FutureBuilder<List<BeamFileEntry>>(
        future: _entries,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(child: Text(t.beam.folderUnavailable));
          }
          final folders = snapshot.requireData.where((entry) => entry.isDirectory && entry.isAvailable && entry.id != widget.excludedId).toList();
          if (folders.isEmpty) {
            return Center(child: Text(t.beam.emptyFolder));
          }
          return ResponsiveListView.builder(
            padding: const EdgeInsets.all(12),
            itemCount: folders.length,
            itemBuilder: (context, index) {
              final entry = folders[index];
              return ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(entry.name),
                onTap: () => setState(() {
                  _folders.add(entry);
                  _entries = widget.source.list(directoryId: entry.id);
                }),
              );
            },
          );
        },
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: FilledButton(onPressed: () => Navigator.of(context).pop((folderId: folder?.id)), child: Text(t.general.confirm)),
        ),
      ),
    );
  }
}
