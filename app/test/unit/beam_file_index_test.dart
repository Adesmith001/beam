import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/beam_file_index.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';

void main() {
  test('searches authorized sources by filename, extension, folder, and category', () async {
    final index = BeamFileIndex();
    final source = _Source({
      null: [const BeamFileEntry(id: 'folder', name: 'Field Notes', isDirectory: true)],
      'folder': [_file('shared-id', 'Trip Report.PDF')],
    });
    final photos = _Source({
      null: [_file('shared-id', 'Trip Photo.JPG')],
    });

    await index.refresh([_config('documents', source), _config('photos', photos)]).drain<void>();

    expect(index.search('trip').map((file) => file.sourceId), containsAll(['documents', 'photos']));
    expect(index.search('.PDF field').single.folders.single.name, 'Field Notes');
    expect(index.search('', category: BeamFileCategory.photos).single.entry.name, 'Trip Photo.JPG');
    expect(index.search('', category: BeamFileCategory.folders).single.entry.id, 'folder');
    expect(index.search('trip', limit: 1), hasLength(1));
  });

  test('storage summary counts current authorized files and unknown sizes', () async {
    final index = BeamFileIndex();
    final source = _Source({
      null: [
        const BeamFileEntry(id: 'folder', name: 'Folder', isDirectory: true),
        const BeamFileEntry(id: 'photo', name: 'Photo.jpg', isDirectory: false, size: 4),
        const BeamFileEntry(id: 'report', name: 'Report.pdf', isDirectory: false, size: 6),
        const BeamFileEntry(id: 'unknown', name: 'Unknown.bin', isDirectory: false),
      ],
      'folder': const [],
    });
    await index.refresh([_config('files', source)]).drain<void>();
    final stats = index.stats;
    expect(stats.fileCount, 3);
    expect(stats.knownBytes, 10);
    expect(stats.unknownSizeCount, 1);
    expect(stats.bytesByCategory[BeamFileCategory.photos], 4);
    expect(stats.bytesByCategory[BeamFileCategory.documents], 6);

    source.entries[null] = [const BeamFileEntry(id: 'photo', name: 'Photo.jpg', isDirectory: false, size: 4)];
    await index.refresh([_config('files', source)]).drain<void>();
    expect(index.stats.fileCount, 1);
    expect(index.stats.knownBytes, 4);
  });

  test('reports progress and caps indexing even when folders form a cycle', () async {
    final index = BeamFileIndex(maxEntries: 2);
    const folder = BeamFileEntry(id: 'folder', name: 'Photos', isDirectory: true);
    final source = _Source({
      null: [folder],
      'folder': [folder, _file('photo', 'Favorite.JPG'), _file('excluded', 'Excluded.JPG')],
    });

    final progress = await index.refresh([_config('files', source)]).toList();

    expect(source.listed, [null, 'folder']);
    expect(progress.first.entries, 0);
    expect(progress.last.isComplete, isTrue);
    expect(progress.last.isLimited, isTrue);
    expect(index.search(''), hasLength(2));
  });

  test('publishes results before a later source finishes listing', () async {
    final index = BeamFileIndex();
    final first = _Source({
      null: [_file('early', 'Early.txt')],
    });
    final laterList = Completer<List<BeamFileEntry>>();
    final later = _Source({}, pending: laterList.future);
    final progress = <BeamFileIndexProgress>[];
    final scan = index.refresh([_config('first', first), _config('later', later)]).map(progress.add).drain<void>();

    await later.listStarted.future;
    final earlyEntries = progress.last.entries;
    laterList.complete([_file('later', 'Later.txt')]);
    await scan;

    expect(earlyEntries, 1);
    expect(progress.last.entries, 2);
  });

  test('drops revoked folders and removed sources on refresh', () async {
    final index = BeamFileIndex();
    final documents = _Source({
      null: [const BeamFileEntry(id: 'folder', name: 'Field Notes', isDirectory: true)],
      'folder': [_file('report', 'Trip Report.PDF')],
    });
    final photos = _Source({
      null: [_file('photo', 'Trip Photo.JPG')],
    });
    final configs = [_config('documents', documents), _config('photos', photos)];

    await index.refresh(configs).drain<void>();
    expect(index.search('trip'), hasLength(2));

    documents.entries.remove('folder');
    final partial = await index.refresh(configs).last;
    expect(index.search('field'), isEmpty);
    expect(index.search('trip').single.sourceId, 'photos');
    expect(partial.unavailableSources, {'documents'});

    documents.entries.clear();
    final progress = await index.refresh([_config('documents', documents)]).last;
    expect(progress.unavailableSources, {'documents'});
    expect(index.search('trip'), isEmpty);
  });

  test('restores favorite and recent identifiers only after a live listing', () async {
    final temporary = await Directory.systemTemp.createTemp('beam_file_index_test_');
    addTearDown(() => temporary.delete(recursive: true));
    final historyFile = File('${temporary.path}/history.json');
    final source = _Source({
      null: [_file('report', 'Confidential Name.pdf'), _file('note', 'Field Note.txt')],
    });
    final configs = [_config('files', source)];
    final original = BeamFileIndex(historyFile: historyFile);

    await original.refresh(configs).drain<void>();
    await original.toggleFavorite(original.search('confidential').single);
    await original.recordRecent(original.search('field').single);
    expect(await historyFile.readAsString(), isNot(contains('Confidential Name')));

    final restored = BeamFileIndex(historyFile: historyFile);
    expect(restored.favorites, isEmpty);
    expect(restored.recents, isEmpty);
    await restored.refresh(configs).drain<void>();
    expect(restored.favorites.single.entry.id, 'report');
    expect(restored.search('field', within: restored.recents).single.entry.id, 'note');
    expect(restored.search('field', within: restored.favorites), isEmpty);

    await restored.clearRecents();
    expect(restored.recents, isEmpty);
    expect(restored.favorites.single.entry.id, 'report');
    final cleared = BeamFileIndex(historyFile: historyFile);
    await cleared.refresh(configs).drain<void>();
    expect(cleared.recents, isEmpty);
    expect(cleared.favorites.single.entry.id, 'report');

    source.entries[null] = [_file('note', 'Field Note.txt')];
    await restored.refresh(configs).drain<void>();
    expect(restored.favorites, isEmpty);
    expect(restored.recents, isEmpty);
    expect(restored.favorites, isEmpty);
  });

  test('a refresh supersedes a pending listing from an older source set', () async {
    final index = BeamFileIndex();
    final delayedList = Completer<List<BeamFileEntry>>();
    final delayed = _Source({}, pending: delayedList.future);
    final current = _Source({
      null: [_file('current', 'Current.txt')],
    });
    final first = index.refresh([_config('old', delayed)]).drain<void>();
    await delayed.listStarted.future;

    await index.refresh([_config('new', current)]).drain<void>();
    delayedList.complete([_file('old', 'Old.txt')]);
    await first;

    expect(index.search('').single.entry.id, 'current');
  });

  test('refreshIncremental keeps cached results while scanning and prunes only reachable sources', () async {
    final index = BeamFileIndex();
    final sourceA = _Source({
      null: [_file('old', 'Old Report.txt')],
    });
    final sourceB = _Source({
      null: [_file('keep', 'Keep Note.txt')],
    });
    await index.refresh([_config('a', sourceA), _config('b', sourceB)]).drain<void>();
    await index.toggleFavorite(index.search('Old').single);

    final delayed = Completer<List<BeamFileEntry>>();
    final nextA = _Source({null: const []}, pending: delayed.future);
    sourceB.entries.clear(); // source B becomes unreachable

    final scanning = index.refreshIncremental([_config('a', nextA), _config('b', sourceB)]).drain<void>();
    await Future<void>.delayed(Duration.zero);
    // Cached entries are visible immediately during an incremental scan.
    expect(index.search('Old'), isNotEmpty);
    expect(index.search('Keep'), isNotEmpty);

    delayed.complete([_file('new', 'New Plan.txt')]);
    await scanning;

    expect(index.search('Old'), isEmpty);
    expect(index.search('New'), hasLength(1));
    // Entries from sources that failed to list are preserved.
    expect(index.search('Keep'), hasLength(1));

    await index.removeEntries(index.search('New'));
    expect(index.search('New'), isEmpty);
    expect(index.favorites, isEmpty);
  });
}

BeamFileEntry _file(String id, String name) => BeamFileEntry(id: id, name: name, isDirectory: false);

BeamFileIndexSource _config(String id, BeamFileSource source) => BeamFileIndexSource(id: id, label: id, source: source);

class _Source implements BeamFileSource {
  final Map<String?, List<BeamFileEntry>> entries;
  final Future<List<BeamFileEntry>>? pending;
  final listed = <String?>[];
  final listStarted = Completer<void>();

  _Source(this.entries, {this.pending});

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async {
    listed.add(directoryId);
    if (!listStarted.isCompleted) {
      listStarted.complete();
    }
    return pending ?? entries[directoryId] ?? (throw const FileSystemException('Access revoked'));
  }

  @override
  Stream<List<int>> openRead(BeamFileEntry entry) => throw UnsupportedError('Index reads metadata only');

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) => throw UnsupportedError('Index reads metadata only');
}
