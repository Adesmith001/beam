import 'dart:collection';
import 'dart:convert';

import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';

final _reservedName = RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$', caseSensitive: false);

/// A single component that can be transferred to common desktop and mobile filesystems.
bool isTransferableFolderComponent(String name) {
  if (name.trim().isEmpty || name == '.' || name == '..' || name.endsWith('.') || name.endsWith(' ') || utf8.encode(name).length > 255) {
    return false;
  }
  if (name.contains(RegExp(r'[\\/:*?"<>|\x00-\x1f\x7f-\x9f]'))) return false;
  return !_reservedName.hasMatch(name.split('.').first);
}

/// Checks common path conflicts before starting an enhanced Beam transfer.
/// The receiver remains authoritative for platform and Unicode normalization.
bool validBeamTransferPaths(Iterable<String> names) {
  final paths = <String>{};
  for (final name in names) {
    if (!name.split('/').every(isTransferableFolderComponent) || !paths.add(name.toLowerCase())) return false;
  }
  if (paths.isEmpty) return false;
  for (final name in paths) {
    var separator = name.indexOf('/');
    while (separator >= 0) {
      if (paths.contains(name.substring(0, separator))) return false;
      separator = name.indexOf('/', separator + 1);
    }
  }
  return true;
}

/// Prepares a whole folder atomically, keeping its name and relative paths.
Future<List<CrossFile>> prepareBeamFolder(BeamFileSource source, BeamFileEntry folder, {void Function(String path)? onEmptyFolder}) async {
  final pending = Queue<({BeamFileEntry entry, String parent})>()..add((entry: folder, parent: ''));
  final directories = <String>{};
  final names = <String>{};
  final files = <CrossFile>[];
  try {
    while (pending.isNotEmpty) {
      final (entry: entry, parent: parent) = pending.removeFirst();
      final name = entry.name;
      if (!entry.isAvailable || !isTransferableFolderComponent(name)) {
        throw const FormatException('The folder contains an unavailable item or invalid name');
      }
      final relative = parent.isEmpty ? name : '$parent/$name';
      if (!names.add(relative.toLowerCase())) {
        throw const FormatException('The folder contains conflicting names');
      }
      if (entry.isDirectory) {
        if (!directories.add(entry.id)) {
          throw const FormatException('The folder contains a directory cycle');
        }
        final children = await source.list(directoryId: entry.id);
        if (children.isEmpty) {
          if (onEmptyFolder == null) throw const FormatException('Empty folders cannot be represented by the transfer protocol');
          onEmptyFolder(relative);
          continue;
        }
        pending.addAll(children.map((child) => (entry: child, parent: relative)));
      } else {
        files.add((await source.prepareSend(entry)).copyWith(name: relative));
      }
    }
    return files;
  } catch (_) {
    await discardPreparedFiles(source, files);
    rethrow;
  }
}
