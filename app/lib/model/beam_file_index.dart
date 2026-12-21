import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:localsend_app/model/beam_file_source.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as path;

enum BeamFileCategory { photos, videos, audio, documents, archives, folders, other }

class BeamFileIndexSource {
  final String id;
  final String label;
  final BeamFileSource source;
  final BeamFileCategory? category;

  const BeamFileIndexSource({required this.id, required this.label, required this.source, this.category});
}

typedef _FileKey = (String, String);

class BeamIndexedFile {
  final String sourceId;
  final String sourceLabel;
  final BeamFileEntry entry;
  final List<BeamFileEntry> folders;
  final BeamFileCategory? _sourceCategory;

  BeamIndexedFile({
    required this.sourceId,
    required this.sourceLabel,
    required this.entry,
    this.folders = const [],
    BeamFileCategory? category,
  }) : _sourceCategory = category;

  late final String extension = entry.isDirectory ? '' : path.extension(entry.name).toLowerCase().replaceFirst('.', '');
  late final BeamFileCategory category = _category();
  late final String _searchableName = [entry.name, for (final folder in folders) folder.name].join(' ').toLowerCase();

  _FileKey get _key => (sourceId, entry.id);

  BeamFileCategory _category() {
    if (entry.isDirectory) {
      return BeamFileCategory.folders;
    }
    final sourceCategory = _sourceCategory;
    if (sourceCategory != null) {
      return sourceCategory;
    }
    if (_archiveExtensions.contains(extension)) {
      return BeamFileCategory.archives;
    }
    if (_documentExtensions.contains(extension)) {
      return BeamFileCategory.documents;
    }
    return switch (lookupMimeType(entry.name)?.split('/').first) {
      'image' => BeamFileCategory.photos,
      'video' => BeamFileCategory.videos,
      'audio' => BeamFileCategory.audio,
      'text' => BeamFileCategory.documents,
      _ => BeamFileCategory.other,
    };
  }
}

const _archiveExtensions = {'7z', 'bz2', 'gz', 'rar', 'tar', 'tgz', 'xz', 'zip'};
const _documentExtensions = {
  'csv',
  'doc',
  'docm',
  'docx',
  'epub',
  'key',
  'md',
  'numbers',
  'odp',
  'ods',
  'odt',
  'pages',
  'pdf',
  'ppt',
  'pptx',
  'rtf',
  'xls',
  'xlsx',
};

class BeamFileIndexProgress {
  final int entries;
  final bool isComplete;
  final bool isLimited;
  final Set<String> unavailableSources;

  const BeamFileIndexProgress({
    required this.entries,
    required this.isComplete,
    required this.isLimited,
    required this.unavailableSources,
  });
}

class BeamFileIndexStats {
  final int fileCount;
  final int knownBytes;
  final int unknownSizeCount;
  final Map<BeamFileCategory, int> bytesByCategory;

  const BeamFileIndexStats({
    required this.fileCount,
    required this.knownBytes,
    required this.unknownSizeCount,
    required this.bytesByCategory,
  });
}

typedef _PendingFolder = ({BeamFileIndexSource config, BeamIndexedFile? file});

class BeamFileIndex {
  final File? historyFile;
  final int maxEntries;

  final _entries = <_FileKey, BeamIndexedFile>{};
  final _favoriteKeys = <_FileKey>{};
  final _recentKeys = <_FileKey>[];
  int _generation = 0;
  Future<void>? _historyLoad;
  Future<void> _historyWrites = Future.value();

  BeamFileIndex({this.historyFile, this.maxEntries = 100000}) : assert(maxEntries > 0);

