import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/rust/frb_generated.dart';
import 'package:localsend_isolates/src/task/server/file_saver.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.localsend.localsend_app/localsend');

  late List<MethodCall> calls;
  late bool failPrepare;

  setUpAll(() {
    RustLib.initMock(api: _MockRustLibApi());
  });

  setUp(() {
    calls = [];
    failPrepare = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'prepareSafParent':
          final args = call.arguments as Map<Object?, Object?>;
          final relative = args['relativeDirectory'] as String;
          if (failPrepare) {
            throw PlatformException(code: 'PERMISSION_DENIED', message: 'Read-only folder');
          }
          // Simulate a provider whose child document IDs are opaque strings.
          return 'content://provider/tree/root/document/doc-${relative.hashCode}';
        case 'createFile':
          return {'uri': 'content://provider/document/opaque-file-1', 'fd': 1234};
        case 'openFileForWriting':
          return 1235;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test('resolves SAF subfolders through provider child IDs and saves via fd', () async {
    final target = await prepareFileSaveTarget(
      destinationDirectory: 'content://provider/tree/root',
      cacheDirectory: '/cache',
      fileName: 'Photos/Trips/pic.jpg',
      saveToGallery: false,
      createdDirectories: {},
      reservedPaths: {},
      androidSdkInt: 34,
    );

    final prepare = calls.where((c) => c.method == 'prepareSafParent').single;
    expect(prepare.arguments, {'parentUri': 'content://provider/tree/root', 'relativeDirectory': 'Photos/Trips'});
    final create = calls.where((c) => c.method == 'createFile').single;
    expect((create.arguments as Map)['fileName'], 'pic.jpg');
    expect((create.arguments as Map)['parentUri'], startsWith('content://provider/tree/root/document/doc-'));
    expect(target.fileDescriptor, 1234);
    expect(target.path, isNull);
    expect(target.displayPath, 'content://provider/document/opaque-file-1');
  });

  test('propagates SAF preparation errors instead of writing into root', () async {
    failPrepare = true;
    await expectLater(
      prepareFileSaveTarget(
        destinationDirectory: 'content://provider/tree/root',
        cacheDirectory: '/cache',
        fileName: 'Folder/photo.jpg',
        saveToGallery: false,
        createdDirectories: {},
        reservedPaths: {},
        androidSdkInt: 34,
      ),
      throwsA(isA<PlatformException>()),
    );
    expect(calls.where((c) => c.method == 'createFile'), isEmpty);
  });

  test('rejects escaping names before any SAF call is made', () async {
    await expectLater(
      prepareFileSaveTarget(
        destinationDirectory: 'content://provider/tree/root',
        cacheDirectory: '/cache',
        fileName: '../escape.jpg',
        saveToGallery: false,
        createdDirectories: {},
        reservedPaths: {},
        androidSdkInt: 34,
      ),
      throwsA('Path traversal detected'),
    );
    expect(calls, isEmpty);
  });
}

class _MockRustLibApi implements RustLibApi {
  @override
  String crateApiFilenameSanitizeFileName({required String name}) => name.replaceAll(RegExp(r'[\x00-\x1f/]'), '_');

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('Not mocked: ${invocation.memberName}');
}
