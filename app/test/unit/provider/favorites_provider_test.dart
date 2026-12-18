import 'package:localsend_app/model/persistence/favorite_device.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

import '../../mocks.mocks.dart';

void main() {
  late MockPersistenceService persistenceService;

  setUp(() {
    persistenceService = MockPersistenceService();
  });

  test('Should add a favorite device', () async {
    final service = ReduxNotifier.test(
      redux: FavoritesService(persistenceService),
    );

    expect(service.state, []);

    final device = _createDevice('1');

    await service.dispatchAsync(AddFavoriteAction(device));

    expect(service.state, [device]);
    verify(persistenceService.setFavorites([device]));
  });

  test('Should update a favorite device', () async {
    final initialDevice = _createDevice('1', alias: 'A');
    final service = ReduxNotifier.test(
      redux: FavoritesService(persistenceService),
      initialState: [initialDevice],
    );

    // Sanity check
    expect(service.state, [initialDevice]);
    expect(service.state.first.alias, 'A');

    final updatedDevice = _createDevice('1', alias: 'B');
    await service.dispatchAsync(UpdateFavoriteAction(updatedDevice));

    expect(service.state, [updatedDevice]);
    expect(service.state.first.alias, 'B');
    verify(persistenceService.setFavorites([updatedDevice]));
  });

  test('Should not update a favorite device if unknown id', () async {
    final initialDevice = _createDevice('1', alias: 'A');
    final service = ReduxNotifier.test(
      redux: FavoritesService(persistenceService),
      initialState: [initialDevice],
    );

    // Sanity check
    expect(service.state, [initialDevice]);
    expect(service.state.first.alias, 'A');

    final updatedDevice = _createDevice('2', alias: 'B');
    await service.dispatchAsync(UpdateFavoriteAction(updatedDevice));

    expect(service.state, [initialDevice]);
    expect(service.state.first.alias, 'A');
    verifyNever(persistenceService.setFavorites(any));
  });

  test('Should delete favorite device', () async {
    final initialDevice = _createDevice('1', fingerprint: '111');
    final service = ReduxNotifier.test(
      redux: FavoritesService(persistenceService),
      initialState: [initialDevice],
    );

    // Sanity check
    expect(service.state, [initialDevice]);

    await service.dispatchAsync(RemoveFavoriteAction(deviceFingerprint: '111'));

    expect(service.state, []);
    verify(persistenceService.setFavorites([]));
  });

  test('Should not delete favorite device if unknown fingerprint', () async {
    final initialDevice = _createDevice('1', fingerprint: '111');
    final service = ReduxNotifier.test(
      redux: FavoritesService(persistenceService),
      initialState: [initialDevice],
    );

    // Sanity check
    expect(service.state, [initialDevice]);

    await service.dispatchAsync(RemoveFavoriteAction(deviceFingerprint: '222'));

    expect(service.state, [initialDevice]);
    verifyNever(persistenceService.setFavorites(any));
  });

  test('favorite privileges require a certificate-backed fingerprint', () {
    final favorite = _createDevice('1', fingerprint: 'verified');
    expect(findVerifiedFavorite([favorite], serverHttps: false, senderFingerprint: 'verified'), isNull);
    expect(findVerifiedFavorite([favorite], serverHttps: true, senderFingerprint: null), isNull);
    expect(findVerifiedFavorite([favorite], serverHttps: true, senderFingerprint: 'other'), isNull);
    expect(findVerifiedFavorite([favorite], serverHttps: true, senderFingerprint: 'verified'), favorite);
  });

  test('older saved favorites do not gain automatic receive permission', () {
    final favorite = FavoriteDevice.fromJson({
      'id': 'older',
      'fingerprint': 'CERT',
      'ip': '192.168.1.2',
      'port': 53317,
      'alias': 'Older favorite',
    });
    expect(favorite.autoAccept, isFalse);
    expect(favorite.copyWith(autoAccept: true).toJson()['autoAccept'], isTrue);
  });

  test('revocation applies only to the active sender with automatic permission', () {
    final trusted = _createDevice('trusted', fingerprint: 'CERT').copyWith(autoAccept: true);
    final other = _createDevice('other', fingerprint: 'OTHER').copyWith(autoAccept: true);
    expect(autoAcceptRevokedForSender([trusted, other], [other], 'CERT'), isTrue);
    expect(autoAcceptRevokedForSender([trusted, other], [trusted.copyWith(autoAccept: false), other], 'CERT'), isTrue);
    expect(autoAcceptRevokedForSender([trusted, other], [other], 'OTHER'), isFalse);
    expect(autoAcceptRevokedForSender([trusted], [trusted], 'CERT'), isFalse);
    expect(autoAcceptRevokedForSender([trusted], [], ''), isFalse);
  });
}

FavoriteDevice _createDevice(
  String id, {
  String fingerprint = '123',
  String alias = 'A',
}) {
  return FavoriteDevice(
    id: id,
    fingerprint: fingerprint,
    ip: '1.2.3.4',
    port: 123,
    alias: alias,
  );
}
