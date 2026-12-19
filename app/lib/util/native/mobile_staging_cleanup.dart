import 'dart:convert';
import 'dart:io';

import 'package:localsend_app/model/cross_file.dart';
import 'package:path/path.dart' as path;

final _stagedName = RegExp(r'^beam-[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?:\.[^/\\]+)?$');

/// Removes old, unreferenced native picker copies before the app accepts new work.
/// Malformed or unknown persistence records stop cleanup rather than risking data loss.
Future<int> pruneUnusedMobileStaging({
  required Directory support,
  required String directoryName,
  required Iterable<String> basketRecords,
  required Iterable<String> recoveryRecords,
  DateTime? now,
  Future<DateTime> Function(File file)? lastActivity,
}) async {
  final protected = <String>{};
  try {
    void remember(Object? value) {
      if (value == null) return;
      if (value is! String) throw const FormatException('Invalid staged path');
      protected.add(path.normalize(path.absolute(value)));
    }

    for (final encoded in basketRecords) {
      remember(CrossFileMapper.deserialize(encoded).path);
    }
    for (final encoded in recoveryRecords) {
      final record = jsonDecode(encoded);
      if (record is! Map<String, dynamic> || record['version'] != 1 || record['files'] is! List) {
        throw const FormatException('Invalid send recovery');
      }
      for (final item in record['files'] as List) {
        if (item is! Map<String, dynamic>) throw const FormatException('Invalid send file');
        remember(item['path']);
      }
    }
  } catch (_) {
    return 0;
  }

  if (!const {'beam-ios-staging', 'beam-android-staging'}.contains(directoryName)) throw ArgumentError.value(directoryName, 'directoryName');
  final root = Directory(path.join(support.path, directoryName));
  if (await FileSystemEntity.type(root.path, followLinks: false) != FileSystemEntityType.directory) return 0;
  final cutoff = (now ?? DateTime.now()).subtract(const Duration(days: 7));
  var scanned = 0;
  var removed = 0;
  await for (final entity in root.list(followLinks: false)) {
    if (++scanned > 1000) break;
    if (entity is! File || !_stagedName.hasMatch(path.basename(entity.path))) continue;
    if (protected.contains(path.normalize(path.absolute(entity.path)))) continue;
    try {
      final lastTouched = lastActivity == null ? await _lastActivity(entity) : await lastActivity(entity);
      if (lastTouched.isBefore(cutoff)) {
        await entity.delete();
        removed++;
      }
    } on FileSystemException {
      // An unavailable staged file must not prevent the app from starting.
    }
  }
  return removed;
}

Future<DateTime> _lastActivity(File file) async {
  final stat = await file.stat();
  // Copies may preserve the original's old modification time. Inode change
  // time prevents a freshly staged copy from being treated as an old orphan.
  return stat.changed.isAfter(stat.modified) ? stat.changed : stat.modified;
}
