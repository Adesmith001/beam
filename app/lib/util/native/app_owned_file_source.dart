import 'dart:io';

import 'package:localsend_app/model/beam_file_operations.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:path/path.dart' as path;

class AppOwnedFileSource implements BeamFileSource, BeamFileOperations {
  static const _copyStagingPrefix = '.beam-copy-';
  static final _windowsNameCharacters = RegExp(r'[<>:"/\\|?*\x00-\x1F]');
  static final _windowsDeviceName = RegExp(r'^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])$', caseSensitive: false);
  // The Files UI can create several source instances that point to the same directory.
  static Future<void> _operationQueue = Future.value();

  final Directory root;

  const AppOwnedFileSource(this.root);

  @override
  Future<List<BeamFileEntry>> list({String? directoryId}) async {
    final rootPath = await root.resolveSymbolicLinks();
    final directory = await _directory(rootPath, directoryId);
    final entries = <BeamFileEntry>[];

    await for (final entity in directory.list(followLinks: false)) {
      final name = path.basename(entity.path);
      if ((entity is File || entity is Directory) && !_isCopyStagingName(name)) {
        final stat = await entity.stat();
        final available = stat.type != FileSystemEntityType.notFound;
        entries.add(
          BeamFileEntry(
            id: path.relative(entity.path, from: rootPath),
            name: name,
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
    yield* File(await openPath(entry)).openRead();
  }

  @override
  Future<CrossFile> prepareSend(BeamFileEntry entry) async {
    return CrossFileConverters.convertFile(File(await openPath(entry)));
  }

  @override
  Future<String> openPath(BeamFileEntry entry) async {
    if (entry.isDirectory || !entry.isAvailable) {
      throw FileSystemException('File is unavailable', entry.id);
    }
    return (await _entry(await root.resolveSymbolicLinks(), entry)).path;
  }

  @override
  Future<void> createFolder(String? directoryId, String name) => _mutate((rootPath) async {
    final parent = await _directory(rootPath, directoryId);
    await Directory(await _newPath(parent.path, name)).create();
  });

  @override
  Future<void> rename(BeamFileEntry entry, String name) => _mutate((rootPath) async {
    final entity = await _entry(rootPath, entry);
    if (name != path.basename(entity.path)) {
      await entity.rename(await _newPath(path.dirname(entity.path), name));
    }
  });

  @override
  Future<void> copyInto(BeamFileEntry entry, String? directoryId) => _mutate((rootPath) async {
    final entity = await _entry(rootPath, entry);
    final destination = await _destination(rootPath, entity, directoryId);
    final staging = await Directory(path.dirname(destination)).createTemp(_copyStagingPrefix);
    try {
      final staged = await _copy(entity.path, path.join(staging.path, 'entry'));
      await _requireAbsent(destination);
      await staged.rename(destination);
    } finally {
      await staging.delete(recursive: true);
    }
  });

  @override
  Future<void> moveInto(BeamFileEntry entry, String? directoryId) => _mutate((rootPath) async {
    final entity = await _entry(rootPath, entry);
    await entity.rename(await _destination(rootPath, entity, directoryId));
  });

  @override
  Future<void> delete(BeamFileEntry entry) => _mutate((rootPath) async {
    final entity = await _entry(rootPath, entry);
    await entity.delete(recursive: entity is Directory);
  });

  Future<void> _mutate(Future<void> Function(String rootPath) action) {
    final operation = _operationQueue.then((_) async => action(await root.resolveSymbolicLinks()));
    _operationQueue = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  Future<Directory> _directory(String rootPath, String? id) async {
    final directory = Directory(id == null ? rootPath : await _resolve(rootPath, id));
    if (!await directory.exists()) {
      throw FileSystemException('Folder is unavailable', id);
    }
    return directory;
  }

  Future<FileSystemEntity> _entry(String rootPath, BeamFileEntry entry) async {
    if (!entry.isAvailable) {
      throw FileSystemException('Entry is unavailable', entry.id);
    }
    final resolved = await _resolve(rootPath, entry.id);
    final type = await FileSystemEntity.type(resolved, followLinks: false);
    if (entry.isDirectory && type == FileSystemEntityType.directory) {
      return Directory(resolved);
    }
    if (!entry.isDirectory && type == FileSystemEntityType.file) {
      return File(resolved);
    }
    throw FileSystemException('Entry is unavailable', entry.id);
  }

  Future<String> _destination(String rootPath, FileSystemEntity entity, String? directoryId) async {
    final parent = await _directory(rootPath, directoryId);
    if (entity is Directory && (path.equals(entity.path, parent.path) || path.isWithin(entity.path, parent.path))) {
      throw FileSystemException('A folder cannot be placed inside itself', parent.path);
    }
    return _newPath(parent.path, path.basename(entity.path));
  }

  Future<String> _newPath(String parent, String name) async {
    if (!_isValidName(name)) {
      throw FileSystemException('Invalid file or folder name', name);
    }
    final destination = path.join(parent, name);
    await _requireAbsent(destination);
    return destination;
  }

  Future<void> _requireAbsent(String destination) async {
    if (await FileSystemEntity.type(destination, followLinks: false) != FileSystemEntityType.notFound) {
      throw FileSystemException('An entry already exists at the destination', destination);
    }
  }

  Future<FileSystemEntity> _copy(String source, String destination) async {
    switch (await FileSystemEntity.type(source, followLinks: false)) {
      case FileSystemEntityType.file:
        return File(source).copy(destination);
      case FileSystemEntityType.directory:
        final directory = await Directory(destination).create();
        await for (final child in Directory(source).list(followLinks: false)) {
          await _copy(child.path, path.join(destination, path.basename(child.path)));
        }
        return directory;
      default:
        throw FileSystemException('Cannot copy an unavailable entry or symbolic link', source);
    }
  }

  static bool _isCopyStagingName(String name) => name.toLowerCase().startsWith(_copyStagingPrefix);

  static bool _isValidName(String name) {
    if (name.trim().isEmpty || name == '.' || name == '..' || name.contains('/') || name.contains('\x00') || _isCopyStagingName(name)) {
      return false;
    }
    return !Platform.isWindows ||
        !(_windowsNameCharacters.hasMatch(name) ||
            name.endsWith('.') ||
            name.endsWith(' ') ||
            _windowsDeviceName.hasMatch(name.split('.').first.trimRight()));
  }

  Future<String> _resolve(String rootPath, String id) async {
    final components = path.split(id);
    if (components.isEmpty || path.isAbsolute(id) || components.any((component) => !_isValidName(component))) {
      throw FileSystemException('File is outside Beam storage', id);
    }
    var candidate = rootPath;
    for (final component in components) {
      candidate = path.join(candidate, component);
      if (await FileSystemEntity.type(candidate, followLinks: false) == FileSystemEntityType.link) {
        throw FileSystemException('Symbolic links are unavailable', id);
      }
    }
    final resolved = await File(candidate).resolveSymbolicLinks();
    if (!path.isWithin(rootPath, resolved)) {
      throw FileSystemException('File is outside Beam storage', id);
    }
    return resolved;
  }
}
