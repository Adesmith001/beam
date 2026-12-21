import 'dart:io';

import 'package:flutter/services.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/android_content_size.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:path/path.dart' as path;
import 'package:uri_content/uri_content.dart';

const _channel = MethodChannel('org.localsend.localsend_app/localsend');
final _uriContent = UriContent();
final _stagedName = RegExp(r'^beam-[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

const BeamFileSource androidBeamDocuments = _AndroidBeamFileSource();

Future<BeamFileSource?> pickAndroidBeamFolder() async {
  final tree = await _channel.invokeMethod<String>('pickBeamFolder');
  return tree == null ? null : _AndroidBeamFileSource(rootDirectoryId: tree);
}

/// Opens the system folder picker for a writable, persisted SAF tree and returns
/// its pure `content://.../tree/...` URI (suitable as a receive destination).
Future<String?> pickAndroidBeamTreeUri() => _channel.invokeMethod<String>('pickBeamFolder');

enum AndroidBeamMediaKind { photos, videos, audio }

enum AndroidBeamMediaAccess { denied, partial, full }

Future<AndroidBeamMediaAccess> getAndroidBeamMediaAccess(AndroidBeamMediaKind kind) => _mediaAccess('getBeamMediaAccess', kind);

Future<AndroidBeamMediaAccess> requestAndroidBeamMediaAccess(AndroidBeamMediaKind kind) => _mediaAccess('requestBeamMediaAccess', kind);

Future<AndroidBeamMediaAccess> _mediaAccess(String method, AndroidBeamMediaKind kind) async {
  final access = await _channel.invokeMethod<String>(method, {'kind': kind.name});
  return access == null ? AndroidBeamMediaAccess.denied : AndroidBeamMediaAccess.values.byName(access);
}

BeamFileSource androidBeamMedia(AndroidBeamMediaKind kind) => _AndroidBeamFileSource(mediaKind: kind);

Future<Uint8List?> loadAndroidBeamThumbnail(BeamFileSource source, BeamFileEntry entry) async {
  final kind = source is _AndroidBeamFileSource ? source.mediaKind : null;
  if (kind == null || kind == AndroidBeamMediaKind.audio || entry.isDirectory || !entry.isAvailable) {
    return null;
  }
  final collection = kind == AndroidBeamMediaKind.photos ? 'images' : 'video';
  final uri = Uri.tryParse(entry.id);
  final segments = uri?.pathSegments;
  if (uri?.scheme != 'content' ||
      uri?.authority != 'media' ||
      segments == null ||
      segments.length != 4 ||
      segments[1] != collection ||
      segments[2] != 'media' ||
      int.tryParse(segments[3]) == null) {
    return null;
  }
  try {
    return await _channel.invokeMethod<Uint8List>('loadBeamMediaThumbnail', {'kind': kind.name, 'uri': entry.id});
  } on PlatformException {
    return null;
  }
}

Future<void> openAndroidBeamMediaSettings() => _channel.invokeMethod<void>('openBeamMediaSettings');

Future<({List<CrossFile> files, int failures})> pickAndroidBeamVisualMedia() async {
  final rows = await _channel.invokeListMethod<Map<Object?, Object?>>('pickBeamVisualMedia');
  final files = <CrossFile>[];
  var failures = 0;
  for (final row in rows ?? const []) {
    String? stagedPath;
    try {
      stagedPath = row['stagedPath'] as String?;
      if (row['error'] != null) throw StateError('Selected media is unavailable');
      final entry = _decodeEntry(row);
      if (stagedPath == null) {
        files.add(await _prepareSend(entry));
      } else {
        final file = await _androidStagedFile(stagedPath);
        if (file == null || await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file) {
          throw StateError('Invalid staged media');
        }
        files.add(
          await CrossFileConverters.convertFileInfo(
            FileInfo(name: entry.name, size: await file.length(), uri: file.path, lastModified: entry.modified?.toIso8601String()),
          ),
        );
      }
    } catch (_) {
      failures++;
      if (stagedPath != null) await _discardAndroidStagedPath(stagedPath);
    }
  }
  return (files: files, failures: failures);
}

Future<File?> _androidStagedFile(String filePath) async {
  final root = path.normalize(path.absolute((await getAndroidBeamStagingRoot()).path));
  final candidate = path.normalize(path.absolute(filePath));
  if (!path.equals(path.dirname(candidate), root) || !_stagedName.hasMatch(path.basename(candidate))) return null;
  return File(candidate);
}

Future<Directory> getAndroidBeamStagingRoot() async {
  final root = await _channel.invokeMethod<String>('beamStagingRoot');
  if (root == null || root.isEmpty) throw StateError('Android staging is unavailable');
  return Directory(root);
}

Future<void> _discardAndroidStagedPath(String filePath) async {
  try {
    final file = await _androidStagedFile(filePath);
    if (file != null && await FileSystemEntity.type(file.path, followLinks: false) == FileSystemEntityType.file) await file.delete();
  } catch (_) {
    // Keep other selected files usable if cleanup fails.
  }
}

Future<void> discardAndroidPickerStagedFiles(Iterable<CrossFile> files) async {
  for (final file in files) {
    if (file.path != null && !file.path!.startsWith('content://')) await _discardAndroidStagedPath(file.path!);
  }
}

class _AndroidBeamFileSource implements BeamFileSource {
  final String? rootDirectoryId;
  final AndroidBeamMediaKind? mediaKind;

  const _AndroidBeamFileSource({this.rootDirectoryId, this.mediaKind});

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async {
    final kind = mediaKind;
    final rows = kind == null
        ? await _channel.invokeListMethod<Map<Object?, Object?>>('listBeamDocuments', {'directoryId': directoryId ?? rootDirectoryId})
        : await _channel.invokeListMethod<Map<Object?, Object?>>('listBeamMedia', {'kind': kind.name});
    return (rows ?? const []).map(_decodeEntry).toList();
  }

  @override
  Stream<List<int>> openRead(BeamFileEntry entry) => _openRead(entry);

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) => _prepareSend(entry);
}

BeamFileEntry _decodeEntry(Map<Object?, Object?> row) {
  final modified = row['modified'] as int?;
  return BeamFileEntry(
    id: row['id'] as String,
    name: row['name'] as String,
    isDirectory: row['isDirectory'] as bool,
    isAvailable: row['isAvailable'] as bool? ?? true,
    size: row['size'] as int?,
    modified: modified == null ? null : DateTime.fromMillisecondsSinceEpoch(modified, isUtc: true),
  );
}

Uri _readableUri(BeamFileEntry entry) {
  final uri = Uri.parse(entry.id);
  if (!entry.isAvailable || entry.isDirectory || uri.scheme != 'content') {
    throw StateError('The Android file is unavailable');
  }
  return uri;
}

Stream<List<int>> _openRead(BeamFileEntry entry) => _uriContent.getContentStream(_readableUri(entry));

Future<CrossFile> _prepareSend(BeamFileEntry entry) async {
  final uri = _readableUri(entry);
  // Check the grant again and prefer the current descriptor size over cached listing metadata.
  final size = await resolveAndroidContentSize(uri, knownSize: entry.size);
  return CrossFileConverters.convertFileInfo(
    FileInfo(name: entry.name, size: size, uri: uri.toString(), lastModified: entry.modified?.toIso8601String()),
  );
}
