import 'dart:convert';
import 'dart:io';

import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/model/state/send/sending_file.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

final _logger = Logger('SendRecovery');

/// Stores manifest identity and reopenable sources. A restarted sender must
/// reprepare over pinned TLS to obtain valid remote tokens.
class SendRecoveryStore {
  static const key = 'beam.sendRecovery.v1';
  static const _assetPrefix = 'beam-asset-id:';

  static String assetPath(String id) => '$_assetPrefix${Uri.encodeComponent(id)}';

  static bool _recoverableStatus(SessionStatus status) => const {
    SessionStatus.waiting,
    SessionStatus.sending,
    SessionStatus.paused,
    SessionStatus.finishedWithErrors,
  }.contains(status);

  static String? assetIdFromPath(String? path) =>
      path?.startsWith(_assetPrefix) == true ? Uri.decodeComponent(path!.substring(_assetPrefix.length)) : null;

  static Future<({AssetEntity entity, String path, int size})?> _lookupAsset(String id) async {
    final entity = await AssetEntity.fromId(id);
    final file = await entity?.originFile;
    if (entity == null || file == null) return null;
    return (entity: entity, path: file.path, size: await File(file.path).length());
  }

  /// Resolves photo IDs before handing selected files to browser sharing.
  static Future<List<CrossFile>> reopenSelectedAssets(
    List<CrossFile> files, {
    Future<({AssetEntity entity, String path, int size})?> Function(String id)? lookup,
  }) async {
    final resolver = lookup ?? _lookupAsset;
    final reopened = <CrossFile>[];
    for (final file in files) {
      final id = file.asset?.id ?? assetIdFromPath(file.path);
      if (id == null) {
        reopened.add(file);
        continue;
      }
      final source = await resolver(id);
      if (source == null) throw FileSystemException('Photo library asset is no longer available', id);
      if (source.size != file.size) throw FileSystemException('Photo library asset changed size', id);
      reopened.add(file.copyWith(asset: source.entity, path: source.path));
    }
    return reopened;
  }

  /// Reopens photo-library sources from their stable IDs before retrying.
  /// A moved, revoked, or changed asset remains retryable after reauthorization.
  static Future<Map<String, SendingFile>> reopenAssets(
    Map<String, SendingFile> files, {
    Future<({AssetEntity entity, String path, int size})?> Function(String id)? lookup,
  }) async {
    final resolver = lookup ?? _lookupAsset;
    final reopened = <String, SendingFile>{};
    for (final entry in files.entries) {
      final file = entry.value;
      final assetId = file.asset?.id ?? assetIdFromPath(file.path);
      if (assetId == null) {
        reopened[entry.key] = file;
        continue;
      }
      final source = await resolver(assetId);
      if (source == null) throw FileSystemException('Photo library asset is no longer available', assetId);
      if (source.size != file.file.size) throw FileSystemException('Photo library asset changed size', assetId);
      reopened[entry.key] = file.copyWith(asset: source.entity, path: source.path);
    }
    return reopened;
  }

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
            path: saved['assetId'] is String ? assetPath(saved['assetId'] as String) : saved['path'] as String?,
            bytes: (saved['bytes'] as List<dynamic>?)?.cast<int>(),
            errorMessage: null,
          );
        }
        if (files.isEmpty) continue;
        final status = SessionStatus.values.byName(record['status'] as String);
        if (!_recoverableStatus(status)) continue;
        final sessionId = record['sessionId'] as String;
        restored[sessionId] = SendSessionState(
          sessionId: sessionId,
          remoteSessionId: null,
          background: true,
          status: status == SessionStatus.paused ? SessionStatus.paused : SessionStatus.finishedWithErrors,
          target: target,
          files: files,
          hashedFileCount: files.length,
          startTime: record['startTime'] as int?,
          endTime: record['endTime'] as int?,
          sendingTasks: [],
          errorMessage: status == SessionStatus.finishedWithErrors && record['errorMessage'] is String ? record['errorMessage'] as String : null,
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
      if (target.ip == null || session.files.isEmpty || !_recoverableStatus(session.status)) continue;
      if (!session.files.values.every(
        (file) => file.asset != null || file.path != null || (file.bytes != null && file.bytes!.length <= 1024 * 1024),
      )) {
        continue;
      }
      try {
        encoded.add(
          jsonEncode({
            'version': 1,
            'sessionId': session.sessionId,
            'status': session.status.name,
            if (session.status == SessionStatus.finishedWithErrors && session.errorMessage != null)
              'errorMessage': session.errorMessage!.length <= 1000 ? session.errorMessage : session.errorMessage!.substring(0, 1000),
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
                  'path': file.asset != null || assetIdFromPath(file.path) != null ? null : file.path,
                  'assetId': file.asset?.id ?? assetIdFromPath(file.path),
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
