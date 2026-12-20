import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/send_mode.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/model/state/send/sending_file.dart';
import 'package:localsend_app/model/state/settings_state.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/file_transfer_provider.dart';
import 'package:localsend_app/provider/http_provider.dart';
import 'package:localsend_app/provider/network/send_history_store.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/send_recovery_store.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/cancel.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' show RsHashFileEvent;
import 'package:localsend_isolates/rust/api/http.dart';
import 'package:localsend_isolates/rust/api/model.dart' show PrepareUploadRequestDto, PrepareUploadResponseDto, ProtocolType;
import 'package:localsend_isolates/rust/frb_generated.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:test/test.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import '../../mocks.mocks.dart';

class _SyncState extends Fake implements SyncState {}

class _Settings extends Fake implements SettingsState {
  @override
  bool get createChecksums => false;

  @override
  SendMode get sendMode => SendMode.multiple;
}

class _TestSettingsService extends SettingsService {
  _TestSettingsService(super.persistence);

  @override
  SettingsState init() => _Settings();
}

class _SeededSendNotifier extends SendNotifier {
  void seed(SendSessionState session) => state = {session.sessionId: session};
}

class _CancellationToken extends Fake implements RsCancellationToken {
  @override
  void cancel() {}
}

class _RustLibApi extends Fake implements RustLibApi {
  @override
  RsCancellationToken crateApiCancelCreateCancellationToken() => _CancellationToken();

  @override
  Stream<RsHashFileEvent> crateApiCryptoHashFile({String? path, int? fileDescriptor, Uint8List? bytes, required RsCancellationToken cancelToken}) =>
      Stream.value(RsHashFileEvent.done(hash: sha256.convert(bytes!).toString()));
}

/// A client whose prepare-upload request is answered by the test.
class _HttpClient extends Fake implements RsHttpClient {
  final bool beamSupported;

  _HttpClient({this.beamSupported = false});

  final prepareUploadResponse = Completer<PrepareUploadResult>();
  final prepareUploadCalled = Completer<void>();
  final canceledSessions = <String>[];
  int prepareCalls = 0;
  int busyResponses = 0;
  PrepareUploadRequestDto? payload;
  String? beamTransferId;

  @override
  Future<bool> supportsBeamManifest({required String ip, required int port}) async => beamSupported;

  @override
  void setBeamTransferId({required String transferId}) {
    beamTransferId = transferId;
  }

  @override
  Future<PrepareUploadResult> prepareUpload({
    required ProtocolType protocol,
    required String ip,
    required int port,
    required PrepareUploadRequestDto payload,
    String? publicKey,
    String? pin,
    required RsCancellationToken cancelToken,
  }) {
    this.payload = payload;
    prepareCalls++;
    if (!prepareUploadCalled.isCompleted) prepareUploadCalled.complete();
    if (busyResponses > 0) {
      busyResponses--;
      throw const RsHttpClientError.statusCode(status: 409, message: null);
    }
    return prepareUploadResponse.future;
  }

  @override
  Future<void> cancel({required ProtocolType protocol, required String ip, required int port, required String sessionId}) async {
    canceledSessions.add(sessionId);
  }
}

class _HttpClientCollection extends Fake implements HttpClientCollection {
  final RsHttpClient client;

  _HttpClientCollection(this.client);

  @override
  RsHttpClient pinnedTo(String fingerprint) => client;
}

