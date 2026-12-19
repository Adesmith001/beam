import 'dart:io';

import 'package:flutter/services.dart';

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
