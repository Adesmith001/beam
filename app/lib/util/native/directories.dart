import 'dart:io' show Directory, FileSystemException, Platform;

import 'package:flutter/foundation.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart' as path;

/// Returns Beam's own files, separate from a desktop user's Documents folder.
Future<Directory> getBeamAppFilesDirectory() async {
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
    case TargetPlatform.iOS:
      return path.getApplicationDocumentsDirectory();
    case TargetPlatform.linux:
    case TargetPlatform.macOS:
    case TargetPlatform.windows:
    case TargetPlatform.fuchsia:
      final support = await path.getApplicationSupportDirectory();
      return Directory(p.join(support.path, 'Files')).create(recursive: true);
  }
}

Future<String> getDefaultDestinationDirectory() async {
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
      return await getDownloadsDirectoryAndroid() ?? '/storage/emulated/0/Download';
    case TargetPlatform.iOS:
      return (await path.getApplicationDocumentsDirectory()).path;
    case TargetPlatform.linux:
    case TargetPlatform.macOS:
    case TargetPlatform.windows:
    case TargetPlatform.fuchsia:
      var downloadDir = await path.getDownloadsDirectory();
      if (downloadDir == null) {
        if (defaultTargetPlatform == TargetPlatform.windows) {
          downloadDir = Directory('${Platform.environment['HOMEPATH']}/Downloads');
          if (!downloadDir.existsSync()) {
            downloadDir = Directory(Platform.environment['HOMEPATH']!);
          }
        } else {
          downloadDir = Directory('${Platform.environment['HOME']}/Downloads');
          if (!downloadDir.existsSync()) {
            downloadDir = Directory(Platform.environment['HOME']!);
          }
        }
      }
      try {
        // Downloads may be a link, including the macOS sandbox Downloads folder.
        return (await downloadDir.resolveSymbolicLinks()).replaceAll('\\', '/');
      } on FileSystemException {
        // Keep the path from the platform provider if it cannot be resolved.
      }
      return downloadDir.path.replaceAll('\\', '/');
  }
}

Future<String> getCacheDirectory() async {
  final dir = await path.getTemporaryDirectory();
  await dir.create(recursive: true);
  return dir.path;
}

/// Checkpoints must outlive a process restart and must not live in an OS cache.
Future<String> getBeamCheckpointDirectory() async {
  final support = await path.getApplicationSupportDirectory();
  final directory = Directory(p.join(support.path, 'beam', 'checkpoints'));
  await directory.create(recursive: true);
  return directory.path;
}
