import 'dart:io';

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
}