  /// Summarizes metadata from the current authorized listing only.
  BeamFileIndexStats get stats {
    var fileCount = 0;
    var knownBytes = 0;
    var unknownSizeCount = 0;
    final bytesByCategory = <BeamFileCategory, int>{};
    for (final file in _entries.values) {
      if (file.entry.isDirectory) continue;
      fileCount++;
      final size = file.entry.size;
      if (size == null || size < 0) {
        unknownSizeCount++;
      } else {
        knownBytes += size;
        bytesByCategory.update(file.category, (previous) => previous + size, ifAbsent: () => size);
      }
    }
    return BeamFileIndexStats(
      fileCount: fileCount,
      knownBytes: knownBytes,
      unknownSizeCount: unknownSizeCount,
      bytesByCategory: Map.unmodifiable(bytesByCategory),
    );
  }

  /// Drops previously observed metadata immediately and scans the current sources.
  /// A newer refresh supersedes any unfinished scan.
  Stream<BeamFileIndexProgress> refresh(Iterable<BeamFileIndexSource> sources) {
    final byId = {for (final source in sources) source.id: source};
    _entries.clear();
    return _scan(++_generation, byId.values);
  }

  /// Scans the current sources while keeping previously indexed entries visible.
  /// Once the scan completes, entries of successfully scanned sources that no
  /// longer exist are removed; entries from unreachable sources are kept.
  Stream<BeamFileIndexProgress> refreshIncremental(Iterable<BeamFileIndexSource> sources) {
    final byId = {for (final source in sources) source.id: source};
    return _scan(++_generation, byId.values, pruneSourceIds: byId.keys.toSet());
  }

  /// Removes deleted entries from the index, favorites and recents.
  Future<void> removeEntries(Iterable<BeamIndexedFile> items) async {
    final keys = items.map((item) => item._key).toSet();
    for (final key in keys) {
      _entries.remove(key);
    }
    _favoriteKeys.removeAll(keys);
    _recentKeys.removeWhere(keys.contains);
    await _saveHistory();
  }

  Stream<BeamFileIndexProgress> _scan(
    int generation,
    Iterable<BeamFileIndexSource> configs, {
    Set<String>? pruneSourceIds,
  }) async* {
    if (generation != _generation) {
      return;
    }

    final visited = <_FileKey>{};
    final seen = <_FileKey>{};
    final unavailableSources = <String>{};
    final pending = Queue<_PendingFolder>.of(configs.map((config) => (config: config, file: null)));
    var isLimited = false;
    var processed = 0;
    var foldersListed = 0;

    BeamFileIndexProgress progress({required bool complete}) => BeamFileIndexProgress(
      entries: _entries.length,
      isComplete: complete,
      isLimited: isLimited,
      unavailableSources: Set.unmodifiable(unavailableSources),
    );

    yield progress(complete: false);
    await (_historyLoad ??= _readHistory());

    while (generation == _generation && pending.isNotEmpty) {
      final (config: config, file: folder) = pending.removeFirst();
      List<BeamFileEntry> children;
      try {
        children = await config.source.list(directoryId: folder?.entry.id);
      } catch (_) {
        if (generation != _generation) {
          return;
        }
        unavailableSources.add(config.id);
        yield progress(complete: false);
        continue;
      }

      if (generation != _generation) {
        return;
      }
      if (folder != null) {
        _entries[folder._key] = folder;
      }
      final folders = folder == null ? const <BeamFileEntry>[] : List<BeamFileEntry>.unmodifiable([...folder.folders, folder.entry]);
      for (final child in children) {
        final key = (config.id, child.id);
        if (child.isAvailable && !visited.contains(key)) {
          if (visited.length >= maxEntries) {
            isLimited = true;
            break;
          }

          visited.add(key);
          seen.add(key);
          final file = BeamIndexedFile(sourceId: config.id, sourceLabel: config.label, entry: child, folders: folders, category: config.category);
          if (child.isDirectory) {
            if (folders.length < 64) {
              pending.add((config: config, file: file));
            } else {
              isLimited = true;
            }
          } else {
            _entries[key] = file;
          }
        }

        if (++processed >= 256) {
          processed = 0;
          yield progress(complete: false);
          await Future<void>.delayed(Duration.zero);
          if (generation != _generation) {
            return;
          }
        }
      }
      if (folder == null || ++foldersListed >= 32) {
        foldersListed = 0;
        yield progress(complete: false);
      }
    }
    if (generation == _generation) {
      if (pruneSourceIds != null && !isLimited) {
        _entries.removeWhere(
          (key, _) => pruneSourceIds.contains(key.$1) && !unavailableSources.contains(key.$1) && !seen.contains(key),
        );
      }
      yield progress(complete: true);
    }
  }

