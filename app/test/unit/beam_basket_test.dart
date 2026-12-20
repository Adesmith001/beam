import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/send_recovery_store.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android;
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/rust/api/model.dart' show FileMetadata;
import 'package:localsend_isolates/rust/frb_generated.dart';
import 'package:path/path.dart' as p;
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _MetadataApi extends Fake implements RustLibApi {
  @override
  Future<FileMetadata?> crateApiMetadataReadFileMetadata({required String path}) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.initMock(api: _MetadataApi()));

  test('the basket restores selection across container restarts', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    RefenaContainer createContainer() => RefenaContainer(
      observers: [SelectionPersistenceObserver()],
      overrides: [selectionPreferencesProvider.overrideWithValue(preferences)],
    );

    final first = createContainer();
    first.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: 'Old'));
    first.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: 'Beam'));
    await Future<void>.delayed(Duration.zero);
    final restored = createContainer();
    expect(restored.read(selectedSendingFilesProvider).map((file) => file.bytes).toList(), ['Old'.codeUnits, 'Beam'.codeUnits]);
  });

  test('the basket retains a missing file so the user can resolve it', () async {
    final missing = CrossFile(
      name: 'missing.txt',
      fileType: FileType.text,
      size: 4,
      thumbnail: null,
      asset: null,
      path: p.join(Directory.systemTemp.path, 'beam-missing-file', 'missing.txt'),
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    SharedPreferences.setMockInitialValues({
      selectionBasketKey: [missing.serialize()],
    });
    final preferences = await SharedPreferences.getInstance();
    final ref = RefenaContainer(overrides: [selectionPreferencesProvider.overrideWithValue(preferences)]);
    addTearDown(ref.disposeContainer);
    expect(ref.read(selectedSendingFilesProvider).single.name, 'missing.txt');
  });

  test('the basket restores a photo by library ID instead of its temporary path', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    RefenaContainer createContainer() => RefenaContainer(
      observers: [SelectionPersistenceObserver()],
      overrides: [selectionPreferencesProvider.overrideWithValue(preferences)],
    );
    final first = createContainer();
    final asset = AssetEntity(id: 'photo:1', typeInt: 1, width: 1, height: 1);
    final photo = CrossFile(
      name: 'photo.jpg',
      fileType: FileType.image,
      size: 3,
      thumbnail: null,
      asset: asset,
      path: '/temporary/photo.jpg',
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await first.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [photo, photo], converter: Future.value));
    expect(first.read(selectedSendingFilesProvider), hasLength(1));
    await Future<void>.delayed(Duration.zero);
    final restored = createContainer();
    final saved = restored.read(selectedSendingFilesProvider).single;
    expect(SendRecoveryStore.assetIdFromPath(saved.path), 'photo:1');
    expect(saved.asset, isNull);
    final reopened = await SendRecoveryStore.reopenSelectedAssets(
      [saved],
      lookup: (_) async => (entity: asset, path: '/new/photo.jpg', size: 3),
    );
    expect(reopened.single.path, '/new/photo.jpg');
    await expectLater(SendRecoveryStore.reopenSelectedAssets([saved], lookup: (_) async => null), throwsA(isA<FileSystemException>()));
  });

  test('distinct pathless photos and in-memory files remain selected', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    CrossFile file(String name, {AssetEntity? asset}) => CrossFile(
      name: name,
      fileType: FileType.image,
      size: 1,
      thumbnail: null,
      asset: asset,
      path: null,
      bytes: asset == null ? [1] : null,
      lastModified: null,
      lastAccessed: null,
    );
    final first = file('one.jpg', asset: AssetEntity(id: 'one', typeInt: 1, width: 1, height: 1));
    final second = file('two.jpg', asset: AssetEntity(id: 'two', typeInt: 1, width: 1, height: 1));
    await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsync(
          AddFilesAction(files: [first, second, first, file('three.png'), file('four.png')], converter: Future.value),
        );
    expect(ref.read(selectedSendingFilesProvider).map((item) => item.name), ['one.jpg', 'two.jpg', 'three.png', 'four.png']);
  });

  test('clipboard images are staged and restored after restart', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final support = await Directory.systemTemp.createTemp('beam-clipboard-test-');
    addTearDown(() => support.delete(recursive: true));
    RefenaContainer createContainer() => RefenaContainer(
      observers: [SelectionPersistenceObserver()],
      overrides: [selectionPreferencesProvider.overrideWithValue(preferences)],
    );
    final first = createContainer();
    addTearDown(first.disposeContainer);
    await first
        .redux(selectedSendingFilesProvider)
        .dispatchAsync(
          AddBinaryAction(bytes: Uint8List.fromList([1, 2, 3]), fileType: FileType.image, fileName: 'clipboard.png', supportDirectory: support),
        );
    await Future<void>.delayed(Duration.zero);
    final restored = createContainer();
    addTearDown(restored.disposeContainer);
    final item = restored.read(selectedSendingFilesProvider).single;
    expect(item.name, 'clipboard.png');
    expect(item.bytes, isNull);
    expect(await File(item.path!).readAsBytes(), [1, 2, 3]);
  });

  test('removing a selection does not delete a file that another transfer may still use', () async {
    final root = await Directory.systemTemp.createTemp('beam-selected-cache-');
    addTearDown(() => root.delete(recursive: true));
    final cached = await File(p.join(root.path, 'cached.txt')).writeAsString('transfer data');
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final selected = CrossFile(
      name: 'cached.txt',
      fileType: FileType.text,
      size: 13,
      thumbnail: null,
      asset: null,
      path: cached.path,
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [selected], converter: Future.value));
    ref.redux(selectedSendingFilesProvider).dispatch(RemoveSelectedFileAction(0));
    expect(ref.read(selectedSendingFilesProvider), isEmpty);
    expect(await cached.readAsString(), 'transfer data');
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [selected], converter: Future.value));
    ref.redux(selectedSendingFilesProvider).dispatch(ClearSelectionAction());
    expect(ref.read(selectedSendingFilesProvider), isEmpty);
    expect(await cached.readAsString(), 'transfer data');
  });

  test('an Android folder selection keeps relative paths and ignores repeated documents', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    const folder = 'content://com.android.externalstorage.documents/tree/primary%3ADocuments';
    const uri = '$folder/document/primary%3ADocuments%2FTest.pdf';
    final item = android.FileInfo(name: 'Test.pdf', size: 12, uri: uri, lastModified: null);
    final result = android.PickDirectoryResult(directoryUri: folder, files: [item, item]);
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddAndroidDirectoryAction(result));
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddAndroidDirectoryAction(result));
    final selected = ref.read(selectedSendingFilesProvider);
    expect(selected, hasLength(1));
    expect(selected.single.name, 'Documents/Test.pdf');
    expect(selected.single.path, uri);
    var emptyReported = false;
    await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsync(
          AddAndroidDirectoryAction(
            android.PickDirectoryResult(directoryUri: folder, files: []),
            onEmptyFolder: () => emptyReported = true,
          ),
        );
    expect(emptyReported, isTrue);
    emptyReported = false;
    await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsync(
          AddAndroidDirectoryAction(
            android.PickDirectoryResult(directoryUri: folder, files: [item], hasEmptyFolders: true),
            onEmptyFolder: () => emptyReported = true,
          ),
        );
    expect(emptyReported, isTrue);
  });

  test('a file already selected individually is also retained inside its Android folder', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    const folder = 'content://provider/tree/root';
    const uri = '$folder/document/file-id';
    final single = CrossFile(
      name: 'note.txt',
      fileType: FileType.text,
      size: 1,
      thumbnail: null,
      asset: null,
      path: uri,
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [single], converter: Future.value));
    final entry = android.FileInfo(name: 'note.txt', size: 1, uri: uri, lastModified: null, relativePath: 'Folder/note.txt');
    final selection = android.PickDirectoryResult(directoryUri: folder, files: [entry]);
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddAndroidDirectoryAction(selection));
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddAndroidDirectoryAction(selection));
    expect(ref.read(selectedSendingFilesProvider).map((file) => file.name), ['note.txt', 'Folder/note.txt']);
  });

  test('Android folder selection rejects invalid or conflicting paths atomically', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    await expectLater(
      ref
          .redux(selectedSendingFilesProvider)
          .dispatchAsync(
            AddAndroidDirectoryAction(android.PickDirectoryResult(directoryUri: 'content://provider/invalid', files: [])),
          ),
      throwsFormatException,
    );
    const folder = 'content://com.android.externalstorage.documents/tree/primary%3ADocuments';
    android.FileInfo item(String encoded, String name) => android.FileInfo(
      name: name,
      size: 1,
      uri: '$folder/document/primary%3ADocuments%2F$encoded',
      lastModified: null,
    );
    for (final files in [
      [item('safe.txt', 'safe.txt'), item('CON.txt', 'CON.txt')],
      [item('File.txt', 'File.txt'), item('file.txt', 'file.txt')],
      [item('Folder%2Fone.txt', 'one.txt'), item('folder%2Ftwo.txt', 'two.txt')],
      [android.FileInfo(name: 'outside.txt', size: 1, uri: 'content://unrelated/document/1', lastModified: null)],
    ]) {
      await expectLater(
        ref
            .redux(selectedSendingFilesProvider)
            .dispatchAsync(AddAndroidDirectoryAction(android.PickDirectoryResult(directoryUri: folder, files: files))),
        throwsFormatException,
      );
      expect(ref.read(selectedSendingFilesProvider), isEmpty);
    }
  });

  test('Android folder selection uses provider names for opaque document IDs', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    const folder = 'content://provider/tree/root-id';
    final files = [
      android.FileInfo(name: 'note.txt', size: 1, uri: '$folder/document/opaque-17', lastModified: null, relativePath: 'Projects/Plans/note.txt'),
      android.FileInfo(name: 'photo.jpg', size: 1, uri: '$folder/document/opaque-23', lastModified: null, relativePath: 'Projects/photo.jpg'),
    ];
    await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsync(AddAndroidDirectoryAction(android.PickDirectoryResult(directoryUri: folder, files: files)));
    expect(ref.read(selectedSendingFilesProvider).map((file) => file.name), ['Projects/Plans/note.txt', 'Projects/photo.jpg']);
  });

  test('Android folder selection resolves unknown sizes and preserves real empty files', () async {
    const channel = MethodChannel('org.localsend.localsend_app/localsend');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'beamContentSize');
      return 42;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    const folder = 'content://provider/tree/root';
    final files = [
      android.FileInfo(name: 'unknown.txt', size: -1, uri: '$folder/document/1', lastModified: null, relativePath: 'Root/unknown.txt'),
      android.FileInfo(name: 'empty.txt', size: 0, uri: '$folder/document/2', lastModified: null, relativePath: 'Root/empty.txt'),
    ];
    await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsync(AddAndroidDirectoryAction(android.PickDirectoryResult(directoryUri: folder, files: files)));
    expect(ref.read(selectedSendingFilesProvider).map((file) => file.size), [42, 0]);
  });

  test('Android folder selection remains unchanged if an unknown file cannot be read', () async {
    const channel = MethodChannel('org.localsend.localsend_app/localsend');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => throw PlatformException(code: 'PERMISSION_DENIED'));
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    const folder = 'content://provider/tree/root';
    final files = [
      android.FileInfo(name: 'first.txt', size: 1, uri: '$folder/document/1', lastModified: null, relativePath: 'Root/first.txt'),
      android.FileInfo(name: 'missing.txt', size: -1, uri: '$folder/document/2', lastModified: null, relativePath: 'Root/missing.txt'),
    ];
    await expectLater(
      ref
          .redux(selectedSendingFilesProvider)
          .dispatchAsync(AddAndroidDirectoryAction(android.PickDirectoryResult(directoryUri: folder, files: files))),
      throwsA(isA<PlatformException>()),
    );
    expect(ref.read(selectedSendingFilesProvider), isEmpty);
  });

  test('Android multi-file selection retains readable items when one provider item fails', () async {
    const channel = MethodChannel('org.localsend.localsend_app/localsend');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickFiles');
      return [
        {'name': 'good.txt', 'size': 2, 'uri': 'content://provider/good', 'lastModified': null, 'isAvailable': true},
        {'name': '', 'size': -1, 'uri': 'content://provider/missing', 'lastModified': null, 'isAvailable': false},
      ];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final files = (await android.pickFilesAndroid())!;
    final failures = await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsyncTakeResult(
          AddFilesBestEffortAction(files: files, converter: CrossFileConverters.convertFileInfo, onError: (_, _) {}),
        );
    expect(failures, 1);
    expect(ref.read(selectedSendingFilesProvider).single.name, 'good.txt');
  });

  test('a staged Android document remains in the basket after restart', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final root = await Directory.systemTemp.createTemp('beam-android-document-');
    addTearDown(() => root.delete(recursive: true));
    final staged = await File(p.join(root.path, 'beam-staged')).writeAsString('document');
    const channel = MethodChannel('org.localsend.localsend_app/localsend');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickFiles');
      return [
        {'name': 'document.txt', 'size': 8, 'uri': staged.path, 'lastModified': null, 'isAvailable': true},
      ];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    RefenaContainer createContainer() => RefenaContainer(
      observers: [SelectionPersistenceObserver()],
      overrides: [selectionPreferencesProvider.overrideWithValue(preferences)],
    );
    final first = createContainer();
    addTearDown(first.disposeContainer);
    await first
        .redux(selectedSendingFilesProvider)
        .dispatchAsync(
          AddFilesAction(files: (await android.pickFilesAndroid())!, converter: CrossFileConverters.convertFileInfo),
        );
    await Future<void>.delayed(Duration.zero);
    final restored = createContainer();
    addTearDown(restored.disposeContainer);
    final item = restored.read(selectedSendingFilesProvider).single;
    expect(item.name, 'document.txt');
    expect(item.size, 8);
    expect(await File(item.path!).readAsString(), 'document');
  });

  test('Android folder selection rejects unsafe provider paths without changing the basket', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    const folder = 'content://provider/tree/root-id';
    for (final relativePath in ['Projects/../note.txt', 'Projects/wrong.txt', 'Projects/CON.txt']) {
      final item = android.FileInfo(name: 'note.txt', size: 1, uri: '$folder/document/id', lastModified: null, relativePath: relativePath);
      await expectLater(
        ref
            .redux(selectedSendingFilesProvider)
            .dispatchAsync(AddAndroidDirectoryAction(android.PickDirectoryResult(directoryUri: folder, files: [item]))),
        throwsFormatException,
      );
      expect(ref.read(selectedSendingFilesProvider), isEmpty);
    }
  });

  test('a failed shared item does not discard other imported items', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final errors = <Object>[];
    final failures = await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsyncTakeResult(
          AddFilesBestEffortAction<int>(
            files: [1, 2, 3],
            converter: (value) async {
              if (value == 2) throw const FileSystemException('Unavailable');
              return CrossFile(
                name: '$value.txt',
                fileType: FileType.text,
                size: 1,
                thumbnail: null,
                asset: null,
                path: '/$value.txt',
                bytes: null,
                lastModified: null,
                lastAccessed: null,
              );
            },
            onError: (error, _) => errors.add(error),
          ),
        );
    expect(failures, 1);
    expect(errors, hasLength(1));
    expect(ref.read(selectedSendingFilesProvider).map((file) => file.name), ['1.txt', '3.txt']);
  });

  test('share handoff arguments keep readable items and report failures', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final errors = <Object>[];
    final payload = jsonEncode({
      'attachments': [
        {'path': '/one.txt', 'type': 3},
        {'path': '/missing.txt', 'type': 3},
        {'path': '/two.txt', 'type': 3},
      ],
    });
    final added = await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsyncTakeResult(
          LoadSelectionFromArgsAction(
            ['--share', payload],
            onShareError: (error, _) => errors.add(error),
            sharedAttachmentConverter: (attachment) async {
              if (attachment.path == '/missing.txt') throw const FileSystemException('Unavailable');
              return CrossFile(
                name: attachment.path,
                fileType: FileType.text,
                size: 1,
                thumbnail: null,
                asset: null,
                path: attachment.path,
                bytes: null,
                lastModified: null,
                lastAccessed: null,
              );
            },
          ),
        );
    expect(added, isTrue);
    expect(errors, hasLength(1));
    expect(ref.read(selectedSendingFilesProvider).map((file) => file.name), ['/one.txt', '/two.txt']);
  });

  test('malformed share arguments report an error and preserve later text', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final errors = <Object>[];
    final added = await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsyncTakeResult(
          LoadSelectionFromArgsAction(['--share', '{invalid', '--text', 'hello'], onShareError: (error, _) => errors.add(error)),
        );
    expect(added, isTrue);
    expect(errors, hasLength(1));
    expect(ref.read(selectedSendingFilesProvider).single.bytes, 'hello'.codeUnits);
  });

  test('unavailable launch files report an error while later text is retained', () async {
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final missing = '${Directory.systemTemp.path}/beam-missing-${DateTime.now().microsecondsSinceEpoch}';
    final errors = <Object>[];
    final added = await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsyncTakeResult(
          LoadSelectionFromArgsAction([missing, '--text', 'hello'], onShareError: (error, _) => errors.add(error)),
        );
    expect(added, isTrue);
    expect(errors.single, isA<FileSystemException>());
    expect(ref.read(selectedSendingFilesProvider).single.bytes, 'hello'.codeUnits);
  });

  test('a launch file that becomes unreadable does not discard later items', () async {
    final directory = await Directory.systemTemp.createTemp('beam-launch-race-');
    addTearDown(() => directory.delete(recursive: true));
    final file = await File(p.join(directory.path, 'gone.txt')).create();
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final errors = <Object>[];
    final added = await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsyncTakeResult(
          LoadSelectionFromArgsAction(
            [file.path, '--text', 'still here'],
            fileConverter: (_) async => throw const FileSystemException('File disappeared'),
            onShareError: (error, _) => errors.add(error),
          ),
        );
    expect(added, isTrue);
    expect(errors, hasLength(1));
    expect(ref.read(selectedSendingFilesProvider).single.bytes, 'still here'.codeUnits);
  });

  test('folder selections retain nested paths and do not add the same files twice', () async {
    final root = await Directory.systemTemp.createTemp('beam-folder-test-');
    addTearDown(() async => root.delete(recursive: true));
    final selected = await Directory('${root.path}/selected').create();
    final nested = await Directory('${selected.path}/nested').create();
    final empty = await Directory('${selected.path}/empty').create();
    await File('${selected.path}/one.txt').writeAsString('one');
    await File('${nested.path}/two.txt').writeAsString('two');
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final emptyFolders = <String>[];
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddDirectoryAction(selected.path, onEmptyFolder: emptyFolders.add));
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddDirectoryAction(selected.path));
    expect(ref.read(selectedSendingFilesProvider).map((item) => item.name).toSet(), {'selected/one.txt', 'selected/nested/two.txt'});
    expect(ref.read(selectedSendingFilesProvider), hasLength(2));
    expect(emptyFolders, [p.normalize(p.absolute(empty.path))]);
  });

  test('a selected local file remains present under its folder path', () async {
    final root = await Directory.systemTemp.createTemp('beam-folder-overlap-');
    addTearDown(() => root.delete(recursive: true));
    final folder = await Directory(p.join(root.path, 'folder')).create();
    final file = await File(p.join(folder.path, 'note.txt')).writeAsString('x');
    final ref = RefenaContainer();
    addTearDown(ref.disposeContainer);
    final single = CrossFile(
      name: 'note.txt',
      fileType: FileType.text,
      size: 1,
      thumbnail: null,
      asset: null,
      path: file.path,
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [single], converter: Future.value));
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddDirectoryAction(folder.path));
    await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddDirectoryAction(folder.path));
    expect(ref.read(selectedSendingFilesProvider).map((item) => item.name), ['note.txt', 'folder/note.txt']);
  });

  test(
    'folder selection does not follow links outside the selected folder',
    () async {
      final root = await Directory.systemTemp.createTemp('beam-folder-test-');
      addTearDown(() async => root.delete(recursive: true));
      final selected = await Directory('${root.path}/selected').create();
      final outside = await Directory('${root.path}/outside').create();
      await File('${selected.path}/inside.txt').writeAsString('inside');
      await File('${outside.path}/outside.txt').writeAsString('outside');
      await Link('${selected.path}/link').create(outside.path);
      final ref = RefenaContainer();
      addTearDown(ref.disposeContainer);
      final skipped = <String>[];
      await ref.redux(selectedSendingFilesProvider).dispatchAsync(AddDirectoryAction(selected.path, onSkippedLink: skipped.add));
      expect(ref.read(selectedSendingFilesProvider).map((item) => item.name), ['selected/inside.txt']);
      expect(skipped, ['${selected.path}/link']);
    },
    skip: Platform.isWindows ? 'Creating symbolic links requires Windows developer privileges' : false,
  );
}
