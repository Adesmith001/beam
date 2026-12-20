import 'dart:io';

import 'package:flutter/services.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/send_recovery_store.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

/// Checks whether a selected source remains accessible and has its selected size.
/// Providers that do not report a size remain eligible for streaming.
Future<bool> selectedFileAvailable(CrossFile file) async {
  final path = file.path;
  try {
    final assetId = file.asset?.id ?? SendRecoveryStore.assetIdFromPath(path);
    if (assetId != null) return await AssetEntity.fromId(assetId) != null;
    if (path == null) return file.bytes != null && file.bytes!.length == file.size;
    if (path.startsWith('content://')) {
      final size = await const MethodChannel('org.localsend.localsend_app/localsend').invokeMethod<int>('beamContentSize', {'uri': path});
      return size == null || size == file.size;
    }
    final stat = await File(path).stat();
    return stat.type == FileSystemEntityType.file && stat.size == file.size;
  } catch (_) {
    return false;
  }
}

/// Returns the first inaccessible source, retaining the caller's selection unchanged.
Future<CrossFile?> firstUnavailableSelectedFile(Iterable<CrossFile> files) async {
  for (final file in files) {
    if (!await selectedFileAvailable(file)) return file;
  }
  return null;
}