  List<BeamIndexedFile> search(String query, {BeamFileCategory? category, int limit = 200, Iterable<BeamIndexedFile>? within}) {
    if (limit <= 0) {
      return const [];
    }

    final terms = query.trim().toLowerCase().split(RegExp(r'\s+')).where((term) => term.isNotEmpty).toList();
    final candidates = within == null ? _entries.values : within.map((file) => _entries[file._key]).nonNulls;
    final matches = <BeamIndexedFile>[];
    for (final file in candidates) {
      if (category != null && file.category != category) {
        continue;
      }
      if (terms.every(
        (term) => term.startsWith('.') && term.length > 1 ? file.extension == term.substring(1) : file._searchableName.contains(term),
      )) {
        matches.add(file);
        if (matches.length == limit) {
          break;
        }
      }
    }
    return matches;
  }

  List<BeamIndexedFile> get favorites => _favoriteKeys.map((key) => _entries[key]).nonNulls.toList();
  List<BeamIndexedFile> get recents => _recentKeys.map((key) => _entries[key]).nonNulls.toList();
  List<BeamIndexedFile> get indexedFiles => List.unmodifiable(_entries.values.where((file) => !file.entry.isDirectory));

  bool isFavorite(BeamIndexedFile file) => _favoriteKeys.contains(file._key);

  Future<void> toggleFavorite(BeamIndexedFile file) async {
    if (!file.entry.isAvailable) {
      return;
    }
    await (_historyLoad ??= _readHistory());
    if (!_favoriteKeys.remove(file._key)) {
      _favoriteKeys.add(file._key);
    }
    await _saveHistory();
  }

  Future<void> recordRecent(BeamIndexedFile file) async {
    if (!file.entry.isAvailable) {
      return;
    }
    await (_historyLoad ??= _readHistory());
    _recentKeys.remove(file._key);
    _recentKeys.insert(0, file._key);
    if (_recentKeys.length > 100) {
      _recentKeys.removeLast();
    }
    await _saveHistory();
  }

  Future<void> clearRecents() async {
    await (_historyLoad ??= _readHistory());
    _recentKeys.clear();
    await _saveHistory();
  }

  Future<void> _readHistory() async {
    final file = historyFile;
    if (file == null) {
      return;
    }
    try {
      final data = jsonDecode(await file.readAsString());
      if (data is Map<String, dynamic>) {
        _favoriteKeys.addAll(_readKeys(data['favorites']));
        _recentKeys.addAll(_readKeys(data['recents']).toSet().take(100));
      }
    } on FileSystemException {
      // History is optional, and there is no file on the first run.
    } on FormatException {
      // A corrupt history file can be replaced by the next update.
    }
  }

  Iterable<_FileKey> _readKeys(Object? value) sync* {
    if (value is List) {
      for (final item in value) {
        if (item case [String sourceId, String entryId]) {
          yield (sourceId, entryId);
        }
      }
    }
  }

  Future<void> _saveHistory() {
    final file = historyFile;
    if (file == null) {
      return Future.value();
    }

    final write = _historyWrites.then((_) async {
      final payload = jsonEncode({
        'favorites': [
          for (final (sourceId, entryId) in _favoriteKeys) [sourceId, entryId],
        ],
        'recents': [
          for (final (sourceId, entryId) in _recentKeys) [sourceId, entryId],
        ],
      });
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(payload, flush: true);
      await temporary.rename(file.path);
    });
    _historyWrites = write.onError<FileSystemException>((_, _) {});
    return write;
  }
}
