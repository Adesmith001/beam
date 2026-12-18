import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_duplicate_finder.dart';
import 'package:localsend_app/model/beam_file_index.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/beam_file_browser_page.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';

enum _SearchScope { all, favorites, recents }

enum _SearchAction { refresh, clear, clearRecents }

class BeamFileSearchPage extends StatefulWidget {
  final List<BeamFileIndexSource> sources;
  final File historyFile;

  const BeamFileSearchPage({required this.sources, required this.historyFile, super.key});

  @override
  State<BeamFileSearchPage> createState() => _BeamFileSearchPageState();
}

class _BeamFileSearchPageState extends State<BeamFileSearchPage> {
  late BeamFileIndex _index = BeamFileIndex(historyFile: widget.historyFile);
  late final _sources = {for (final source in widget.sources) source.id: source};
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<BeamFileIndexProgress>? _scan;
  Timer? _debounce;
  BeamFileIndexProgress? _progress;
  BeamFileCategory? _category;
  _SearchScope _scope = _SearchScope.all;
  String _query = '';
  bool _scanFailed = false;
  bool _cleared = false;
  bool _busy = false;
  int _refreshGeneration = 0;
  int _duplicateGeneration = 0;
  bool _duplicateBusy = false;
  int _duplicateCompleted = 0;
  int _duplicateTotal = 0;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (!_cleared) {
          unawaited(_refresh());
        }
      },
    );
    _scan = _startScan();
  }

  StreamSubscription<BeamFileIndexProgress> _startScan() => _index
      .refresh(widget.sources)
      .listen(
        (progress) {
          if (mounted) {
            setState(() => _progress = progress);
          }
        },
        onError: (Object _) {
          if (mounted) {
            setState(() => _scanFailed = true);
          }
        },
      );

  Future<void> _refresh() async {
    final generation = ++_refreshGeneration;
    _duplicateGeneration++;
    await _scan?.cancel();
    if (!mounted || generation != _refreshGeneration) {
      return;
    }
    setState(() {
      _progress = null;
      _scanFailed = false;
      _cleared = false;
      _duplicateBusy = false;
    });
    _scan = _startScan();
  }

  Future<void> _clear() async {
    final generation = ++_refreshGeneration;
    _duplicateGeneration++;
    await _scan?.cancel();
    if (mounted && generation == _refreshGeneration) {
      setState(() {
        _index = BeamFileIndex(historyFile: widget.historyFile);
        _cleared = true;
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
    _debounce = Timer(const Duration(milliseconds: 200), () => setState(() => _query = query));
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
    final source = _sources[file.sourceId]?.source;
    if (source == null || _busy) {
      return;
    }
    final navigator = Navigator.of(context);
    setState(() => _busy = true);
    try {
      final selected = file.entry.isDirectory
          ? await navigator.push<CrossFile>(
              MaterialPageRoute(
                builder: (_) => BeamFileBrowserPage(
                  source: source,
                  title: file.sourceLabel,
                  initialFolders: [...file.folders, file.entry],
                ),
              ),
            )
          : await source.prepareSend(file.entry);
      if (selected != null && mounted) {
        if (!file.entry.isDirectory) {
          try {
            await _index.recordRecent(file);
          } on FileSystemException {
            // The file can still be sent when local history cannot be saved.
          }
        }
        if (mounted && navigator.mounted) {
          navigator.pop(selected);
        }
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.fileUnavailable)));
        await _refresh();
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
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
    if (_duplicateBusy || _progress?.isComplete != true) return;
    final generation = ++_duplicateGeneration;
    setState(() {
      _duplicateBusy = true;
      _duplicateCompleted = 0;
      _duplicateTotal = 0;
    });
    final finder = BeamDuplicateFinder({for (final source in widget.sources) source.id: source.source});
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
        builder: (context) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              ListTile(title: Text(t.beam.findDuplicates)),
              if (result.groups.isEmpty) ListTile(title: Text(t.beam.noDuplicates)),
              for (final group in result.groups)
                ExpansionTile(
                  title: Text(t.beam.duplicateGroup(count: group.files.length)),
                  subtitle: Text(group.size.asReadableFileSize),
                  children: [
                    for (final file in group.files)
                      ListTile(
                        title: Text(file.entry.name),
                        subtitle: Text([file.sourceLabel, ...file.folders.map((folder) => folder.name)].join(' / ')),
                        onTap: () {
                          Navigator.of(context).pop();
                          unawaited(_select(file));
                        },
                      ),
                  ],
                ),
              if (result.unreadableCount > 0) ListTile(title: Text(t.beam.unreadableFiles(count: result.unreadableCount))),
              if (result.unknownSizeCount > 0) ListTile(title: Text(t.beam.unknownFileSizes(count: result.unknownSizeCount))),
            ],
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
    final results = _index.search(
      _query,
      category: _category,
      within: switch (_scope) {
        _SearchScope.all => null,
        _SearchScope.favorites => _index.favorites,
        _SearchScope.recents => _index.recents,
      },
    );
    final scanning = !_cleared && !_scanFailed && _progress?.isComplete != true;

    return Scaffold(
      appBar: AppBar(
        title: Text(t.beam.searchFiles),
        actions: [
          IconButton(tooltip: t.beam.storageSummary, onPressed: _showStorage, icon: const Icon(Icons.pie_chart_outline)),
          IconButton(
            tooltip: _duplicateBusy ? t.general.cancel : t.beam.findDuplicates,
            onPressed: _duplicateBusy ? _cancelDuplicates : (_progress?.isComplete != true ? null : _findDuplicates),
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
                  await _refresh();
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
                      return ListTile(
                        leading: Icon(file.entry.isDirectory ? Icons.folder_outlined : Icons.insert_drive_file_outlined),
                        title: Text(file.entry.name),
                        subtitle: Text([file.sourceLabel, ...file.folders.map((folder) => folder.name)].join(' / ')),
                        onTap: _busy ? null : () async => _select(file),
                        trailing: IconButton(
                          tooltip: favorite ? t.beam.removeFromFavorites : t.beam.addToFavorites,
                          icon: Icon(favorite ? Icons.star : Icons.star_border),
                          onPressed: () async => _toggleFavorite(file),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
