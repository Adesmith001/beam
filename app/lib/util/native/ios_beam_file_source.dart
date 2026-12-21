import 'dart:io';

import 'package:flutter/services.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_isolates/util/file_path_helper.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

const _channel = MethodChannel('beam-ios-file-source');

const iosBeamDocuments = IosBeamDocumentSource();

Future<BeamFileEntry?> pickIosBeamFolder({String? replacingId}) async {
  final folder = await _channel.invokeMapMethod<String, Object?>('pickFolder', replacingId);
  return folder == null ? null : _entry(folder);
}

/// Resolves a bookmarked folder id (from [pickIosBeamFolder]) or a previously
/// saved receive folder path into a writable filesystem path, keeping the
/// security-scoped grant active for receiving.
Future<String> activateIosBeamReceiveFolder(String idOrPath) async {
  final path = await _channel.invokeMethod<String>('activateReceiveFolder', idOrPath);
  if (path == null || path.isEmpty) {
    throw StateError('The selected folder is unavailable');
  }
  return path;
}

Future<({List<CrossFile> files, int failures})> pickIosBeamDocuments() => _pickFiles('pickDocuments');

/// The system may download the user's explicit selection from iCloud.
Future<({List<CrossFile> files, int failures})> pickIosBeamPhotos() => _pickFiles('pickPhotos');

Future<({List<CrossFile> files, int failures})> _pickFiles(String method) async {
  final rows = await _channel.invokeListMethod<Map<Object?, Object?>>(method);
  final files = <CrossFile>[];
  var failures = 0;
  for (final row in rows ?? const []) {
    if (row['error'] != null) {
      failures++;
      continue;
    }
    try {
      files.add(await _crossFile(row));
    } catch (_) {
      failures++;
    }
  }
  return (files: files, failures: failures);
}

Future<IosBeamPhotoSource> openIosBeamPhotoLibrary() async {
  final permission = await _channel.invokeMethod<String>('authorizePhotos');
  return IosBeamPhotoSource._(isLimited: permission == 'limited');
}

/// Uses an existing Photos grant without displaying a permission dialog.
Future<IosBeamPhotoSource?> iosBeamPhotoLibraryIfAuthorized() async {
  final permission = await _channel.invokeMethod<String>('photoAuthorizationStatus');
  return switch (permission) {
    'authorized' => IosBeamPhotoSource._(isLimited: false),
    'limited' => IosBeamPhotoSource._(isLimited: true),
    _ => null,
  };
}

Future<void> manageIosBeamPhotoAccess() => _channel.invokeMethod<void>('managePhotoAccess');

class IosBeamDocumentSource with _IosStagedCleanup implements BeamFileSource {
  const IosBeamDocumentSource();

  String? unavailableReason(BeamFileEntry entry) => _unavailableReason(entry);

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async {
    final entries = await _channel.invokeListMethod<Map<Object?, Object?>>('listDocuments', directoryId);
    return (entries ?? []).map(_entry).toList();
  }

  @override
  Stream<List<int>> openRead(BeamFileEntry entry) => _openRead(() => prepareSend(entry));

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) => _stage('stageDocument', entry);
}

class IosBeamPhotoSource with _IosStagedCleanup implements BeamFileSource {
  final bool isLimited;
  final _unavailable = <String, String>{};

  IosBeamPhotoSource._({required this.isLimited});

  String? unavailableReason(BeamFileEntry entry) => _unavailableReason(entry) ?? _unavailable[entry.id];

  /// Returns a small local representation without downloading the original.
  Future<Uint8List?> loadThumbnail(BeamFileEntry entry) => _channel.invokeMethod<Uint8List>('photoThumbnail', entry.id);

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async {
    final entries = await _channel.invokeListMethod<Map<Object?, Object?>>('listPhotos');
    return (entries ?? []).map((entry) => _entry(entry, reason: _unavailable[entry['id']])).toList();
  }

  @override
  Stream<List<int>> openRead(BeamFileEntry entry) => _openRead(() => prepareSend(entry));

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) async {
    try {
      return await _stage('stagePhoto', entry);
    } on PlatformException catch (error) {
      if (error.code == 'cloudOnly' || error.code == 'compoundAsset') {
        _unavailable[entry.id] = error.code;
      }
      rethrow;
    }
  }
}

mixin _IosStagedCleanup implements BeamPreparedFileCleanup {
  @override
  Future<void> discardPreparedFile(CrossFile file) async {
    final filePath = file.path;
    if (filePath == null) return;
    final candidate = path.normalize(path.absolute(filePath));
    if (!path.basename(candidate).startsWith('beam-')) return;
    final temporary = path.normalize(path.absolute((await getTemporaryDirectory()).path));
    final support = path.normalize(path.absolute(path.join((await getApplicationSupportDirectory()).path, 'beam-ios-staging')));
    if (!path.isWithin(temporary, candidate) && !path.isWithin(support, candidate)) return;
    if (await FileSystemEntity.type(candidate, followLinks: false) == FileSystemEntityType.file) {
      await File(candidate).delete();
    }
  }
}

class _IosBeamEntry extends BeamFileEntry {
  final String? unavailableReason;

  _IosBeamEntry(Map<Object?, Object?> data, this.unavailableReason)
    : super(
        id: data['id']! as String,
        name: data['name']! as String,
        isDirectory: data['isDirectory']! as bool,
        isAvailable: unavailableReason == null,
        size: data['size'] as int?,
        modified: _timestamp(data['modified']),
      );
}

BeamFileEntry _entry(Map<Object?, Object?> data, {String? reason}) => _IosBeamEntry(data, data['reason'] as String? ?? reason);

String? _unavailableReason(BeamFileEntry entry) => entry is _IosBeamEntry ? entry.unavailableReason : null;

DateTime? _timestamp(Object? milliseconds) => milliseconds is num ? DateTime.fromMillisecondsSinceEpoch(milliseconds.toInt(), isUtc: true) : null;

Future<CrossFile> _stage(String method, BeamFileEntry entry) async {
  if (entry.isDirectory || !entry.isAvailable) {
    throw PlatformException(code: 'unavailable');
  }
  final file = await _channel.invokeMapMethod<String, Object?>(method, entry.id);
  return _crossFile(file!);
}

Future<CrossFile> _crossFile(Map<Object?, Object?> data) async {
  final name = data['name']! as String;
  final file = File(data['path']! as String);
  return CrossFile(
    name: name,
    fileType: name.guessFileType(),
    size: await file.length(),
    path: file.path,
    asset: null,
    thumbnail: null,
    bytes: null,
    lastModified: _timestamp(data['modified'])?.toIso8601String(),
    lastAccessed: null,
  );
}

Stream<List<int>> _openRead(Future<CrossFile> Function() stage) async* {
  final file = File((await stage()).path!);
  try {
    yield* file.openRead();
  } finally {
    if (await file.exists()) {
      await file.delete();
    }
  }
}
