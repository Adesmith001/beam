import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_duplicate_finder.dart';
import 'package:localsend_app/model/beam_file_index.dart';
import 'package:localsend_app/model/beam_file_operations.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/beam_folder_selection.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/beam_file_browser_page.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';

enum _SearchScope { all, favorites, recents }

enum _SearchAction { refresh, clear, clearRecents }

/// Keeps one warm index alive across visits to the search page so reopening it
/// shows results immediately and refreshes incrementally in the background.
BeamFileIndex? _sharedIndex;
String? _sharedIndexKey;

class BeamFileSearchPage extends StatefulWidget {
  final List<BeamFileIndexSource> sources;
  final File historyFile;

  /// When provided, callers can add multiple results and whole folders to the
  /// basket directly from search without leaving the page for each item.
  final Future<void> Function(List<CrossFile>)? onAddFiles;

  const BeamFileSearchPage({required this.sources, required this.historyFile, this.onAddFiles, super.key});

  @override
  State<BeamFileSearchPage> createState() => _BeamFileSearchPageState();
}

class _BeamFileSearchPageState extends State<BeamFileSearchPage> {
  late BeamFileIndex _index;
  late final _sources = {for (final source in widget.sources) source.id: source};
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<BeamFileIndexProgress>? _scan;
  Timer? _debounce;
  DateTime? _lastCompletedAt;
  BeamFileIndexProgress? _progress;
  BeamFileCategory? _category;
  _SearchScope _scope = _SearchScope.all;
  String _query = '';
  bool _scanning = true;
  bool _scanFailed = false;
  bool _cleared = false;
  bool _busy = false;
  bool _selecting = false;
  final _selected = <String, BeamIndexedFile>{};
  int _refreshGeneration = 0;
  int _duplicateGeneration = 0;
  bool _duplicateBusy = false;
  int _duplicateCompleted = 0;
  int _duplicateTotal = 0;

  static String _identity(BeamIndexedFile file) => '${file.sourceId}\u0000${file.entry.id}';

  String get _cacheKey => '${widget.historyFile.path}|${widget.sources.map((source) => source.id).join(',')}';

