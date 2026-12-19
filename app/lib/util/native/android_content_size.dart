import 'package:flutter/services.dart';
import 'package:uri_content/uri_content.dart';

const _channel = MethodChannel('org.localsend.localsend_app/localsend');

/// Checks access and resolves an unknown size without retaining the file in memory.
Future<int> resolveAndroidContentSize(Uri uri, {int? knownSize}) async {
  if (uri.scheme != 'content') throw const FormatException('Invalid Android content URI');
  return await _channel.invokeMethod<int>('beamContentSize', {'uri': uri.toString()}) ??
      knownSize ??
      await UriContent().getContentStream(uri).fold<int>(0, (size, chunk) => size + chunk.length);
}
