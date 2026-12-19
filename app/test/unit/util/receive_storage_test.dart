import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/receive_storage.dart';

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
}
