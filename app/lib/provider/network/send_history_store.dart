import 'dart:convert';

import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _logger = Logger('SendHistory');

/// A bounded, source-free record of a completed send.
class SendHistoryEntry {
  final String id;
  final String peer;
  final SessionStatus status;
  final int fileCount;
  final int totalBytes;
  final int finishedAt;

  const SendHistoryEntry({
    required this.id,
    required this.peer,
    required this.status,
    required this.fileCount,
    required this.totalBytes,
    required this.finishedAt,
  });

  factory SendHistoryEntry.fromSession(SendSessionState session, SessionStatus status) => SendHistoryEntry(
    id: session.sessionId,
    peer: session.target.alias,
    status: status,
    fileCount: session.files.length,
    totalBytes: session.files.values.fold(0, (sum, file) => sum + file.file.size),
    finishedAt: DateTime.now().millisecondsSinceEpoch,
  );

  factory SendHistoryEntry.fromJson(Map<String, dynamic> json) => SendHistoryEntry(
    id: json['id'] as String,
    peer: json['peer'] as String,
    status: SessionStatus.values.byName(json['status'] as String),
    fileCount: json['fileCount'] as int,
    totalBytes: json['totalBytes'] as int,
    finishedAt: json['finishedAt'] as int,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'peer': peer,
    'status': status.name,
    'fileCount': fileCount,
    'totalBytes': totalBytes,
    'finishedAt': finishedAt,
  };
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
