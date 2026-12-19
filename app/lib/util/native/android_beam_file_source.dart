import 'package:flutter/services.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:uri_content/uri_content.dart';

const _channel = MethodChannel('org.localsend.localsend_app/localsend');
final _uriContent = UriContent();

const BeamFileSource androidBeamDocuments = _AndroidBeamFileSource();

Future<BeamFileSource?> pickAndroidBeamFolder() async {
  final tree = await _channel.invokeMethod<String>('pickBeamFolder');
  return tree == null ? null : _AndroidBeamFileSource(rootDirectoryId: tree);
}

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

Future<List<CrossFile>> pickAndroidBeamVisualMedia() async {
  final rows = await _channel.invokeListMethod<Map<Object?, Object?>>('pickBeamVisualMedia');
  return [
    for (final row in rows ?? const []) await _prepareSend(_decodeEntry(row)),
  ];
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

/// Resolves a provider's unknown size without buffering its contents in memory.
Future<int> getAndroidContentSize(BeamFileEntry entry) async {
  final uri = _readableUri(entry);
  return await _channel.invokeMethod<int>('beamContentSize', {'uri': uri.toString()}) ??
      await _openRead(entry).fold<int>(0, (size, chunk) => size + chunk.length);
}

Future<CrossFile> _prepareSend(BeamFileEntry entry) async {
  final uri = _readableUri(entry);
  // Check the grant again and prefer the current descriptor size over cached listing metadata.
  final size =
      await _channel.invokeMethod<int>('beamContentSize', {'uri': uri.toString()}) ??
      entry.size ??
      await _openRead(entry).fold<int>(0, (size, chunk) => size + chunk.length);
  return CrossFileConverters.convertFileInfo(
    FileInfo(name: entry.name, size: size, uri: uri.toString(), lastModified: entry.modified?.toIso8601String()),
  );
}
