import 'dart:io';

import 'package:flutter/services.dart';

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