  @override
  void initState() {
    super.initState();
    final key = _cacheKey;
    final warm = _sharedIndex != null && _sharedIndexKey == key;
    if (warm) {
      _index = _sharedIndex!;
      _scanning = true;
      // Keep previously loaded metadata visible; refresh incrementally in the background.
      _startScan(incremental: true);
    } else {
      _index = BeamFileIndex(historyFile: widget.historyFile);
      _sharedIndex = _index;
      _sharedIndexKey = key;
      _startScan(incremental: false);
    }
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (!_cleared && !_scanning) {
          final last = _lastCompletedAt;
          final stale = last == null || DateTime.now().difference(last).inSeconds >= 60;
          if (stale) {
            unawaited(_refresh(incremental: true));
          }
        }
      },
    );
  }

  void _startScan({required bool incremental}) {
    final generation = _refreshGeneration;
    final stream = incremental ? _index.refreshIncremental(widget.sources) : _index.refresh(widget.sources);
    _scan = stream.listen(
      (progress) {
        if (mounted && generation == _refreshGeneration) {
          setState(() {
            _progress = progress;
            if (progress.isComplete) {
              _scanning = false;
              _lastCompletedAt = DateTime.now();
            }
          });
        }
      },
      onError: (Object _) {
        if (mounted && generation == _refreshGeneration) {
          setState(() {
            _scanFailed = true;
            _scanning = false;
          });
        }
      },
      onDone: () {
        if (mounted && generation == _refreshGeneration) {
          setState(() => _scanning = false);
        }
      },
    );
  }

  Future<void> _refresh({bool incremental = false}) async {
    final generation = ++_refreshGeneration;
    _duplicateGeneration++;
    await _scan?.cancel();
    if (!mounted || generation != _refreshGeneration) {
      return;
    }
    setState(() {
      _scanning = true;
      _scanFailed = false;
      _cleared = false;
      _duplicateBusy = false;
      if (!incremental) {
        _progress = null;
      }
    });
    if (generation == _refreshGeneration) {
      _startScan(incremental: incremental);
    }
  }

  Future<void> _clear() async {
    final generation = ++_refreshGeneration;
    _duplicateGeneration++;
    await _scan?.cancel();
    if (mounted && generation == _refreshGeneration) {
      final fresh = BeamFileIndex(historyFile: widget.historyFile);
      _sharedIndex = fresh;
      _sharedIndexKey = _cacheKey;
      setState(() {
        _index = fresh;
        _cleared = true;
        _scanning = false;
        _selected.clear();
        _selecting = false;
        _progress = null;
        _scanFailed = false;
        _duplicateBusy = false;
      });
    }
  }

  @override
  void dispose() {
    _duplicateGeneration++;
    _lifecycle.dispose();
    _debounce?.cancel();
    unawaited(_scan?.cancel());
    super.dispose();
  }

  void _setSearch(String query) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 200), () {
      if (mounted) setState(() => _query = query);
    });
  }

  String _scopeLabel(_SearchScope scope) => switch (scope) {
    _SearchScope.all => t.beam.allFiles,
    _SearchScope.favorites => t.beam.favorites,
    _SearchScope.recents => t.beam.recents,
  };

  String _categoryLabel(BeamFileCategory category) => switch (category) {
    BeamFileCategory.photos => t.beam.photos,
    BeamFileCategory.videos => t.beam.videos,
    BeamFileCategory.audio => t.beam.audio,
    BeamFileCategory.documents => t.beam.documents,
    BeamFileCategory.archives => t.beam.archives,
    BeamFileCategory.folders => t.sendTab.picker.folder,
    BeamFileCategory.other => t.beam.otherFiles,
  };

  Future<void> _toggleFavorite(BeamIndexedFile file) async {
    try {
      await _index.toggleFavorite(file);
      if (mounted) {
        setState(() {});
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.general.error)));
      }
    }
  }

  Future<void> _select(BeamIndexedFile file) async {
    if (!file.entry.isAvailable) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.fileUnavailable)));
      }
      return;
    }
    if (widget.onAddFiles != null && _selecting) {
      setState(() {
        final key = _identity(file);
        if (_selected.remove(key) == null) {
          _selected[key] = file;
        }
      });
      return;
    }

    final source = _sources[file.sourceId]?.source;
    if (source == null || _busy) {
      return;
    }
    final navigator = Navigator.of(context);
    setState(() => _busy = true);
    try {
      if (file.entry.isDirectory) {
        if (!mounted || !navigator.mounted) return;
        final selected = await navigator.push<CrossFile>(
          MaterialPageRoute(
            builder: (_) => BeamFileBrowserPage(
              source: source,
              title: file.entry.name,
              initialFolders: [...file.folders, file.entry],
              onAddFiles: widget.onAddFiles,
            ),
          ),
        );
        if (selected != null && mounted && navigator.mounted) {
          navigator.pop(selected);
        }
      } else {
        final selected = await source.prepareSend(file.entry);
        if (!mounted) {
          await discardPreparedFiles(source, [selected]);
          return;
        }
        try {
          await _index.recordRecent(file);
        } on FileSystemException {
          // The file can still be sent when local history cannot be saved.
        }
        if (mounted && navigator.mounted) {
          navigator.pop(selected);
        }
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.fileUnavailable)));
        unawaited(_refresh(incremental: true));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _addItemsToBasket(List<BeamIndexedFile> items) async {
    final add = widget.onAddFiles;
    if (add == null || items.isEmpty || _busy) return;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    setState(() => _busy = true);
    final preparedBySource = <String, List<CrossFile>>{};
    final files = <CrossFile>[];
    var added = false;
    var skippedEmptyFolders = false;
    try {
      for (final item in items) {
        final source = _sources[item.sourceId]?.source;
        if (source == null || !item.entry.isAvailable) {
          throw const FormatException('Entry unavailable');
        }
        final List<CrossFile> batch;
        if (item.entry.isDirectory) {
          batch = await prepareBeamFolder(source, item.entry, onEmptyFolder: (_) => skippedEmptyFolders = true);
        } else {
          batch = [await source.prepareSend(item.entry)];
        }
        preparedBySource.putIfAbsent(item.sourceId, () => []).addAll(batch);
        files.addAll(batch);
      }

      if (files.isEmpty) {
        messenger.showSnackBar(SnackBar(content: Text(skippedEmptyFolders ? t.beam.emptyFoldersSkipped : t.beam.emptyFolder)));
        return;
      }
      if (!validBeamTransferPaths(files.map((file) => file.name))) {
        throw const FormatException('Conflicting relative paths');
      }

      await add(files);
      added = true;
      for (final item in items) {
        if (!item.entry.isDirectory) {
          try {
            await _index.recordRecent(item);
          } on FileSystemException {
            // Ignore optional history write failures.
          }
        }
      }
      if (mounted) {
        setState(() {
          _selected.clear();
          _selecting = false;
        });
        if (skippedEmptyFolders) {
          messenger.showSnackBar(SnackBar(content: Text(t.beam.emptyFoldersSkipped)));
        }
        navigator.pop();
      }
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(t.beam.folderSelectionFailed)));
    } finally {
      if (!added) {
        for (final entry in preparedBySource.entries) {
          final source = _sources[entry.key]?.source;
          if (source != null) {
            await discardPreparedFiles(source, entry.value);
          }
        }
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showStorage() async {
    final stats = _index.stats;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(t.beam.storageSummary),
              subtitle: Text(t.beam.indexedFiles(count: stats.fileCount)),
            ),
            for (final category in BeamFileCategory.values)
              if (stats.bytesByCategory[category] case final bytes?)
                ListTile(
                  title: Text(_categoryLabel(category)),
                  subtitle: LinearProgressIndicator(value: stats.knownBytes == 0 ? 0 : bytes / stats.knownBytes),
                  trailing: Text(bytes.asReadableFileSize),
                ),
            if (stats.unknownSizeCount > 0) ListTile(title: Text(t.beam.unknownFileSizes(count: stats.unknownSizeCount))),
          ],
        ),
      ),
    );
  }

  Future<void> _findDuplicates() async {
    if (_duplicateBusy || _scanning) return;
    final generation = ++_duplicateGeneration;
    final sources = {for (final source in widget.sources) source.id: source.source};
    final finder = BeamDuplicateFinder(sources);
    setState(() {
      _duplicateBusy = true;
      _duplicateCompleted = 0;
      _duplicateTotal = 0;
    });
    try {
      final result = await finder.scan(
        _index.indexedFiles,
        isCancelled: () => !mounted || generation != _duplicateGeneration,
        onProgress: (completed, total) {
          if (mounted && generation == _duplicateGeneration && (completed == total || completed % 8 == 0)) {
            setState(() {
              _duplicateCompleted = completed;
              _duplicateTotal = total;
            });
          }
        },
      );
      if (!mounted || result.cancelled || generation != _duplicateGeneration) return;
      await showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (_) => FractionallySizedBox(
          heightFactor: 0.88,
          child: SafeArea(
            child: _DuplicatesSheet(
              result: result,
              finder: finder,
              onDeleted: (items) async {
                await _index.removeEntries(items);
                if (mounted) setState(() {});
              },
            ),
          ),
        ),
      );
    } finally {
      if (mounted && generation == _duplicateGeneration) setState(() => _duplicateBusy = false);
    }
  }

  void _cancelDuplicates() {
    _duplicateGeneration++;
    setState(() => _duplicateBusy = false);
  }

  @override
  Widget build(BuildContext context) {
    final results = _index
        .search(
          _query,
          category: _category,
          within: switch (_scope) {
            _SearchScope.all => null,
            _SearchScope.favorites => _index.favorites,
            _SearchScope.recents => _index.recents,
          },
        )
        .where((file) => file.entry.isAvailable)
        .toList();
    final scanning = !_cleared && !_scanFailed && _scanning;
    final addFiles = widget.onAddFiles != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(t.beam.searchFiles),
        actions: [
          if (addFiles)
            IconButton(
              tooltip: t.beam.selectMultiple,
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _selecting = !_selecting;
                      if (!_selecting) _selected.clear();
                    }),
              icon: Icon(_selecting ? Icons.close : Icons.checklist),
            ),
          IconButton(tooltip: t.beam.storageSummary, onPressed: _showStorage, icon: const Icon(Icons.pie_chart_outline)),
          IconButton(
            tooltip: _duplicateBusy ? t.general.cancel : t.beam.findDuplicates,
            onPressed: _duplicateBusy ? _cancelDuplicates : (_scanning ? null : _findDuplicates),
            icon: Icon(_duplicateBusy ? Icons.close : Icons.content_copy),
          ),
          PopupMenuButton<_SearchAction>(
            enabled: !_busy,
            itemBuilder: (_) => [
              PopupMenuItem(value: _SearchAction.refresh, child: Text(t.beam.refreshSearch)),
              PopupMenuItem(value: _SearchAction.clear, child: Text(t.beam.clearCachedSearch)),
              PopupMenuItem(value: _SearchAction.clearRecents, child: Text(t.beam.clearRecentFiles)),
            ],
            onSelected: (action) async {
              switch (action) {
                case _SearchAction.refresh:
                  await _refresh(incremental: false);
                case _SearchAction.clear:
                  await _clear();
                case _SearchAction.clearRecents:
                  await _index.clearRecents();
                  if (mounted) setState(() {});
              }
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: TextField(
              onChanged: _setSearch,
              decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: t.beam.searchHint),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 8,
              children: [
                for (final scope in _SearchScope.values)
                  ChoiceChip(label: Text(_scopeLabel(scope)), selected: scope == _scope, onSelected: (_) => setState(() => _scope = scope)),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 8,
              children: [
                for (final category in BeamFileCategory.values)
                  FilterChip(
                    label: Text(_categoryLabel(category)),
                    selected: category == _category,
                    onSelected: (selected) => setState(() => _category = selected ? category : null),
                  ),
              ],
            ),
          ),
          if (scanning) const LinearProgressIndicator(),
          if (_duplicateBusy) LinearProgressIndicator(value: _duplicateTotal == 0 ? null : _duplicateCompleted / _duplicateTotal),
          if (_scanFailed || _progress?.unavailableSources.isNotEmpty == true)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(t.beam.unavailableSources),
            ),
          if (_progress?.isLimited == true)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(t.beam.indexLimit),
            ),
          Expanded(
            child: results.isEmpty
                ? (scanning ? const SizedBox() : Center(child: Text(t.beam.noMatchingFiles)))
                : ListView.builder(
                    itemCount: results.length,
                    itemBuilder: (context, index) {
                      final file = results[index];
                      final favorite = _index.isFavorite(file);
                      final selected = _selected.containsKey(_identity(file));
                      return ListTile(
                        leading: _selecting
                            ? Checkbox(
                                value: selected,
                                onChanged: (_) => _select(file),
                              )
                            : Icon(file.entry.isDirectory ? Icons.folder_outlined : Icons.insert_drive_file_outlined),
                        title: Text(file.entry.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                          [file.sourceLabel, ...file.folders.map((folder) => folder.name)].join(' / '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: _busy ? null : () async => _select(file),
                        onLongPress: addFiles && !_selecting
                            ? () => setState(() {
                                _selecting = true;
                                _selected[_identity(file)] = file;
                              })
                            : null,
                        trailing: _selecting
                            ? null
                            : Wrap(
                                spacing: 0,
                                children: [
                                  if (addFiles && file.entry.isDirectory)
                                    IconButton(
                                      tooltip: t.beam.addFolder,
                                      icon: const Icon(Icons.playlist_add),
                                      onPressed: _busy ? null : () async => _addItemsToBasket([file]),
                                    ),
                                  IconButton(
                                    tooltip: favorite ? t.beam.removeFromFavorites : t.beam.addToFavorites,
                                    icon: Icon(favorite ? Icons.star : Icons.star_border),
                                    onPressed: () async => _toggleFavorite(file),
                                  ),
                                ],
                              ),
                      );
                    },
                  ),
          ),
        ],
      ),
      bottomNavigationBar: _selecting && addFiles
          ? SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: FilledButton.icon(
                  onPressed: _busy || _selected.isEmpty ? null : () => _addItemsToBasket(_selected.values.toList()),
                  icon: const Icon(Icons.playlist_add_check),
                  label: Text(t.beam.addSelected(count: _selected.length)),
                ),
              ),
            )
          : null,
    );
  }
}