void main() {
  setUpAll(() {
    RustLib.initMock(api: _RustLibApi());
  });

  test('a missing selected file fails before contacting the receiver', () async {
    final root = await Directory.systemTemp.createTemp('beam-missing-send-');
    addTearDown(() => root.delete(recursive: true));
    final client = _HttpClient();
    final ref = RefenaContainer(
      overrides: [
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
      ],
    );
    addTearDown(ref.disposeContainer);
    final file = CrossFile(
      name: 'missing.txt',
      fileType: FileType.text,
      size: 1,
      thumbnail: null,
      asset: null,
      path: '${root.path}/missing.txt',
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [file],
          background: true,
        );
    final session = ref.read(sendProvider).values.single;
    expect(client.prepareCalls, 0);
    expect(session.status, SessionStatus.finishedWithErrors);
    expect(session.errorMessage, contains('missing.txt'));
    expect(session.errorMessage, contains(t.beam.fileUnavailable));
    expect(ref.read(queuedSendProvider), isEmpty);
    ref.notifier(sendProvider).leaveWaitingScreen(session.sessionId);
    final retained = ref.read(sendProvider)[session.sessionId];
    expect(retained?.status, SessionStatus.finishedWithErrors);
    expect(retained?.background, isTrue);
    expect(canResumeSend(retained!), isTrue);
  });

  test('a file that changed size fails before contacting the receiver', () async {
    final root = await Directory.systemTemp.createTemp('beam-changed-send-');
    addTearDown(() => root.delete(recursive: true));
    final source = await File('${root.path}/changed.txt').writeAsString('changed');
    final client = _HttpClient();
    final ref = RefenaContainer(
      overrides: [
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
      ],
    );
    addTearDown(ref.disposeContainer);
    final file = CrossFile(
      name: 'changed.txt',
      fileType: FileType.text,
      size: 1,
      thumbnail: null,
      asset: null,
      path: source.path,
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [file],
          background: true,
        );
    final session = ref.read(sendProvider).values.single;
    expect(client.prepareCalls, 0);
    expect(session.status, SessionStatus.finishedWithErrors);
    expect(session.errorMessage, contains(t.beam.fileUnavailable));
  });

  test('leaving a failed accepted session releases the peer and keeps the failure outcome', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final client = _HttpClient();
    final notifier = _SeededSendNotifier();
    final ref = RefenaContainer(
      overrides: [
        sendProvider.overrideWithNotifier((_) => notifier),
        sendRecoveryPreferencesProvider.overrideWithValue(preferences),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
      ],
    );
    addTearDown(ref.disposeContainer);
    ref.notifier(sendProvider);
    notifier.seed(
      SendSessionState(
        sessionId: 'local',
        remoteSessionId: 'remote',
        background: false,
        status: SessionStatus.finishedWithErrors,
        target: _createDevice(fingerprint: 'target'),
        files: {
          'file': SendingFile(
            file: const FileDto(id: 'file', fileName: 'note.txt', size: 1, fileType: FileType.text, hash: null, preview: null, metadata: null),
            token: 'token',
            thumbnail: null,
            asset: null,
            path: null,
            bytes: const [97],
            errorMessage: null,
          ),
        },
        hashedFileCount: 1,
        startTime: null,
        endTime: null,
        sendingTasks: const [],
        errorMessage: 'Transfer failed',
      ),
    );
    notifier.leaveWaitingScreen('local');
    await Future<void>.delayed(Duration.zero);
    expect(ref.read(sendProvider), isEmpty);
    expect(ref.read(sendHistoryProvider).single.status, SessionStatus.finishedWithErrors);
    expect(client.canceledSessions, ['remote']);
  });

  test('conflicting Beam paths fail before a transfer request is sent', () async {
    final client = _HttpClient(beamSupported: true);
    final ref = RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(MockPersistenceService()),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
      ],
    );
    addTearDown(ref.disposeContainer);
    CrossFile file(String name) => CrossFile(
      name: name,
      fileType: FileType.text,
      size: 1,
      thumbnail: null,
      asset: null,
      path: null,
      bytes: const [97],
      lastModified: null,
      lastAccessed: null,
    );

    await ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [file('Folder/file.txt'), file('folder/FILE.txt')],
          background: true,
        );
    expect(client.prepareCalls, 0);
    expect(ref.read(sendProvider).values.single.status, SessionStatus.finishedWithErrors);
    expect(ref.read(sendProvider).values.single.errorMessage, contains('conflicting names'));
  });

  test('standard LocalSend peers still receive selections with duplicate names', () async {
    final client = _HttpClient();
    final ref = RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(MockPersistenceService()),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {IsolateDiscoveryReportOutboundAction: null},
        ),
      ],
    );
    addTearDown(ref.disposeContainer);
    const file = CrossFile(
      name: 'duplicate.txt',
      fileType: FileType.text,
      size: 1,
      thumbnail: null,
      asset: null,
      path: null,
      bytes: [97],
      lastModified: null,
      lastAccessed: null,
    );
    final send = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [file, file],
          background: true,
        );
    await client.prepareUploadCalled.future;
    expect(client.payload!.files, hasLength(2));
    final sessionId = ref.read(sendProvider).keys.single;
    ref.notifier(sendProvider).cancelSession(sessionId);
    client.prepareUploadResponse.complete(
      const PrepareUploadResult(
        statusCode: 200,
        response: PrepareUploadResponseDto(sessionId: 'remote', files: {}),
      ),
    );
    await send;
  });

  test('Should cancel the remote session when the prepare-upload response arrives after a local cancel', () async {
    final client = _HttpClient();
    final ref = RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(MockPersistenceService()),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {
            IsolateDiscoveryReportOutboundAction: null,
          },
        ),
      ],
    );

    final session = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [
            const CrossFile(
              name: 'a.txt',
              fileType: FileType.text,
              size: 1,
              thumbnail: null,
              asset: null,
              path: null,
              bytes: [97],
              lastModified: null,
              lastAccessed: null,
            ),
          ],
          background: true,
        );

    await client.prepareUploadCalled.future;
    final sessionId = ref.read(sendProvider).keys.single;
    expect(client.beamTransferId, sessionId);

    ref.notifier(sendProvider).cancelSession(sessionId);
    // The receiver had already answered.
    client.prepareUploadResponse.complete(
      const PrepareUploadResult(
        statusCode: 200,
        response: PrepareUploadResponseDto(sessionId: 'remote-session', files: {'file-id': 'token'}),
      ),
    );
    await session;

    expect(ref.read(sendProvider), isEmpty);
    expect(ref.read(fileTransferProvider).getData(), isEmpty);
    expect(client.canceledSessions, ['remote-session']);
  });

  for (final text in ['Hello, 你好 👋', 'a' * 16384, 'a' * 105000, '中' * 6000]) {
    final bytes = utf8.encode(text);
    test('inline preview is bounded without losing ${bytes.length} bytes of text', () async {
      final client = _HttpClient();
      final ref = RefenaContainer(
        overrides: [
          settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
          httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
          deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
          parentIsolateProvider.overrideWithReducer(
            notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
            reducer: {IsolateDiscoveryReportOutboundAction: null},
          ),
        ],
      );
      addTearDown(ref.disposeContainer);
      final session = ref
          .notifier(sendProvider)
          .startSession(
            target: _createDevice(fingerprint: 'target'),
            files: [
              CrossFile(
                name: 'message.txt',
                fileType: FileType.text,
                size: bytes.length,
                thumbnail: null,
                asset: null,
                path: null,
                bytes: bytes,
                lastModified: null,
                lastAccessed: null,
              ),
            ],
            background: true,
          );
      await client.prepareUploadCalled.future;
      final sessionId = ref.read(sendProvider).keys.single;
      final sendingFile = ref.read(sendProvider)[sessionId]!.files.values.single;
      expect(client.payload!.files.values.single.preview, bytes.length <= 16384 ? text : isNull);
      expect(sendingFile.bytes, bytes);
      expect(sendingFile.file.size, bytes.length);

      ref.notifier(sendProvider).cancelSession(sessionId);
      client.prepareUploadResponse.complete(
        const PrepareUploadResult(
          statusCode: 200,
          response: PrepareUploadResponseDto(sessionId: 'remote', files: {}),
        ),
      );
      await session;
    });
  }

  test('recovered send retains its Beam and file IDs but discards remote tokens', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final store = SendRecoveryStore(preferences);
    final session = SendSessionState(
      sessionId: '74146a61-6d07-4381-ab53-bd5465b1d803',
      remoteSessionId: 'remote-old',
      background: true,
      status: SessionStatus.sending,
      target: _createDevice(fingerprint: 'target'),
      files: {
        'stable-file': SendingFile(
          file: const FileDto(
            id: 'stable-file',
            fileName: 'folder/report.txt',
            size: 7,
            fileType: FileType.text,
            hash: 'original-sha256',
            preview: null,
            metadata: null,
          ),
          token: 'remote-old-token',
          thumbnail: null,
          asset: null,
          path: 'content://example/document/1',
          bytes: null,
          errorMessage: null,
        ),
      },
      hashedFileCount: 1,
      startTime: null,
      endTime: null,
      sendingTasks: [],
      errorMessage: null,
    );
    await store.save({session.sessionId: session});
    expect(preferences.getStringList(SendRecoveryStore.key), isNotEmpty);
    final restored = store.restore().values.single;
    expect(restored.sessionId, session.sessionId);
    expect(restored.remoteSessionId, isNull);
    expect(restored.status, SessionStatus.finishedWithErrors);
    expect(restored.target.fingerprint, 'target');
    expect(restored.files.keys.single, 'stable-file');
    expect(restored.files.values.single.file.hash, 'original-sha256');
    expect(restored.files.values.single.token, isNull);

    await store.save({session.sessionId: session.copyWith(status: SessionStatus.paused)});
    final paused = store.restore().values.single;
    expect(paused.status, SessionStatus.paused);
    expect(canResumeSend(paused), isTrue);
    expect(paused.errorMessage, isNull);

    await store.save({session.sessionId: session.copyWith(status: SessionStatus.finishedWithErrors, errorMessage: 'Source unavailable')});
    final failed = store.restore().values.single;
    expect(failed.status, SessionStatus.finishedWithErrors);
    expect(failed.errorMessage, 'Source unavailable');
    expect(canResumeSend(failed), isTrue);
    await store.save({session.sessionId: session.copyWith(status: SessionStatus.finishedWithErrors, errorMessage: 'x' * 1500)});
    expect(store.restore().values.single.errorMessage, 'x' * 1000);

    for (final status in [SessionStatus.canceledBySender, SessionStatus.canceledByReceiver, SessionStatus.finished, SessionStatus.declined]) {
      await store.save({session.sessionId: session.copyWith(status: status)});
      expect(store.restore(), isEmpty, reason: '$status is terminal');
    }

    final asset = AssetEntity(id: 'library/photo:1', typeInt: 1, width: 1, height: 1);
    final assetSession = session.copyWith(
      files: {'stable-file': session.files.values.single.copyWith(asset: asset, path: null)},
    );
    await store.save({session.sessionId: assetSession});
    final saved = jsonDecode(preferences.getStringList(SendRecoveryStore.key)!.single) as Map<String, dynamic>;
    final savedFile = (saved['files'] as List).single as Map<String, dynamic>;
    expect(savedFile['assetId'], asset.id);
    expect(savedFile['path'], isNull);

    final assetRestored = store.restore().values.single;
    expect(SendRecoveryStore.assetIdFromPath(assetRestored.files.values.single.path), asset.id);
    await store.save({session.sessionId: assetRestored});
    expect(SendRecoveryStore.assetIdFromPath(store.restore().values.single.files.values.single.path), asset.id);
    final reopened = await SendRecoveryStore.reopenAssets(
      assetRestored.files,
      lookup: (id) async => (entity: asset, path: '/reopened/photo.jpg', size: 7),
    );
    expect(reopened.values.single.path, '/reopened/photo.jpg');
    expect(reopened.values.single.asset?.id, asset.id);
    await expectLater(
      SendRecoveryStore.reopenAssets(assetRestored.files, lookup: (id) async => (entity: asset, path: '/changed/photo.jpg', size: 8)),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(SendRecoveryStore.reopenAssets(assetRestored.files, lookup: (id) async => null), throwsA(isA<FileSystemException>()));
  });

  test('send history keeps terminal metadata without source paths or bytes', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final store = SendHistoryStore(preferences);
    final session = SendSessionState(
      sessionId: 'send-1',
      remoteSessionId: 'remote',
      background: true,
      status: SessionStatus.finished,
      target: _createDevice(fingerprint: 'target'),
      files: {
        'file': SendingFile(
          file: const FileDto(id: 'file', fileName: 'report.txt', size: 3, fileType: FileType.text, hash: null, preview: null, metadata: null),
          token: 'secret-token',
          thumbnail: null,
          asset: null,
          path: '/private/report.txt',
          bytes: const [1, 2, 3],
          errorMessage: null,
        ),
      },
      hashedFileCount: 1,
      startTime: null,
      endTime: null,
      sendingTasks: [],
      errorMessage: null,
    );
    await store.record(SendHistoryEntry.fromSession(session, SessionStatus.finished));
    await store.record(SendHistoryEntry.fromSession(session, SessionStatus.finishedWithErrors));
    final entries = store.read();
    expect(entries, hasLength(1));
    expect(entries.single.status, SessionStatus.finishedWithErrors);
    expect(entries.single.fileCount, 1);
    expect(entries.single.totalBytes, 3);
    final saved = preferences.getStringList(SendHistoryStore.key)!.single;
    expect(saved, isNot(contains('/private/report.txt')));
    expect(saved, isNot(contains('secret-token')));
    await SendRecoveryStore(preferences).save({session.sessionId: session.copyWith(status: SessionStatus.finishedWithErrors)});
    final ref = RefenaContainer(overrides: [sendRecoveryPreferencesProvider.overrideWithValue(preferences)]);
    addTearDown(ref.disposeContainer);
    ref.notifier(sendProvider).cancelSession(session.sessionId);
    expect(ref.read(sendHistoryProvider).single.status, SessionStatus.canceledBySender);
    expect(canResumeSend(session.copyWith(status: SessionStatus.paused)), isTrue);
    expect(canResumeSend(session.copyWith(status: SessionStatus.finishedWithErrors)), isFalse);
    expect(
      canResumeSend(
        session.copyWith(
          status: SessionStatus.paused,
          files: {'file': session.files['file']!.copyWith(path: null, bytes: null)},
        ),
      ),
      isFalse,
    );
  });

  test('queued send can be removed before it contacts a receiver', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final client = _HttpClient();
    final ref = RefenaContainer(
      overrides: [
        sendRecoveryPreferencesProvider.overrideWithValue(preferences),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {IsolateDiscoveryReportOutboundAction: null},
        ),
      ],
    );
    addTearDown(ref.disposeContainer);
    const file = CrossFile(
      name: 'message.txt',
      fileType: FileType.text,
      size: 1,
      thumbnail: null,
      asset: null,
      path: null,
      bytes: [97],
      lastModified: null,
      lastAccessed: null,
    );
    final first = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [file],
          background: true,
        );
    await client.prepareUploadCalled.future;
    final second = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [file],
          background: true,
        );
    final queued = ref.read(queuedSendProvider);
    expect(queued, hasLength(1));
    expect(client.prepareCalls, 1);
    await SendRecoveryStore(preferences).save(ref.read(sendProvider));
    final recovered = SendRecoveryStore(preferences).restore()[queued.single.id];
    expect(recovered?.files.values.single.bytes, [97]);
    expect(recovered?.status, SessionStatus.finishedWithErrors);
    ref.notifier(sendProvider).cancelQueuedSession(queued.single.id);
    expect(ref.read(queuedSendProvider), isEmpty);
    expect(ref.read(sendHistoryProvider).first.status, SessionStatus.canceledBySender);
    client.prepareUploadResponse.complete(
      const PrepareUploadResult(
        statusCode: 200,
        response: PrepareUploadResponseDto(sessionId: 'remote', files: {}),
      ),
    );
    await first;
    await second;
    await Future<void>.delayed(Duration.zero);
    final cancelled = SendHistoryStore(preferences).read().where((entry) => entry.id == queued.single.id).single;
    expect(cancelled.status, SessionStatus.canceledBySender);
    expect(client.prepareCalls, 1);
    expect(ref.read(sendProvider), isEmpty);
  });

  test('a busy recipient remains visible in send history', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final client = _HttpClient()..busyResponses = 1;
    final ref = RefenaContainer(
      overrides: [
        sendRecoveryPreferencesProvider.overrideWithValue(preferences),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {IsolateDiscoveryReportOutboundAction: null},
        ),
      ],
    );
    addTearDown(ref.disposeContainer);
    await ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: const [
            CrossFile(
              name: 'a.txt',
              fileType: FileType.text,
              size: 1,
              thumbnail: null,
              asset: null,
              path: null,
              bytes: [97],
              lastModified: null,
              lastAccessed: null,
            ),
          ],
          background: true,
        );
    expect(ref.read(sendHistoryProvider).single.status, SessionStatus.recipientBusy);
    final sessionId = ref.read(sendProvider).keys.single;
    ref.notifier(sendProvider).leaveWaitingScreen(sessionId);
    expect(ref.read(sendProvider), isEmpty);
    expect(ref.read(sendHistoryProvider).single.status, SessionStatus.recipientBusy);
    await Future<void>.delayed(Duration.zero);
    expect(SendHistoryStore(preferences).read().single.status, SessionStatus.recipientBusy);
  });

  test('queued send starts after the first send finishes', () async {
    final client = _HttpClient();
    final ref = RefenaContainer(
      overrides: [
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {IsolateDiscoveryReportOutboundAction: null},
        ),
      ],
    );
    addTearDown(ref.disposeContainer);
    const file = CrossFile(
      name: 'message.txt',
      fileType: FileType.text,
      size: 1,
      thumbnail: null,
      asset: null,
      path: null,
      bytes: [97],
      lastModified: null,
      lastAccessed: null,
    );
    final first = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [file],
          background: true,
        );
    await client.prepareUploadCalled.future;
    final second = ref
        .notifier(sendProvider)
        .startSession(
          target: _createDevice(fingerprint: 'target'),
          files: [file],
          background: true,
        );
    expect(ref.read(queuedSendProvider), hasLength(1));
    expect(client.prepareCalls, 1);
    client.prepareUploadResponse.complete(
      const PrepareUploadResult(
        statusCode: 200,
        response: PrepareUploadResponseDto(sessionId: 'remote', files: {}),
      ),
    );
    await first;
    await second;
    expect(client.prepareCalls, 2);
    expect(ref.read(queuedSendProvider), isEmpty);
  });

  test('retry refuses an unreadable previously verified source before contacting a standard peer', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    const sessionId = '74146a61-6d07-4381-ab53-bd5465b1d803';
    await SendRecoveryStore(preferences).save({
      sessionId: SendSessionState(
        sessionId: sessionId,
        remoteSessionId: null,
        background: true,
        status: SessionStatus.sending,
        target: _createDevice(fingerprint: 'target'),
        files: {
          'file': SendingFile(
            file: const FileDto(
              id: 'file',
              fileName: 'missing.txt',
              size: 1,
              fileType: FileType.text,
              hash: 'saved-hash',
              preview: null,
              metadata: null,
            ),
            token: null,
            thumbnail: null,
            asset: null,
            path: '/missing-source',
            bytes: null,
            errorMessage: null,
          ),
        },
        hashedFileCount: 1,
        startTime: null,
        endTime: null,
        sendingTasks: [],
        errorMessage: null,
      ),
    });
    final client = _HttpClient();
    final ref = RefenaContainer(
      overrides: [
        sendRecoveryPreferencesProvider.overrideWithValue(preferences),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {IsolateDiscoveryReportOutboundAction: null},
        ),
      ],
    );
    addTearDown(ref.disposeContainer);
    await ref.notifier(sendProvider).resumeSession(sessionId);
    expect(client.prepareCalls, 0);
    expect(ref.read(sendProvider)[sessionId]?.status, SessionStatus.finishedWithErrors);
    expect(ref.read(sendProvider)[sessionId]?.errorMessage, contains(t.beam.fileUnavailable));
  });

  test('retry rejects changed source contents before contacting the receiver', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    const sessionId = '74146a61-6d07-4381-ab53-bd5465b1d803';
    await SendRecoveryStore(preferences).save({
      sessionId: SendSessionState(
        sessionId: sessionId,
        remoteSessionId: null,
        background: true,
        status: SessionStatus.sending,
        target: _createDevice(fingerprint: 'target'),
        files: {
          'file': SendingFile(
            file: FileDto(
              id: 'file',
              fileName: 'a.txt',
              size: 1,
              fileType: FileType.text,
              hash: sha256.convert([97]).toString(),
              preview: null,
              metadata: null,
            ),
            token: null,
            thumbnail: null,
            asset: null,
            path: null,
            bytes: const [98],
            errorMessage: null,
          ),
        },
        hashedFileCount: 1,
        startTime: null,
        endTime: null,
        sendingTasks: [],
        errorMessage: null,
      ),
    });
    final client = _HttpClient(beamSupported: true);
    final ref = RefenaContainer(
      overrides: [
        sendRecoveryPreferencesProvider.overrideWithValue(preferences),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {IsolateDiscoveryReportOutboundAction: null},
        ),
      ],
    );
    addTearDown(ref.disposeContainer);
    await ref.notifier(sendProvider).resumeSession(sessionId);
    expect(client.prepareCalls, 0);
    expect(ref.read(sendProvider)[sessionId]?.status, SessionStatus.finishedWithErrors);
    expect(ref.read(sendProvider)[sessionId]?.errorMessage, contains('source changed'));
  });

  test('retry after relaunch reprepares with the saved manifest identity', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final digest = sha256.convert([97]).toString();
    const sessionId = '74146a61-6d07-4381-ab53-bd5465b1d803';
    await SendRecoveryStore(preferences).save({
      sessionId: SendSessionState(
        sessionId: sessionId,
        remoteSessionId: 'old-remote-session',
        background: true,
        status: SessionStatus.sending,
        target: _createDevice(fingerprint: 'target'),
        files: {
          'stable-file': SendingFile(
            file: FileDto(id: 'stable-file', fileName: 'message.txt', size: 1, fileType: FileType.text, hash: digest, preview: 'a', metadata: null),
            token: 'old-token',
            thumbnail: null,
            asset: null,
            path: null,
            bytes: const [97],
            errorMessage: null,
          ),
        },
        hashedFileCount: 1,
        startTime: null,
        endTime: null,
        sendingTasks: [],
        errorMessage: null,
      ),
    });
    final client = _HttpClient(beamSupported: true)..busyResponses = 1;
    final ref = RefenaContainer(
      overrides: [
        sendRecoveryPreferencesProvider.overrideWithValue(preferences),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _HttpClientCollection(client)),
        deviceFullInfoProvider.overrideWithBuilder((_) => _createDevice(fingerprint: 'self')),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {IsolateDiscoveryReportOutboundAction: null},
        ),
      ],
    );
    addTearDown(ref.disposeContainer);
    expect(ref.read(sendProvider)[sessionId]?.status, SessionStatus.finishedWithErrors);
    final retry = ref.notifier(sendProvider).resumeSession(sessionId);
    await client.prepareUploadCalled.future;
    expect(client.beamTransferId, sessionId);
    expect(client.payload!.files.keys.single, 'stable-file');
    expect(client.payload!.files.values.single.sha256, digest);
    client.prepareUploadResponse.complete(
      const PrepareUploadResult(
        statusCode: 200,
        response: PrepareUploadResponseDto(sessionId: 'new-remote', files: {}),
      ),
    );
    await retry;
    expect(client.prepareCalls, 2);
  });
}

Device _createDevice({required String fingerprint}) {
  return Device(
    signalingId: null,
    ip: '192.168.1.2',
    version: '2.1',
    port: 53317,
    https: true,
    fingerprint: fingerprint,
    alias: 'Nice Banana',
    deviceModel: 'Pixel',
    deviceType: DeviceType.mobile,
    download: false,
    channels: [HttpChannel(host: '192.168.1.2', port: 53317, https: true)],
  );
}
