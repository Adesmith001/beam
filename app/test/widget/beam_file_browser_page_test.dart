import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/beam_folder_selection.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/beam_file_browser_page.dart';
import 'package:localsend_isolates/model/file_type.dart';

class _OpaqueSource implements BeamFileSource {
  bool folderAvailable = true;

  static const folder = BeamFileEntry(id: 'directory:123', name: 'Project', isDirectory: true);
  static const file = BeamFileEntry(id: 'file:456', name: 'Notes.txt', isDirectory: false, size: 3);

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async => switch (directoryId) {
    null => [if (folderAvailable) folder else const BeamFileEntry(id: 'directory:123', name: 'Project', isDirectory: true, isAvailable: false)],
    'directory:123' => [file],
    _ => throw StateError('Unknown directory'),
  };

  @override
  Stream<List<int>> openRead(BeamFileEntry entry) => Stream.value([1, 2, 3]);

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) async {
    expect(entry.id, file.id);
    return CrossFile(
      name: entry.name,
      fileType: FileType.other,
      size: entry.size!,
      thumbnail: null,
      asset: null,
      path: 'content://provider/documents/456',
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
  }
}

class _MixedFolderSource extends _OpaqueSource {
  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async => switch (directoryId) {
    'directory:123' => [_OpaqueSource.file, const BeamFileEntry(id: 'empty', name: 'Empty', isDirectory: true)],
    'empty' => [],
    _ => super.list(directoryId: directoryId),
  };
}

class _DisposableFolderSource extends _MixedFolderSource implements BeamPreparedFileCleanup {
  final discarded = <String?>[];

  @override
  Future<void> discardPreparedFile(CrossFile file) async => discarded.add(file.path);
}

void main() {
  test('folder components are valid on common destination filesystems', () {
    for (final name in ['CON', 'nul.txt', 'COM9.log', 'trail.', 'trail ', 'a/b', 'a\\b', 'a\u0085b', 'x' * 256]) {
      expect(isTransferableFolderComponent(name), isFalse, reason: name);
    }
    for (final name in ['console.txt', 'com10', 'holiday photo.jpg', '文件.txt']) {
      expect(isTransferableFolderComponent(name), isTrue, reason: name);
    }
  });

  test('Beam transfer paths reject duplicates, file-folder collisions and invalid components', () {
    expect(validBeamTransferPaths(['Folder/one.txt', 'Folder/two.txt', 'other.txt']), isTrue);
    expect(validBeamTransferPaths(['Photo.jpg', 'photo.jpg']), isFalse);
    expect(validBeamTransferPaths(['Folder', 'folder/file.txt']), isFalse);
    expect(validBeamTransferPaths(['Folder/../file.txt']), isFalse);
    expect(validBeamTransferPaths(const []), isFalse);
  });

  test('preparing a folder preserves the relative name and provider URI', () async {
    final source = _OpaqueSource();
    final folder = (await source.list()).single;
    final file = (await prepareBeamFolder(source, folder)).single;
    expect(file.name, 'Project/Notes.txt');
    expect(file.path, 'content://provider/documents/456');
  });

  test('a mixed folder keeps files and reports empty folders', () async {
    final source = _MixedFolderSource();
    final skipped = <String>[];
    final files = await prepareBeamFolder(source, _OpaqueSource.folder, onEmptyFolder: skipped.add);
    expect(files.single.name, 'Project/Notes.txt');
    expect(skipped, ['Project/Empty']);
    await expectLater(prepareBeamFolder(source, _OpaqueSource.folder), throwsFormatException);
  });

  test('failed folder preparation discards staged files, while successful preparation keeps them', () async {
    final source = _DisposableFolderSource();
    await expectLater(prepareBeamFolder(source, _OpaqueSource.folder), throwsFormatException);
    expect(source.discarded, ['content://provider/documents/456']);
    source.discarded.clear();
    final prepared = await prepareBeamFolder(source, _OpaqueSource.folder, onEmptyFolder: (_) {});
    expect(prepared, hasLength(1));
    expect(source.discarded, isEmpty);
  });

  testWidgets('selects a file inside an opaque provider folder', (tester) async {
    CrossFile? selection;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                selection = await Navigator.of(
                  context,
                ).push<CrossFile>(MaterialPageRoute(builder: (_) => BeamFileBrowserPage(source: _OpaqueSource())));
              },
              child: const Text('Browse'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Browse'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Project'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes.txt'));
    await tester.pumpAndSettle();

    expect(find.text('Browse'), findsOneWidget);
    expect(selection?.name, 'Notes.txt');
    expect(selection?.path, 'content://provider/documents/456');
  });

  testWidgets('a revoked folder can be reconnected and opened', (tester) async {
    final source = _OpaqueSource()..folderAvailable = false;
    String? reconnected;
    await tester.pumpWidget(
      MaterialApp(
        home: BeamFileBrowserPage(
          source: source,
          onAuthorizeFolder: (folder) async {
            reconnected = folder?.id;
            source.folderAvailable = true;
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();
    await tester.tap(find.text('Project'));
    await tester.pumpAndSettle();
    expect(reconnected, 'directory:123');

    await tester.tap(find.text('Project'));
    await tester.pumpAndSettle();
    expect(find.text('Notes.txt'), findsOneWidget);
  });
}
