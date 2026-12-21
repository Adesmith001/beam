import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/beam_duplicate_finder.dart';
import 'package:localsend_app/model/beam_file_index.dart';
import 'package:localsend_app/model/beam_file_operations.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';

void main() {
  test('hashes matching sizes and groups only byte-identical authorized files', () async {
    final source = _Source({
      'one': [1, 2, 3, 4],
      'two': [1, 2, 3, 4],
      'different': [4, 3, 2, 1],
      'changed': [1, 2, 3],
      'single': [9, 9],
    });
    final files = [
      _file('one', 4),
      _file('two', 4),
      _file('different', 4),
      _file('changed', 4),
      _file('missing', 4),
      _file('single', 2),
      _file('unknown', null),
    ];
    final progress = <(int, int)>[];
    final result = await BeamDuplicateFinder({'files': source}).scan(files, onProgress: (done, total) => progress.add((done, total)));

    expect(source.opened, containsAll(['one', 'two', 'different', 'changed', 'missing']));
    expect(source.opened, isNot(contains('single')));
    expect(source.opened, isNot(contains('unknown')));
    expect(result.candidateCount, 5);
    expect(result.hashedCount, 3);
    expect(result.unreadableCount, 2);
    expect(result.unknownSizeCount, 1);
    expect(result.groups, hasLength(1));
    expect(result.groups.single.files.map((file) => file.entry.id), ['one', 'two']);
    expect(result.groups.single.recoverableBytes, 4);
    expect(progress.first, (0, 5));
    expect(progress.last, (5, 5));
  });

  test('cancellation discards partial duplicate results', () async {
    var cancelled = false;
    final source = _Source({
      'one': [1],
      'two': [1],
    }, afterRead: () => cancelled = true);
    final result = await BeamDuplicateFinder({'files': source}).scan(
      [_file('one', 1), _file('two', 1)],
      isCancelled: () => cancelled,
    );
    expect(result.cancelled, isTrue);
    expect(result.groups, isEmpty);
  });

  test('deleteCopies only deletes from sources implementing BeamFileOperations and reports freed bytes', () async {
    final owned = _DeletableSource({'good': 10, 'broken': 10});
    final readOnly = _Source({
      'saf-copy': [1],
    });
    final finder = BeamDuplicateFinder({'app': owned, 'saf': readOnly});

    final items = [
      BeamIndexedFile(
        sourceId: 'app',
        sourceLabel: 'Beam',
        entry: const BeamFileEntry(id: 'good', name: 'good.bin', isDirectory: false, size: 10),
      ),
      BeamIndexedFile(
        sourceId: 'app',
        sourceLabel: 'Beam',
        entry: const BeamFileEntry(id: 'broken', name: 'broken.bin', isDirectory: false, size: 10),
      ),
      BeamIndexedFile(
        sourceId: 'saf',
        sourceLabel: 'SAF',
        entry: const BeamFileEntry(id: 'saf-copy', name: 'copy.bin', isDirectory: false, size: 10),
      ),
    ];

    final result = await finder.deleteCopies(items);
    expect(result.deletedCount, 1);
    expect(result.deletedBytes, 10);
    expect(result.failedCount, 2);
    expect(owned.deleted, ['good']);
    expect(owned.contents.containsKey('good'), isFalse);
    expect(owned.contents.containsKey('broken'), isTrue);
  });
}

BeamIndexedFile _file(String id, int? size) => BeamIndexedFile(
  sourceId: 'files',
  sourceLabel: 'Files',
  entry: BeamFileEntry(id: id, name: '$id.bin', isDirectory: false, size: size),
);

class _Source implements BeamFileSource {
  final Map<String, List<int>> contents;
  final void Function()? afterRead;
  final opened = <String>[];

  _Source(this.contents, {this.afterRead});

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) => throw UnimplementedError();

  @override
  Stream<List<int>> openRead(BeamFileEntry entry) async* {
    opened.add(entry.id);
    final bytes = contents[entry.id];
    if (bytes == null) throw const FileSystemException('Access revoked');
    afterRead?.call();
    yield bytes;
  }

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) => throw UnimplementedError();
}

class _DeletableSource implements BeamFileSource, BeamFileOperations {
  final Map<String, int> contents;
  final List<String> deleted = [];

  _DeletableSource(this.contents);

  @override
  Future<void> delete(BeamFileEntry entry) async {
    if (entry.id == 'broken') throw const FileSystemException('Busy');
    contents.remove(entry.id);
    deleted.add(entry.id);
  }

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async => const [];

  @override
  Stream<List<int>> openRead(BeamFileEntry entry) => const Stream.empty();

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) => throw UnimplementedError();

  @override
  Future<void> createFolder(String? directoryId, String name) => throw UnimplementedError();

  @override
  Future<void> rename(BeamFileEntry entry, String name) => throw UnimplementedError();

  @override
  Future<void> copyInto(BeamFileEntry entry, String? directoryId) => throw UnimplementedError();

  @override
  Future<void> moveInto(BeamFileEntry entry, String? directoryId) => throw UnimplementedError();

  @override
  Future<String> openPath(BeamFileEntry entry) => throw UnimplementedError();
}
