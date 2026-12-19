import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/ios_staging_cleanup.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:path/path.dart' as path;

void main() {
  late Directory support;
  late Directory staging;
  final now = DateTime.utc(2026, 1, 20);

  setUp(() async {
    support = await Directory.systemTemp.createTemp('beam-ios-cleanup-test-');
    staging = await Directory(path.join(support.path, 'beam-ios-staging')).create();
  });
  tearDown(() => support.delete(recursive: true));

  Future<File> staged(String id, {bool old = true}) async {
    final file = await File(path.join(staging.path, 'beam-00000000-0000-0000-0000-$id.txt')).writeAsString('data');
    await file.setLastModified(old ? now.subtract(const Duration(days: 8)) : now);
    return file;
  }

  test('removes old orphans but preserves basket, recovery, recent and unrelated files', () async {
    final orphan = await staged('000000000001');
    final basket = await staged('000000000002');
    final recovery = await staged('000000000003');
    final recent = await staged('000000000004', old: false);
    final unrelated = await File(path.join(staging.path, 'notes.txt')).writeAsString('keep');
    await unrelated.setLastModified(now.subtract(const Duration(days: 8)));

    final removed = await pruneUnusedIosStaging(
      support: support,
      basketRecords: [
        CrossFile(
          name: 'basket.txt',
          fileType: FileType.other,
          size: 4,
          thumbnail: null,
          asset: null,
          path: basket.path,
          bytes: null,
          lastModified: null,
          lastAccessed: null,
        ).serialize(),
      ],
      recoveryRecords: [
        jsonEncode({
          'version': 1,
          'files': [
            {'path': recovery.path},
          ],
        }),
      ],
      now: now,
      lastActivity: (file) async => (await file.stat()).modified,
    );
    expect(removed, 1);
    expect(await orphan.exists(), isFalse);
    expect(await basket.exists(), isTrue);
    expect(await recovery.exists(), isTrue);
    expect(await recent.exists(), isTrue);
    expect(await unrelated.exists(), isTrue);
  });

  test('leaves files alone when persisted records are malformed or use an unknown version', () async {
    final orphan = await staged('000000000001');
    for (final records in [
      (basket: ['bad json'], recovery: <String>[]),
      (
        basket: <String>[],
        recovery: [
          jsonEncode({'version': 2, 'files': []}),
        ],
      ),
      (
        basket: <String>[],
        recovery: [
          jsonEncode({'version': 1, 'files': 'invalid'}),
        ],
      ),
    ]) {
      expect(
        await pruneUnusedIosStaging(
          support: support,
          basketRecords: records.basket,
          recoveryRecords: records.recovery,
          now: now,
          lastActivity: (file) async => (await file.stat()).modified,
        ),
        0,
      );
      expect(await orphan.exists(), isTrue);
    }
  });

  test('keeps a newly staged copy even when it has an old modification time', () async {
    final current = DateTime.now();
    final fresh = await staged('000000000001');
    await fresh.setLastModified(current.subtract(const Duration(days: 90)));
    final removed = await pruneUnusedIosStaging(
      support: support,
      basketRecords: const [],
      recoveryRecords: const [],
      now: current.add(const Duration(hours: 1)),
    );
    expect(removed, 0);
    expect(await fresh.exists(), isTrue);
  });
}
