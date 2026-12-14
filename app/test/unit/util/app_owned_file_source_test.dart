import 'dart:io';

import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/util/native/app_owned_file_source.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  test('lists app-owned folders and streams their files', () async {
    final root = await Directory.systemTemp.createTemp('beam-files-');
    addTearDown(() => root.delete(recursive: true));
    final source = AppOwnedFileSource(root);
    await Directory(path.join(root.path, 'Project')).create();
    await File(path.join(root.path, 'Project', 'notes.txt')).writeAsBytes([10, 20, 30]);

    final folder = (await source.list()).single;
    expect(folder.name, 'Project');
    expect(folder.isDirectory, isTrue);

    final file = (await source.list(directoryId: folder.id)).single;
    expect(file.name, 'notes.txt');
    expect(file.size, 3);
    expect(file.modified, isNotNull);
    expect(await source.openRead(file).expand((bytes) => bytes).toList(), [10, 20, 30]);
  });

  test('rejects navigation outside Beam storage and detects a removed file', () async {
    final root = await Directory.systemTemp.createTemp('beam-files-');
    addTearDown(() => root.delete(recursive: true));
    final source = AppOwnedFileSource(root);
    await expectLater(source.list(directoryId: '..'), throwsA(isA<FileSystemException>()));

    final file = await File(path.join(root.path, 'removed.txt')).create();
    final entry = (await source.list()).single;
    await file.delete();
    await expectLater(source.prepareSend(entry), throwsA(isA<FileSystemException>()));
  });

  group('file operations', () {
    late Directory root;
    late AppOwnedFileSource source;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('beam-operations-');
      addTearDown(() => root.delete(recursive: true));
      source = AppOwnedFileSource(root);
    });

    test('creates folders, copies a tree, moves a file, renames it, and deletes a tree', () async {
      await source.createFolder(null, 'Original');
      await source.createFolder(null, 'Target');
      final original = (await source.list()).first;
      final target = (await source.list()).last;
      await source.createFolder(original.id, 'Empty');
      await File(path.join(root.path, 'Original', 'notes.txt')).writeAsString('contents');

      await source.copyInto(original, target.id);
      final copy = (await source.list(directoryId: target.id)).single;
      final children = await source.list(directoryId: copy.id);
      expect(children.map((entry) => entry.name), ['Empty', 'notes.txt']);
      expect(await File(await source.openPath(children.last)).readAsString(), 'contents');

      await source.moveInto(children.last, target.id);
      final moved = (await source.list(directoryId: target.id)).last;
      await source.rename(moved, 'renamed.txt');
      await source.delete(copy);
      expect((await source.list(directoryId: target.id)).single.name, 'renamed.txt');
      expect(await File(path.join(root.path, 'Original', 'notes.txt')).readAsString(), 'contents');
    });

    test('rejects traversal, the root, collisions, and operations inside the source tree', () async {
      await source.createFolder(null, 'Folder');
      await source.createFolder('Folder', 'Child');
      final folder = (await source.list()).single;
      const rootEntry = BeamFileEntry(id: '.', name: 'root', isDirectory: true);
      final failure = throwsA(isA<FileSystemException>());

      await expectLater(source.createFolder(null, '../outside'), failure);
      await expectLater(source.createFolder(null, 'Folder'), failure);
      await expectLater(source.rename(folder, 'nested/name'), failure);
      await expectLater(source.delete(rootEntry), failure);
      await expectLater(source.moveInto(folder, path.join('Folder', 'Child')), failure);
      await expectLater(source.copyInto(folder, path.join('Folder', 'Child')), failure);
      expect(await Directory(path.join(root.path, 'Folder', 'Child')).exists(), isTrue);
    });

    test('competing copies never overwrite an existing destination', () async {
      await source.createFolder(null, 'Target');
      await source.createFolder(null, 'A');
      await source.createFolder(null, 'B');
      await File(path.join(root.path, 'A', 'shared.txt')).writeAsString('first');
      await File(path.join(root.path, 'B', 'shared.txt')).writeAsString('second');
      final first = (await source.list(directoryId: 'A')).single;
      final second = (await source.list(directoryId: 'B')).single;
      final otherSource = AppOwnedFileSource(root);

      final winner = source.copyInto(first, 'Target');
      final rejected = expectLater(otherSource.copyInto(second, 'Target'), throwsA(isA<FileSystemException>()));
      await Future.wait([winner, rejected]);
      expect(await File(path.join(root.path, 'Target', 'shared.txt')).readAsString(), 'first');
    });

    test('rejects symlink destinations and removes partial directory copies', () async {
      final outside = await Directory.systemTemp.createTemp('beam-outside-');
      addTearDown(() => outside.delete(recursive: true));
      await source.createFolder(null, 'Original');
      await source.createFolder(null, 'Target');
      await _createDirectoryLink(path.join(root.path, 'Escape'), outside.path);
      await _createDirectoryLink(path.join(root.path, 'Original', 'Escape'), outside.path);
      final original = (await source.list()).first;
      await File(path.join(root.path, 'Original', 'existing.txt')).writeAsString('example');

      await expectLater(source.createFolder('Escape', 'Unexpected'), throwsA(isA<FileSystemException>()));
      await expectLater(source.copyInto(original, 'Target'), throwsA(isA<FileSystemException>()));
      expect(await outside.list().toList(), isEmpty);
      expect(await Directory(path.join(root.path, 'Target')).list().toList(), isEmpty);
    });
  });
}

Future<void> _createDirectoryLink(String link, String target) async {
  if (Platform.isWindows) {
    // Junctions can be created without the privilege Windows requires for symlinks.
    final result = await Process.run('cmd.exe', ['/d', '/c', 'mklink', '/J', link, target]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  } else {
    await Link(link).create(target);
  }
}
