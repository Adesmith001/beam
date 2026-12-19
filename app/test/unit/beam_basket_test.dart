import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/send_recovery_store.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the basket restores selection across container restarts', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    RefenaContainer createContainer() => RefenaContainer(
      observers: [SelectionPersistenceObserver()],
      overrides: [selectionPreferencesProvider.overrideWithValue(preferences)],
    );

    final first = createContainer();
    first.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: 'Old'));
    first.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: 'Beam'));
    await Future<void>.delayed(Duration.zero);
    final restored = createContainer();
    expect(restored.read(selectedSendingFilesProvider).map((file) => file.bytes).toList(), ['Old'.codeUnits, 'Beam'.codeUnits]);
  });

  test('the basket restores a photo by library ID instead of its temporary path', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    RefenaContainer createContainer() => RefenaContainer(
      observers: [SelectionPersistenceObserver()],
      overrides: [selectionPreferencesProvider.overrideWithValue(preferences)],
    );
    final first = createContainer();
    final asset = AssetEntity(id: 'photo:1', typeInt: 1, width: 1, height: 1);
    final photo = CrossFile(
      name: 'photo.jpg',
      fileType: FileType.image,
      size: 3,
      thumbnail: null,
      asset: asset,
      path: '/temporary/photo.jpg',
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await first.redux(selectedSendingFilesProvider).dispatchAsync(AddFilesAction(files: [photo, photo], converter: Future.value));
    expect(first.read(selectedSendingFilesProvider), hasLength(1));
    await Future<void>.delayed(Duration.zero);
    final restored = createContainer();
    final saved = restored.read(selectedSendingFilesProvider).single;
    expect(SendRecoveryStore.assetIdFromPath(saved.path), 'photo:1');
    expect(saved.asset, isNull);
    final reopened = await SendRecoveryStore.reopenSelectedAssets(
      [saved],
      lookup: (_) async => (entity: asset, path: '/new/photo.jpg', size: 3),
    );
    expect(reopened.single.path, '/new/photo.jpg');
    await expectLater(SendRecoveryStore.reopenSelectedAssets([saved], lookup: (_) async => null), throwsA(isA<FileSystemException>()));
  });
}
