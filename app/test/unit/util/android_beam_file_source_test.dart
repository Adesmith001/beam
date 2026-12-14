import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/android_beam_file_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.localsend.localsend_app/localsend');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const tree = 'content://com.example/tree/folder';
  const document = '$tree/document/file';

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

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
}
