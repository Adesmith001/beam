import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/util/native/android_beam_file_source.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android;
import 'package:localsend_app/util/native/cross_file_converters.dart';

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

    expect(await pickAndroidBeamVisualMedia(), isEmpty);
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
