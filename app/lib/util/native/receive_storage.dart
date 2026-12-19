import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

typedef ReceiveCheckpointFile = ({String id, int size, String? hash});

/// Estimates additional disk space, not verified transfer progress. Rust still
/// validates the journal and every checkpoint chunk before resuming.
Future<int> additionalCheckpointBytes(Directory root, String transferId, Iterable<ReceiveCheckpointFile> files) async {
  var required = 0;
  for (final file in files) {
    if (file.size <= 0) continue;
    var allocated = 0;
    if (file.hash != null) {
      final key = sha256.convert(utf8.encode('$transferId:${file.id}')).toString();
      final journal = File(path.join(root.path, '$key.json'));
      final part = File(path.join(root.path, '$key.part'));
      try {
        if (await FileSystemEntity.type(journal.path, followLinks: false) == FileSystemEntityType.file &&
            await FileSystemEntity.type(part.path, followLinks: false) == FileSystemEntityType.file &&
            await journal.length() <= 16 * 1024 * 1024) {
          final data = jsonDecode(await journal.readAsString());
          if (data is Map<String, dynamic> &&
              data['version'] == 1 &&
              data['transferId'] == transferId &&
              data['fileId'] == file.id &&
              data['totalSize'] == file.size &&
              data['sha256'] is String &&
              (data['sha256'] as String).toLowerCase() == file.hash!.toLowerCase() &&
              data['chunks'] is List) {
            allocated = math.min(file.size, await part.length());
          }
        }
      } on FileSystemException {
        // Missing or unreadable checkpoints receive no space credit.
      } on FormatException {
        // Invalid journals receive no space credit.
      }
    }
    required += file.size - allocated;
  }
  return required;
}

class ReceiveStorageRequirement {
  final String path;
  final int bytes;

  const ReceiveStorageRequirement(this.path, this.bytes);
}

class ReceiveStorageInfo {
  final int availableBytes;
  final String volume;

  const ReceiveStorageInfo(this.availableBytes, this.volume);
}

/// Requirements on the same volume must fit together, including checkpoints.
/// Unknown capacities remain subject to write-time error handling.
Future<bool> receiveStorageFits(
  Iterable<ReceiveStorageRequirement> requirements, {
  Future<ReceiveStorageInfo?> Function(String path)? lookup,
}) async {
  final byPath = <String, int>{};
  for (final requirement in requirements) {
    if (requirement.bytes > 0) byPath.update(requirement.path, (value) => value + requirement.bytes, ifAbsent: () => requirement.bytes);
  }
  final volumes = <String, ({int bytes, int available})>{};
  for (final entry in byPath.entries) {
    final info = await (lookup ?? getReceiveStorageInfo)(entry.key);
    if (info == null) continue;
    final previous = volumes[info.volume];
    volumes[info.volume] = (
      bytes: (previous?.bytes ?? 0) + entry.value,
      available: previous == null || info.availableBytes < previous.available ? info.availableBytes : previous.available,
    );
  }
  return volumes.values.every((volume) => volume.bytes <= volume.available);
}

Future<ReceiveStorageInfo?> getReceiveStorageInfo(String path) async {
  if (path.isEmpty || path.startsWith('content://')) return null;
  final MethodChannel channel;
  if (Platform.isAndroid) {
    channel = const MethodChannel('org.localsend.localsend_app/localsend');
  } else if (Platform.isIOS) {
    channel = const MethodChannel('ios-delegate-channel');
  } else {
    return null;
  }
  try {
    final info = await channel.invokeMapMethod<String, Object?>('receiveStorageInfo', {'path': path});
    final available = info?['available'];
    final volume = info?['volume'];
    if (available is! int || available < 0 || volume is! String || volume.isEmpty) return null;
    return ReceiveStorageInfo(available, volume);
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

/// Returns the currently available bytes for a directly accessible directory.
/// Document providers and platforms without a local capacity API can report
/// write failures at save time.
Future<int?> getAvailableReceiveBytes(String path) async {
  if (path.isEmpty || path.startsWith('content://')) {
    return null;
  }
  final MethodChannel channel;
  if (Platform.isAndroid) {
    channel = const MethodChannel('org.localsend.localsend_app/localsend');
  } else if (Platform.isIOS) {
    channel = const MethodChannel('ios-delegate-channel');
  } else {
    return null;
  }
  try {
    return await channel.invokeMethod<int>('availableReceiveBytes', {'path': path});
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}
