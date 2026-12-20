import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/android_beam_file_source.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android;
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:path/path.dart' as path;
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.localsend.localsend_app/localsend');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const tree = 'content://com.example/tree/folder';
  const document = '$tree/document/file';

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('individually picked files resolve an unknown size and retain a known empty size', () async {
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'beamContentSize');
      calls++;
      return 37;
    });
    final unknown = android.FileInfo(name: 'unknown.txt', size: -1, uri: document, lastModified: null);
    final empty = android.FileInfo(name: 'empty.txt', size: 0, uri: document, lastModified: null);
    expect((await CrossFileConverters.convertFileInfo(unknown)).size, 37);
    expect((await CrossFileConverters.convertFileInfo(empty)).size, 0);
    expect(calls, 1);
  });

  test('folder picker passes nested empty folder information through the platform channel', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickDirectory');
      return {
        'directoryUri': tree,
        'files': [
          {'name': 'test.txt', 'size': 4, 'uri': document, 'lastModified': null, 'relativePath': 'Folder/test.txt'},
        ],
        'hasEmptyFolders': true,
      };
    });

    final result = (await android.pickDirectoryAndroid())!;
    expect(result.hasEmptyFolders, isTrue);
    expect(result.files.single.uri, document);
    expect(result.files.single.relativePath, 'Folder/test.txt');
    expect(result.copyWith(hasEmptyFolders: false).hasEmptyFolders, isFalse);
  });

  test('a granted folder browses its children and prepares a content URI for streaming', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'pickBeamFolder':
          return tree;
        case 'listBeamDocuments':
          expect(call.arguments, {'directoryId': tree});
          return [
            {'id': document, 'name': 'test.txt', 'isDirectory': false, 'size': 4},
          ];
        case 'beamContentSize':
          expect(call.arguments, {'uri': document});
          return 4;
        default:
          fail('Unexpected channel method ${call.method}');
      }
    });

    final source = (await pickAndroidBeamFolder())!;
    final entry = (await source.list()).single;
    final file = await source.prepareSend(entry);
    expect(file.path, document);
    expect(file.name, 'test.txt');
    expect(file.size, 4);
    expect(file.bytes, isNull);
  });

  test('the media source returns partial permission and preserves a later denial', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.arguments, {'kind': 'photos'});
      switch (call.method) {
        case 'requestBeamMediaAccess':
          return 'partial';
        case 'listBeamMedia':
          throw PlatformException(code: 'PERMISSION_DENIED');
        default:
          fail('Unexpected channel method ${call.method}');
      }
    });

    expect(await requestAndroidBeamMediaAccess(AndroidBeamMediaKind.photos), AndroidBeamMediaAccess.partial);
    await expectLater(
      androidBeamMedia(AndroidBeamMediaKind.photos).list(),
      throwsA(isA<PlatformException>().having((error) => error.code, 'code', 'PERMISSION_DENIED')),
    );
  });

  test('cancelling the photo picker leaves the selection empty', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickBeamVisualMedia');
      return null;
    });

    final selection = await pickAndroidBeamVisualMedia();
    expect(selection.files, isEmpty);
    expect(selection.failures, 0);
  });

  test('photo picker keeps persistent URIs and durable temporary-grant copies', () async {
    final support = await Directory.systemTemp.createTemp('beam-android-picker-');
    addTearDown(() => support.delete(recursive: true));
    final root = await Directory('${support.path}/beam-android-staging').create();
    final staged = await File('${root.path}/beam-00000000-0000-0000-0000-000000000001').writeAsBytes([4, 5, 6, 7]);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'beamStagingRoot') return root.path;
      if (call.method == 'beamContentSize') return 3;
      expect(call.method, 'pickBeamVisualMedia');
      return [
        {'id': 'content://provider/one', 'name': 'one.jpg', 'isDirectory': false, 'size': 3},
        {'id': 'content://provider/two', 'name': 'two.jpg', 'isDirectory': false, 'stagedPath': staged.path},
        {'error': 'unavailable'},
      ];
    });

    final selection = await pickAndroidBeamVisualMedia();
    expect(selection.files.map((file) => file.path), ['content://provider/one', path.normalize(staged.path)]);
    expect(selection.files.map((file) => file.size), [3, 4]);
    expect(selection.failures, 1);
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    RefenaContainer container() => RefenaContainer(
      observers: [SelectionPersistenceObserver()],
      overrides: [selectionPreferencesProvider.overrideWithValue(preferences)],
    );
    final first = container();
    addTearDown(first.disposeContainer);
    await first.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: selection.files, converter: Future.value));
    await Future<void>.delayed(Duration.zero);
    final restored = container();
    addTearDown(restored.disposeContainer);
    expect(restored.read(selectedSendingFilesProvider).map((file) => file.path), ['content://provider/one', path.normalize(staged.path)]);
    await discardAndroidPickerStagedFiles(selection.files);
    expect(await staged.exists(), isFalse);
  });

  test('photo picker refuses a staged path outside its private directory', () async {
    final support = await Directory.systemTemp.createTemp('beam-android-picker-');
    addTearDown(() => support.delete(recursive: true));
    final root = await Directory('${support.path}/beam-android-staging').create();
    final outside = await File('${support.path}/beam-00000000-0000-0000-0000-000000000001').writeAsString('keep');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'beamStagingRoot') return root.path;
      return [
        {'id': 'content://provider/item', 'name': 'item.jpg', 'isDirectory': false, 'stagedPath': outside.path},
      ];
    });
    final selection = await pickAndroidBeamVisualMedia();
    expect(selection.files, isEmpty);
    expect(selection.failures, 1);
    expect(await outside.readAsString(), 'keep');
  });

  test('loads thumbnail bytes for an available MediaStore photo and video', () async {
    final bytes = Uint8List.fromList([10, 20, 30]);
    final sources = [
      (AndroidBeamMediaKind.photos, 'content://media/external_primary/images/media/10'),
      (AndroidBeamMediaKind.videos, 'content://media/1234-5678/video/media/20'),
    ];
    for (final (kind, uri) in sources) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'loadBeamMediaThumbnail');
        expect(call.arguments, {'kind': kind.name, 'uri': uri});
        return bytes;
      });
      final entry = BeamFileEntry(id: uri, name: 'media', isDirectory: false);
      expect(await loadAndroidBeamThumbnail(androidBeamMedia(kind), entry), bytes);
    }
  });

  test('ignores other sources, picker URIs, and unavailable MediaStore entries', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => fail('Unexpected call for an ineligible thumbnail'));
    const photo = BeamFileEntry(id: 'content://media/external_primary/images/media/10', name: 'photo', isDirectory: false);
    const picker = BeamFileEntry(id: 'content://media/picker/0/cloud/media/10', name: 'cloud photo', isDirectory: false);
    const unavailable = BeamFileEntry(id: 'content://media/external_primary/images/media/20', name: 'photo', isDirectory: false, isAvailable: false);
    final photos = androidBeamMedia(AndroidBeamMediaKind.photos);

    expect(await loadAndroidBeamThumbnail(androidBeamDocuments, photo), isNull);
    expect(await loadAndroidBeamThumbnail(androidBeamMedia(AndroidBeamMediaKind.audio), photo), isNull);
    expect(await loadAndroidBeamThumbnail(photos, picker), isNull);
    expect(await loadAndroidBeamThumbnail(photos, unavailable), isNull);
  });

  test('a thumbnail becomes unavailable after MediaStore access is revoked', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => throw PlatformException(code: 'PERMISSION_DENIED'));
    const photo = BeamFileEntry(id: 'content://media/external_primary/images/media/10', name: 'photo', isDirectory: false);

    expect(await loadAndroidBeamThumbnail(androidBeamMedia(AndroidBeamMediaKind.photos), photo), isNull);
  });
}
