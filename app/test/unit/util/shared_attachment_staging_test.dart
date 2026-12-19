import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';

void main() {
  test('shared files are staged independently and failed copies leave no partial folder', () async {
    final root = await Directory.systemTemp.createTemp('beam-share-test-');
    addTearDown(() => root.delete(recursive: true));
    final source = File('${root.path}/source.txt');
    await source.writeAsString('shared content');
    final staged = await stageSharedAttachment(source, root);
    await source.delete();
    expect(await staged.readAsString(), 'shared content');

    await expectLater(stageSharedAttachment(source, root), throwsA(isA<FileSystemException>()));
    final entries = await Directory('${root.path}/beam-shares').list().toList();
    expect(entries, hasLength(1));
    expect(entries.single.path, staged.parent.path);
    expect(await readSharedMetadata(source.path, lookup: (_) async => throw FileSystemException('Unavailable')), isNull);
    expect(await staged.readAsString(), 'shared content');
  });
}
