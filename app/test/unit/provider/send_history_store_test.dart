import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/model/state/send/sending_file.dart';
import 'package:localsend_app/provider/network/send_history_store.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('sanitizeErrorMessage', () {
    test('returns null for missing or blank messages', () {
      expect(sanitizeErrorMessage(null, const []), isNull);
      expect(sanitizeErrorMessage('', const []), isNull);
      expect(sanitizeErrorMessage('   ', const []), isNull);
    });

    test('replaces known source paths and content URIs', () {
      final clean = sanitizeErrorMessage(
        'Could not write /home/user/Beam/notes.txt via content://com.android.externalstorage.documents/tree/primary%3ABeam',
        const ['/home/user/Beam/notes.txt'],
      );
      expect(clean, isNot(contains('/home/user/Beam/notes.txt')));
      expect(clean, isNot(contains('content://')));
      expect(clean, contains('<file>'));
      expect(clean, contains('<uri>'));
    });

    test('caps the message at 300 characters', () {
      final clean = sanitizeErrorMessage('x' * 500, const []);
      expect(clean, hasLength(300));
    });
  });

  test('SendHistoryEntry.fromJson re-sanitizes messages read from storage', () {
    final entry = SendHistoryEntry.fromJson({
      'id': 'session-1',
      'peer': 'Phone',
      'status': SessionStatus.finishedWithErrors.name,
      'fileCount': 2,
      'totalBytes': 10,
      'finishedAt': 1,
      'errorMessage': 'Failed for /secret/path/a.txt and content://media/external/file/3',
    });
    expect(entry.errorMessage, isNot(contains('/secret/path/a.txt')));
    expect(entry.errorMessage, isNot(contains('content://')));
  });

  test('SendHistoryEntry.toJson omits a null error message', () {
    const entry = SendHistoryEntry(
      id: 'session-2',
      peer: 'Laptop',
      status: SessionStatus.finished,
      fileCount: 1,
      totalBytes: 5,
      finishedAt: 2,
    );
    expect(entry.toJson().containsKey('errorMessage'), isFalse);
  });

  test('fromSession strips source paths from the failure summary', () {
    const sourcePath = '/Users/demo/Downloads/report.pdf';
    final session = SendSessionState(
      sessionId: 'session-3',
      remoteSessionId: null,
      background: false,
      status: SessionStatus.finishedWithErrors,
      target: Device.empty,
      files: {
        'f1': SendingFile(
          file: const FileDto(id: 'f1', fileName: 'report.pdf', size: 100, fileType: FileType.other, hash: null, preview: null, metadata: null),
          token: 'secret-token',
          thumbnail: null,
          asset: null,
          path: sourcePath,
          bytes: null,
          errorMessage: 'Connection lost while sending $sourcePath',
        ),
      },
      hashedFileCount: 1,
      startTime: 0,
      endTime: 1,
      sendingTasks: null,
      errorMessage: null,
    );

    final entry = SendHistoryEntry.fromSession(session, SessionStatus.finishedWithErrors);
    expect(entry.fileCount, 1);
    expect(entry.totalBytes, 100);
    expect(entry.errorMessage, isNotNull);
    expect(entry.errorMessage, isNot(contains(sourcePath)));
    expect(entry.errorMessage, isNot(contains('secret-token')));
    expect(entry.toJson()['errorMessage'], entry.errorMessage);
  });

  test('SendHistoryStore records entries, replaces duplicates and caps the list', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final store = SendHistoryStore(preferences);

    for (var i = 0; i < SendHistoryStore.maxEntries + 5; i++) {
      await store.record(
        SendHistoryEntry(
          id: 'id-$i',
          peer: 'Peer $i',
          status: SessionStatus.finished,
          fileCount: 1,
          totalBytes: i,
          finishedAt: i,
        ),
      );
    }

    var entries = store.read();
    expect(entries, hasLength(SendHistoryStore.maxEntries));
    // Newest first; the oldest five entries were dropped.
    expect(entries.first.id, 'id-${SendHistoryStore.maxEntries + 4}');
    expect(entries.last.id, 'id-5');

    await store.record(
      const SendHistoryEntry(
        id: 'id-7',
        peer: 'Peer 7 updated',
        status: SessionStatus.canceledBySender,
        fileCount: 3,
        totalBytes: 42,
        finishedAt: 99,
      ),
    );
    entries = store.read();
    expect(entries, hasLength(SendHistoryStore.maxEntries));
    expect(entries.where((e) => e.id == 'id-7'), hasLength(1));
    expect(entries.first.peer, 'Peer 7 updated');
    expect(entries.first.status, SessionStatus.canceledBySender);
  });
}
