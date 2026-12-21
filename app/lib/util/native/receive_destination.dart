import 'package:flutter/foundation.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/util/native/android_beam_file_source.dart';
import 'package:localsend_app/util/native/ios_beam_file_source.dart';
import 'package:localsend_app/util/native/macos_channel.dart' as macos_channel;
import 'package:localsend_app/util/native/pick_directory_path.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_isolates/util/content_uri_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Lets the user pick a receive folder with durable write access.
///
/// - Android (SDK 26+): Storage Access Framework tree with persisted read/write
///   grants, so files and subfolders are written through SAF `content://` URIs.
/// - iOS: folder picker whose security-scoped bookmark is activated and kept
///   open while Beam receives; returns a filesystem path.
/// - Desktop: folder selector, persisting security-scoped bookmark on macOS.
///
/// Returns null when the user cancels.
Future<String?> pickReceiveDestinationFolder() async {
  if (checkPlatform([TargetPlatform.android])) {
    final sdk = RefenaScope.defaultRef.read(deviceRawInfoProvider).androidSdkInt ?? 0;
    if (sdk >= 26) {
      return await pickAndroidBeamTreeUri();
    }
    return await pickDirectoryPath();
  }

  if (checkPlatform([TargetPlatform.iOS])) {
    final folder = await pickIosBeamFolder();
    if (folder == null) {
      return null;
    }
    return await activateIosBeamReceiveFolder(folder.id);
  }

  final directory = await pickDirectoryPath();
  if (directory != null && checkPlatform([TargetPlatform.macOS])) {
    await macos_channel.persistDestinationFolderAccess(directory);
  }
  return directory;
}

/// Formats a receive destination for display, hiding opaque SAF tree URIs.
String describeReceiveDestination(String? destination, String defaultLabel) {
  if (destination == null || destination.isEmpty) return defaultLabel;
  if (destination.startsWith('content://')) {
    return ContentUriHelper.describeDirectoryUri(destination);
  }
  return destination;
}
