import 'dart:collection';

import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';

/// Prepares a whole folder atomically, keeping its name and relative paths.
Future<List<CrossFile>> prepareBeamFolder(BeamFileSource source, BeamFileEntry folder, {void Function(String path)? onEmptyFolder}) async {
  final pending = Queue<({BeamFileEntry entry, String parent})>()..add((entry: folder, parent: ''));
  final directories = <String>{};
  final names = <String>{};
  final files = <CrossFile>[];
  while (pending.isNotEmpty) {
    final (entry: entry, parent: parent) = pending.removeFirst();
    final name = entry.name;
    if (!entry.isAvailable || name.trim().isEmpty || name == '.' || name == '..' || name.contains(RegExp(r'[\\/:*?"<>|\x00-\x1f]'))) {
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
}
