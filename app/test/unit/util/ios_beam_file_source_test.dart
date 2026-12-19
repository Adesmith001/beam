import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/beam_folder_selection.dart';
import 'package:localsend_app/util/native/ios_beam_file_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('beam-ios-file-source');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('discarding an iOS preparation removes only Beam temporary files', () async {
    final root = await Directory.systemTemp.createTemp('beam-ios-cleanup-');
    addTearDown(() => root.delete(recursive: true));
    final staged = await File('${root.path}/beam-123.txt').writeAsString('staged');
    final unrelated = await File('${root.path}/other.txt').writeAsString('keep');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(paths, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'stageDocument');
      return {'name': 'staged.txt', 'path': staged.path};
    });
    const source = IosBeamDocumentSource();
    final prepared = await source.prepareSend(const BeamFileEntry(id: 'doc', name: 'staged.txt', isDirectory: false));
    await source.discardPreparedFile(prepared.copyWith(path: unrelated.path));
    expect(await unrelated.exists(), isTrue);
    await source.discardPreparedFile(prepared);
    expect(await staged.exists(), isFalse);
  });

  test('durable iOS staged files can be discarded without touching other support files', () async {
    final root = await Directory.systemTemp.createTemp('beam-ios-support-');
    addTearDown(() => root.delete(recursive: true));
    final temporary = await Directory('${root.path}/temp').create();
    final staging = await Directory('${root.path}/beam-ios-staging').create();
    final staged = await File('${staging.path}/beam-123.txt').writeAsString('staged');
    final unrelated = await File('${root.path}/beam-other.txt').writeAsString('keep');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(paths, (call) async => call.method == 'getTemporaryDirectory' ? temporary.path : root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    messenger.setMockMethodCallHandler(channel, (_) async => {'name': 'staged.txt', 'path': staged.path});
    const source = IosBeamDocumentSource();
    final prepared = await source.prepareSend(const BeamFileEntry(id: 'doc', name: 'staged.txt', isDirectory: false));
    await source.discardPreparedFile(prepared.copyWith(path: unrelated.path));
    expect(await unrelated.exists(), isTrue);
    await source.discardPreparedFile(prepared);
    expect(await staged.exists(), isFalse);
  });

  test('search obtains existing limited Photos access without calling the permission prompt', () async {
    String? permission;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'photoAuthorizationStatus');
      expect(call.arguments, isNull);
      return permission;
    });

    expect(await iosBeamPhotoLibraryIfAuthorized(), isNull);
    permission = 'limited';
    expect((await iosBeamPhotoLibraryIfAuthorized())?.isLimited, isTrue);
    permission = 'authorized';
    expect((await iosBeamPhotoLibraryIfAuthorized())?.isLimited, isFalse);
  });

  test('iOS pickers retain readable files and report failed selections', () async {
    final root = await Directory.systemTemp.createTemp('beam-ios-pick-');
    addTearDown(() => root.delete(recursive: true));
    final first = await File('${root.path}/first.jpg').writeAsBytes([1, 2]);
    final second = await File('${root.path}/second.mov').writeAsBytes([3, 4, 5]);
    for (final method in ['pickPhotos', 'pickDocuments']) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, method);
        return [
          {'name': 'first.jpg', 'path': first.path},
          {'error': 'unavailable'},
          {'name': 'missing.jpg', 'path': '${root.path}/missing.jpg'},
          {'name': 'second.mov', 'path': second.path},
        ];
      });
      final result = await (method == 'pickPhotos' ? pickIosBeamPhotos() : pickIosBeamDocuments());
      expect(result.files.map((file) => file.name), ['first.jpg', 'second.mov']);
      expect(result.files.map((file) => file.size), [2, 3]);
      expect(result.failures, 2);
    }
  });

  test('loads local thumbnail bytes only when requested', () async {
    final thumbnail = Uint8List.fromList([1, 2, 3]);
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'photoAuthorizationStatus':
          return 'authorized';
        case 'listPhotos':
          return [
            {'id': 'local', 'name': 'Photo.heic', 'isDirectory': false},
            {'id': 'remote', 'name': 'Video.mov', 'isDirectory': false},
          ];
        case 'photoThumbnail':
          return call.arguments == 'local' ? thumbnail : null;
      }
      throw MissingPluginException(call.method);
    });

    final photos = (await iosBeamPhotoLibraryIfAuthorized())!;
    final entries = await photos.list();
    expect(calls, ['photoAuthorizationStatus', 'listPhotos']);
    expect(await photos.loadThumbnail(entries.first), thumbnail);
    expect(await photos.loadThumbnail(entries.last), isNull);
  });

  test('keeps saved folders as opaque IDs and sends a staged original under its provider name', () async {
    final cache = await Directory.systemTemp.createTemp('beam-ios-test');
    addTearDown(() => cache.delete(recursive: true));
    final staged = await File('${cache.path}/random.tmp').writeAsBytes([1, 2, 3]);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'listDocuments':
          if (call.arguments == null) {
            return [
              {'id': 'folder-id', 'name': 'Files', 'isDirectory': true},
            ];
          }
          expect(call.arguments, 'folder-id');
          return [
            {'id': 'folder-id/item', 'name': 'Report.pdf', 'isDirectory': false},
          ];
        case 'stageDocument':
          expect(call.arguments, 'folder-id/item');
          return {'path': staged.path, 'name': 'Report.pdf'};
      }
      throw MissingPluginException(call.method);
    });

    final root = (await iosBeamDocuments.list()).single;
    final entry = (await iosBeamDocuments.list(directoryId: root.id)).single;
    final file = await iosBeamDocuments.prepareSend(entry);
    expect(file.name, 'Report.pdf');
    expect(file.size, 3);
    expect(file.path, staged.path);
  });

  test('hidden documents remain visible and unavailable links prevent a partial folder selection', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'listDocuments');
      return [
        {'id': 'folder/link', 'name': 'link', 'isDirectory': false, 'reason': 'unavailable'},
        {'id': 'folder/.notes', 'name': '.notes', 'isDirectory': false, 'size': 4},
      ];
    });
    final entries = await iosBeamDocuments.list(directoryId: 'folder');
    expect(entries.map((entry) => entry.name), ['link', '.notes']);
    expect(entries.first.isAvailable, isFalse);
    expect(entries.last.isAvailable, isTrue);
    await expectLater(
      prepareBeamFolder(iosBeamDocuments, const BeamFileEntry(id: 'folder', name: 'Folder', isDirectory: true)),
      throwsFormatException,
    );
  });

  test('marks unsupported and discovered cloud-only originals unavailable', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'authorizePhotos':
          return 'limited';
        case 'listPhotos':
          return [
            {'id': 'live', 'name': 'Live.heic', 'isDirectory': false, 'reason': 'compoundAsset'},
            {'id': 'remote', 'name': 'Remote.mov', 'isDirectory': false},
          ];
        case 'stagePhoto':
          expect(call.arguments, 'remote');
          throw PlatformException(code: 'cloudOnly');
      }
      throw MissingPluginException(call.method);
    });

    final source = await openIosBeamPhotoLibrary();
    final entries = await source.list();
    expect(source.unavailableReason(entries.first), 'compoundAsset');
    expect(entries.first.isAvailable, isFalse);
    await expectLater(source.prepareSend(entries.last), throwsA(isA<PlatformException>()));
    final remote = (await source.list()).last;
    expect(source.unavailableReason(remote), 'cloudOnly');
    expect(remote.isAvailable, isFalse);
  });

  test('opens provider bytes lazily and removes the staged copy after reading', () async {
    final cache = await Directory.systemTemp.createTemp('beam-ios-read-test');
    addTearDown(() => cache.delete(recursive: true));
    final staged = File('${cache.path}/staged');
    var reads = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'stageDocument');
      reads++;
      await staged.writeAsBytes([4, 5, 6]);
      return {'path': staged.path, 'name': 'Report.pdf'};
    });

    final stream = iosBeamDocuments.openRead(const BeamFileEntry(id: 'folder-id/item', name: 'Report.pdf', isDirectory: false));
    expect(reads, 0);
    expect(await stream.expand((bytes) => bytes).toList(), [4, 5, 6]);
    expect(reads, 1);
    expect(await staged.exists(), isFalse);
  });
}
