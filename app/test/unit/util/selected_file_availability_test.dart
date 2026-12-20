import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/selected_file_availability.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  CrossFile file(String name, {String? path, List<int>? bytes}) => CrossFile(
    name: name,
    fileType: FileType.text,
    size: 1,
    thumbnail: null,
    asset: null,
    path: path,
    bytes: bytes,
    lastModified: null,
    lastAccessed: null,
  );

  test('finds the first missing source without discarding the selection', () async {
    final root = await Directory.systemTemp.createTemp('beam-check-selection-');
    addTearDown(() => root.delete(recursive: true));
    final present = await File(p.join(root.path, 'present.txt')).writeAsString('x');
    final selected = [
      file('message.txt', bytes: [1]),
      file('present.txt', path: present.path),
      file('missing.txt', path: p.join(root.path, 'gone')),
    ];
    expect((await firstUnavailableSelectedFile(selected))?.name, 'missing.txt');
    expect(selected, hasLength(3));
    expect(await firstUnavailableSelectedFile(selected.take(2)), isNull);
  });

  test('distinguishes a revoked Android source from an unknown size', () async {
    const channel = MethodChannel('org.localsend.localsend_app/localsend');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'beamContentSize');
      if ((call.arguments as Map)['uri'] == 'content://provider/revoked') throw PlatformException(code: 'unavailable');
      if ((call.arguments as Map)['uri'] == 'content://provider/changed') return 2;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    expect(await selectedFileAvailable(file('valid', path: 'content://provider/valid')), isTrue);
    expect(await selectedFileAvailable(file('revoked', path: 'content://provider/revoked')), isFalse);
    expect(await selectedFileAvailable(file('changed', path: 'content://provider/changed')), isFalse);
    expect(await selectedFileAvailable(file('empty')), isFalse);
  });

  test('rejects files and in-memory content whose size changed', () async {
    final root = await Directory.systemTemp.createTemp('beam-changed-selection-');
    addTearDown(() => root.delete(recursive: true));
    final source = await File(p.join(root.path, 'changed.txt')).writeAsString('changed');
    expect(await selectedFileAvailable(file('changed.txt', path: source.path)), isFalse);
    expect(await selectedFileAvailable(file('message.txt', bytes: [1, 2])), isFalse);
  });
}
