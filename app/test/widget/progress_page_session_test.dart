import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/model/state/send/sending_file.dart';
import 'package:localsend_app/model/state/server/receive_session_state.dart';
import 'package:localsend_app/model/state/server/server_state.dart';
import 'package:localsend_app/model/state/settings_state.dart';
import 'package:localsend_app/pages/progress_page.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:refena_flutter/addons.dart';
import 'package:refena_flutter/refena_flutter.dart';

import '../mocks.mocks.dart';

class _Settings extends Fake implements SettingsState {
  @override
  bool get autoFinish => true;
}

class _SettingsService extends SettingsService {
  _SettingsService() : super(MockPersistenceService());

  @override
  SettingsState init() => _Settings();
}

class _Server extends ServerService {
  final ServerState initial;
  _Server(this.initial);
  int cancellations = 0;
  int closures = 0;

  @override
  ServerState? init() => initial;

  @override
  void cancelSession() => cancellations++;

  @override
  void closeSession() => closures++;
}

class _Send extends SendNotifier {
  final SendSessionState initial;
  _Send(this.initial);
  int closures = 0;

  @override
  Map<String, SendSessionState> init() => {initial.sessionId: initial};

  @override
  void closeSession(String sessionId) => closures++;

  void markPaused() => state = {initial.sessionId: initial.copyWith(status: SessionStatus.paused)};
  void markFailed() => state = {initial.sessionId: initial};
  void markFinished() => state = {initial.sessionId: initial.copyWith(status: SessionStatus.finished)};
}

void main() {
  testWidgets('outgoing progress shows its own files while another receive is active', (tester) async {
    const peer = Device(
      signalingId: null,
      ip: '127.0.0.1',
      version: '2.0',
      port: 53317,
      https: true,
      fingerprint: 'peer',
      alias: 'Peer',
      deviceModel: null,
      deviceType: DeviceType.mobile,
      download: false,
      channels: [],
    );
    final receive = ReceiveSessionState(
      sessionId: 'incoming',
      status: SessionStatus.sending,
      sender: peer,
      senderAlias: 'Peer',
      files: const {},
      startTime: null,
      endTime: null,
      destinationDirectory: '/received',
      cacheDirectory: '/cache',
      saveToGallery: false,
      createdDirectories: {},
    );
    final send = SendSessionState(
      sessionId: 'outgoing',
      remoteSessionId: null,
      background: true,
      status: SessionStatus.finishedWithErrors,
      target: peer,
      files: {
        'file': SendingFile(
          file: const FileDto(id: 'file', fileName: 'outgoing.txt', size: 1, fileType: FileType.text, hash: null, preview: null, metadata: null),
          token: null,
          thumbnail: null,
          asset: null,
          path: null,
          bytes: const [97],
          errorMessage: null,
        ),
      },
      hashedFileCount: 0,
      startTime: null,
      endTime: null,
      sendingTasks: const [],
      errorMessage: 'Outgoing failed',
    );
    final serverNotifier = _Server(ServerState(alias: 'Beam', port: 53317, https: true, session: receive, web: null));
    final sendNotifier = _Send(send);
    await tester.pumpWidget(
      RefenaScope(
        overrides: [
          settingsProvider.overrideWithNotifier((_) => _SettingsService()),
          serverProvider.overrideWithNotifier((_) => serverNotifier),
          sendProvider.overrideWithNotifier((_) => sendNotifier),
        ],
        child: Builder(
          builder: (context) => MaterialApp(
            navigatorKey: context.ref.read(navigationProvider).key,
            theme: ThemeData(inputDecorationTheme: const InputDecorationTheme(fillColor: Colors.grey)),
            home: const ProgressPage(showAppBar: true, closeSessionOnClose: false, sessionId: 'outgoing'),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text(t.progressPage.titleSending), findsOneWidget);
    expect(find.text('outgoing.txt'), findsOneWidget);
    expect(find.text('Outgoing failed'), findsOneWidget);
    expect(tester.takeException(), isNull);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('Outgoing failed'), findsOneWidget);
    expect(sendNotifier.closures, 0);
    expect(serverNotifier.cancellations, 0);
    sendNotifier.markPaused();
    await tester.pump();
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text(t.beam.paused), findsOneWidget);
    expect(sendNotifier.closures, 0);
    sendNotifier.markFailed();
    await tester.pump();
    await tester.tap(find.text(t.general.done));
    await tester.pump();
    expect(sendNotifier.closures, 1);
    expect(serverNotifier.closures, 0);
    expect(serverNotifier.cancellations, 0);
    expect(tester.takeException(), isNull);
    sendNotifier.markFinished();
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(sendNotifier.closures, 2);
    expect(serverNotifier.closures, 0);
    expect(serverNotifier.cancellations, 0);
  });
}
