import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/receive_storage.dart';
import 'package:path/path.dart' as path;

void main() {
  test('combines destination and checkpoint requirements on the same volume', () async {
    final requirements = [const ReceiveStorageRequirement('/destination', 60), const ReceiveStorageRequirement('/checkpoint', 50)];
    expect(
      await receiveStorageFits(requirements, lookup: (_) async => const ReceiveStorageInfo(100, 'shared')),
      isFalse,
    );
    expect(
      await receiveStorageFits(requirements, lookup: (_) async => const ReceiveStorageInfo(110, 'shared')),
      isTrue,
    );
  });

  test('checks separate volumes independently and permits unknown provider capacities', () async {
    final requirements = [
      const ReceiveStorageRequirement('/destination', 60),
      const ReceiveStorageRequirement('/checkpoint', 50),
      const ReceiveStorageRequirement('content://provider/folder', 1000),
    ];
    expect(
      await receiveStorageFits(
        requirements,
        lookup: (path) async => switch (path) {
          '/destination' => const ReceiveStorageInfo(60, 'destination'),
          '/checkpoint' => const ReceiveStorageInfo(50, 'checkpoint'),
          _ => null,
        },
      ),
      isTrue,
    );
  });

  test('combines repeated paths and uses the lowest reported capacity for a volume', () async {
    final requirements = [
      const ReceiveStorageRequirement('/one', 30),
      const ReceiveStorageRequirement('/one', 20),
      const ReceiveStorageRequirement('/two', 30),
      const ReceiveStorageRequirement('/ignored', 0),
    ];
    final calls = <String>[];
    final fits = await receiveStorageFits(
      requirements,
      lookup: (path) async {
        calls.add(path);
        return ReceiveStorageInfo(path == '/one' ? 100 : 79, 'shared');
      },
    );
    expect(fits, isFalse);
    expect(calls, ['/one', '/two']);
  });

  test('counts only additional checkpoint space for matching resumable files', () async {
    final root = await Directory.systemTemp.createTemp('beam-checkpoint-space-');
    addTearDown(() => root.delete(recursive: true));
    const transfer = '9f968005-ccbb-4707-b637-8e48d8c86870';
    const digest = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    Future<void> createCheckpoint(String id, int bytes, {String hash = digest}) async {
      final key = sha256.convert(utf8.encode('$transfer:$id')).toString();
      await File(path.join(root.path, '$key.part')).writeAsBytes(List.filled(bytes, 1));
      await File(path.join(root.path, '$key.json')).writeAsString(
        jsonEncode({'version': 1, 'transferId': transfer, 'fileId': id, 'totalSize': 10, 'sha256': hash, 'chunks': []}),
      );
    }

    await createCheckpoint('partial', 6);
    await createCheckpoint('wrong-hash', 8, hash: 'different');
    final bytes = await additionalCheckpointBytes(root, transfer, [
      (id: 'partial', size: 10, hash: digest),
      (id: 'wrong-hash', size: 10, hash: digest),
      (id: 'missing', size: 10, hash: digest),
    ]);
    expect(bytes, 24);
  });

  test('does not credit a malformed or incomplete checkpoint', () async {
    final root = await Directory.systemTemp.createTemp('beam-checkpoint-space-');
    addTearDown(() => root.delete(recursive: true));
    const transfer = '9f968005-ccbb-4707-b637-8e48d8c86870';
    const digest = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    final key = sha256.convert(utf8.encode('$transfer:file')).toString();
    await File(path.join(root.path, '$key.json')).writeAsString('invalid');
    await File(path.join(root.path, '$key.part')).writeAsBytes([1, 2, 3]);
    expect(await additionalCheckpointBytes(root, transfer, [(id: 'file', size: 10, hash: digest)]), 10);
  });
}
