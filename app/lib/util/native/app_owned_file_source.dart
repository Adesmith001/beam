import 'dart:io';

import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:path/path.dart' as path;

class AppOwnedFileSource implements BeamFileSource {
  final Directory root;

  const AppOwnedFileSource(this.root);

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async {
    final rootPath = await root.resolveSymbolicLinks();
    final directory = Directory(directoryId == null ? rootPath : await _resolve(rootPath, directoryId));
    final entries = <BeamFileEntry>[];

    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File || entity is Directory) {
        final stat = await entity.stat();
        final available = stat.type != FileSystemEntityType.notFound;
        entries.add(
          BeamFileEntry(
            id: path.relative(entity.path, from: rootPath),
            name: path.basename(entity.path),
            isDirectory: entity is Directory,
            isAvailable: available,
            size: available && entity is File ? stat.size : null,
            modified: available ? stat.modified : null,
          ),
        );
      }
    }
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) {
        return a.isDirectory ? -1 : 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  @override
  Stream<List<int>> openRead(BeamFileEntry entry) async* {
    yield* (await _file(entry)).openRead();
  }

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) async {
    return CrossFileConverters.convertFile(await _file(entry));
  }

  Future<File> _file(BeamFileEntry entry) async {
    if (entry.isDirectory || !entry.isAvailable) {
      throw FileSystemException('File is unavailable', entry.id);
    }
    final file = File(await _resolve(await root.resolveSymbolicLinks(), entry.id));
    if (!await file.exists()) {
      throw FileSystemException('File is unavailable', entry.id);
    }
    return file;
  }

  Future<String> _resolve(String rootPath, String id) async {
    final candidate = path.normalize(path.join(rootPath, id));
    if (path.isAbsolute(id) || !path.isWithin(rootPath, candidate)) {
      throw FileSystemException('File is outside Beam storage', id);
    }
    final resolved = await File(candidate).resolveSymbolicLinks();
    if (!path.isWithin(rootPath, resolved)) {
      throw FileSystemException('File is outside Beam storage', id);
    }
    return resolved;
  }
}
