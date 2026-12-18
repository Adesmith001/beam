import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/beam_duplicate_finder.dart';
import 'package:localsend_app/model/beam_file_index.dart';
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
