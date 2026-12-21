import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _logger = Logger('SendHistory');

/// A bounded, source-free record of a finished or canceled send.
class SendHistoryEntry {
  final String id;
  final String peer;
  final SessionStatus status;
  final int fileCount;
  final int totalBytes;
  final int finishedAt;

  /// Optional human-readable failure reason, stripped of paths and tokens.
  final String? errorMessage;

  const SendHistoryEntry({
    required this.id,
    required this.peer,
    required this.status,
    required this.fileCount,
    required this.totalBytes,
    required this.finishedAt,
    this.errorMessage,
  });

  factory SendHistoryEntry.fromSession(SendSessionState session, SessionStatus status) => SendHistoryEntry(
    id: session.sessionId,
    peer: session.target.alias,
    status: status,
    fileCount: session.files.length,
    totalBytes: session.files.values.fold(0, (sum, file) => sum + file.file.size),
    finishedAt: DateTime.now().millisecondsSinceEpoch,
    errorMessage: sanitizeErrorMessage(
      session.errorMessage ?? session.files.values.map((file) => file.errorMessage).whereType<String>().firstOrNull,
      session.files.values.map((file) => file.path),
    ),
  );

  factory SendHistoryEntry.fromJson(Map<String, dynamic> json) => SendHistoryEntry(
    id: json['id'] as String,
    peer: json['peer'] as String,
    status: SessionStatus.values.byName(json['status'] as String),
    fileCount: json['fileCount'] as int,
    totalBytes: json['totalBytes'] as int,
    finishedAt: json['finishedAt'] as int,
    errorMessage: json['errorMessage'] is String ? sanitizeErrorMessage(json['errorMessage'] as String, const []) : null,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'peer': peer,
    'status': status.name,
    'fileCount': fileCount,
    'totalBytes': totalBytes,
    'finishedAt': finishedAt,
    if (errorMessage != null) 'errorMessage': errorMessage,
  };
}

/// Removes known source paths and tokens from a message and caps its length.
String? sanitizeErrorMessage(String? message, Iterable<String?> paths) {
  if (message == null || message.trim().isEmpty) return null;
  var clean = message;
  for (final path in paths) {
    if (path != null && path.isNotEmpty && clean.contains(path)) {
      clean = clean.replaceAll(path, '<file>');
    }
  }
  clean = clean.replaceAll(RegExp(r'content://[^\s]+'), '<uri>');
  // Also redact absolute paths that were not known upfront (e.g. messages
  // read back from storage): a slash that starts a path after whitespace or
  // punctuation, never the slashes inside URLs ("://") or "HTTP/2"-style tokens.
  clean = clean.replaceAll(RegExp(r'(?<![:\w/])/\S+'), '<path>');
  return clean.length > 300 ? clean.substring(0, 300) : clean;
}

class SendHistoryStore {
  static const key = 'beam.sendHistory.v1';
  static const maxEntries = 30;

  final SharedPreferences preferences;

  const SendHistoryStore(this.preferences);

  List<SendHistoryEntry> read() {
    final entries = <SendHistoryEntry>[];
    for (final raw in preferences.getStringList(key) ?? const <String>[]) {
      try {
        entries.add(SendHistoryEntry.fromJson(jsonDecode(raw) as Map<String, dynamic>));
      } catch (error) {
        _logger.warning('Could not read send history entry', error);
      }
    }
    return entries;
  }

  Future<void> record(SendHistoryEntry entry) async {
    final entries = [entry, ...read().where((existing) => existing.id != entry.id)].take(maxEntries);
    await preferences.setStringList(key, [for (final value in entries) jsonEncode(value.toJson())]);
  }
}
