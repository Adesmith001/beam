import 'dart:convert';

import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/model/state/send/sending_file.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _logger = Logger('SendRecovery');

/// Stores manifest identity and reopenable sources. A restarted sender must
/// reprepare over pinned TLS to obtain valid remote tokens.
class SendRecoveryStore {
  static const key = 'beam.sendRecovery.v1';

  final SharedPreferences preferences;

  const SendRecoveryStore(this.preferences);

  Map<String, SendSessionState> restore() {
    final restored = <String, SendSessionState>{};
    for (final encoded in preferences.getStringList(key) ?? const <String>[]) {
      try {
        final record = jsonDecode(encoded) as Map<String, dynamic>;
        if (record['version'] != 1) continue;
        final peer = record['target'] as Map<String, dynamic>;
        final host = peer['ip'] as String;
        final port = peer['port'] as int;
        final https = peer['https'] as bool;
        final target = Device(
          signalingId: null,
          ip: host,
          version: peer['version'] as String,
          port: port,
          https: https,
          fingerprint: peer['fingerprint'] as String,
          alias: peer['alias'] as String,
          deviceModel: peer['deviceModel'] as String?,
          deviceType: DeviceType.values.byName(peer['deviceType'] as String),
          download: peer['download'] as bool,
          channels: [HttpChannel(host: host, port: port, https: https)],
        );
        final files = <String, SendingFile>{};
        for (final value in record['files'] as List<dynamic>) {
          final saved = value as Map<String, dynamic>;
          final id = saved['id'] as String;
          files[id] = SendingFile(
            file: FileDto(
              id: id,
              fileName: saved['name'] as String,
              size: saved['size'] as int,
              fileType: FileType.values.byName(saved['type'] as String),
              hash: saved['hash'] as String?,
              preview: saved['preview'] as String?,
              metadata: saved['modified'] != null || saved['accessed'] != null
                  ? FileMetadata(lastModified: saved['modified'] as String?, lastAccessed: saved['accessed'] as String?)
                  : null,
            ),
            token: null,
            thumbnail: null,
            asset: null,
            path: saved['path'] as String?,
            bytes: (saved['bytes'] as List<dynamic>?)?.cast<int>(),
            errorMessage: null,
          );
        }
        if (files.isEmpty) continue;
        final status = SessionStatus.values.byName(record['status'] as String);
        final sessionId = record['sessionId'] as String;
        restored[sessionId] = SendSessionState(
          sessionId: sessionId,
          remoteSessionId: null,
          background: true,
          status: status == SessionStatus.finished ? status : SessionStatus.finishedWithErrors,
          target: target,
          files: files,
          hashedFileCount: files.length,
          startTime: record['startTime'] as int?,
          endTime: record['endTime'] as int?,
          sendingTasks: [],
          errorMessage: null,
        );
      } catch (error) {
        _logger.warning('Could not restore a send session', error);
      }
    }
    return restored;
  }

  Future<void> save(Map<String, SendSessionState> sessions) async {
    final encoded = <String>[];
    for (final session in sessions.values) {
      final target = session.target;
      if (target.ip == null || session.files.isEmpty || session.status == SessionStatus.canceledBySender) continue;
      if (!session.files.values.every((file) => file.path != null || (file.bytes != null && file.bytes!.length <= 1024 * 1024))) continue;
      try {
        encoded.add(
          jsonEncode({
            'version': 1,
            'sessionId': session.sessionId,
            'status': session.status.name,
            'startTime': session.startTime,
            'endTime': session.endTime,
            'target': {
              'ip': target.ip,
              'version': target.version,
              'port': target.port,
              'https': target.https,
              'fingerprint': target.fingerprint,
              'alias': target.alias,
              'deviceModel': target.deviceModel,
              'deviceType': target.deviceType.name,
              'download': target.download,
            },
            'files': [
              for (final file in session.files.values)
                {
                  'id': file.file.id,
                  'name': file.file.fileName,
                  'size': file.file.size,
                  'type': file.file.fileType.name,
                  'hash': file.file.hash,
                  'preview': file.file.preview,
                  'modified': file.file.metadata?.lastModified,
                  'accessed': file.file.metadata?.lastAccessed,
                  'path': file.path,
                  'bytes': file.bytes,
                },
            ],
          }),
        );
      } catch (error) {
        _logger.warning('Could not persist a send session', error);
      }
    }
    await preferences.setStringList(key, encoded);
  }
}