class _DuplicatesSheet extends StatefulWidget {
  final BeamDuplicateScanResult result;
  final BeamDuplicateFinder finder;
  final Future<void> Function(List<BeamIndexedFile> deleted) onDeleted;

  const _DuplicatesSheet({required this.result, required this.finder, required this.onDeleted});

  @override
  State<_DuplicatesSheet> createState() => _DuplicatesSheetState();
}

class _DuplicatesSheetState extends State<_DuplicatesSheet> {
  final _selected = <String, BeamIndexedFile>{};
  final _removed = <String>{};
  bool _busy = false;

  static String _identity(BeamIndexedFile file) => '${file.sourceId}\u0000${file.entry.id}';

  bool _canDelete(BeamIndexedFile file) =>
      !file.entry.isDirectory && file.entry.isAvailable && widget.finder.sources[file.sourceId] is BeamFileOperations;

  Future<void> _confirmDelete() async {
    final chosen = _selected.values.where((file) => !_removed.contains(_identity(file))).toList();
    if (chosen.isEmpty || _busy) return;
    var bytes = 0;
    for (final file in chosen) {
      final size = file.entry.size;
      if (size != null && size > 0) bytes += size;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t.general.delete),
        content: Text(t.beam.confirmDeleteCopies(count: chosen.length, size: bytes.asReadableFileSize)),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(t.general.cancel)),
          FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text(t.general.delete)),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);
    try {
      final cleanup = await widget.finder.deleteCopies(chosen);
      for (final file in cleanup.deleted) {
        final key = _identity(file);
        _selected.remove(key);
        _removed.add(key);
      }
      await widget.onDeleted(cleanup.deleted);
      if (!mounted) return;
      final freed = cleanup.deletedBytes.asReadableFileSize;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            cleanup.failedCount == 0
                ? t.beam.duplicatesDeleted(count: cleanup.deletedCount, size: freed)
                : t.beam.duplicatesDeleteFailed(count: cleanup.failedCount),
          ),
        ),
      );
      if (_removed.length >= widget.result.groups.fold<int>(0, (sum, group) => sum + group.files.length)) {
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final groups = [
      for (final group in widget.result.groups)
        if (group.files.any((file) => !_removed.contains(_identity(file)))) group,
    ];
    final hasDeletable = groups.any((group) => group.files.any(_canDelete));

    return Column(
      children: [
        ListTile(
          title: Text(t.beam.findDuplicates, style: Theme.of(context).textTheme.titleLarge),
          subtitle: hasDeletable ? Text(t.beam.duplicateDeleteHint) : null,
        ),
        Expanded(
          child: groups.isEmpty
              ? Center(child: Text(t.beam.noDuplicates))
              : ListView(
                  children: [
                    for (final group in groups)
                      ExpansionTile(
                        title: Text(t.beam.duplicateGroup(count: group.files.where((f) => !_removed.contains(_identity(f))).length)),
                        subtitle: Text(group.size.asReadableFileSize),
                        children: [
                          for (final file in group.files)
                            if (!_removed.contains(_identity(file)))
                              if (_canDelete(file))
                                CheckboxListTile(
                                  value: _selected.containsKey(_identity(file)),
                                  onChanged: _busy
                                      ? null
                                      : (_) {
                                          setState(() {
                                            final key = _identity(file);
                                            if (_selected.remove(key) == null) {
                                              _selected[key] = file;
                                            }
                                          });
                                        },
                                  title: Text(file.entry.name),
                                  subtitle: Text([file.sourceLabel, ...file.folders.map((folder) => folder.name)].join(' / ')),
                                )
                              else
                                ListTile(
                                  title: Text(file.entry.name),
                                  subtitle: Text([file.sourceLabel, ...file.folders.map((folder) => folder.name)].join(' / ')),
                                  trailing: const Icon(Icons.lock_outline, size: 20),
                                ),
                        ],
                      ),
                    if (widget.result.unreadableCount > 0) ListTile(title: Text(t.beam.unreadableFiles(count: widget.result.unreadableCount))),
                    if (widget.result.unknownSizeCount > 0) ListTile(title: Text(t.beam.unknownFileSizes(count: widget.result.unknownSizeCount))),
                  ],
                ),
        ),
        if (hasDeletable)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                FilledButton.icon(
                  onPressed: _busy || _selected.isEmpty ? null : _confirmDelete,
                  icon: const Icon(Icons.delete_outline),
                  label: Text(t.beam.deleteSelectedCopies(count: _selected.length)),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
