import 'package:localsend_app/model/persistence/favorite_device.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// This provider stores the list of favorite devices.
/// It automatically saves the list to the device's storage.
final favoritesProvider = ReduxProvider<FavoritesService, List<FavoriteDevice>>(
  (ref) => FavoritesService(ref.read(persistenceProvider)),
  onChanged: (previous, next, ref) {
    final session = ref.read(serverProvider)?.session;
    if (session == null || !autoAcceptRevokedForSender(previous, next, session.sender.fingerprint)) return;
    if (session.status == SessionStatus.waiting) {
      ref.notifier(serverProvider).declineFileRequest();
    } else if (session.status == SessionStatus.sending || session.status == SessionStatus.finishedWithErrors) {
      ref.notifier(serverProvider).cancelSession();
    }
  },
);

bool autoAcceptRevokedForSender(Iterable<FavoriteDevice> previous, Iterable<FavoriteDevice> next, String senderFingerprint) {
  if (senderFingerprint.isEmpty) return false;
  return previous.any((favorite) => favorite.fingerprint == senderFingerprint && favorite.autoAccept) &&
      !next.any((favorite) => favorite.fingerprint == senderFingerprint && favorite.autoAccept);
}

/// A favorite gains automatic receive privileges only when the server
/// authenticated the fingerprint with a TLS client certificate.
FavoriteDevice? findVerifiedFavorite(
  Iterable<FavoriteDevice> favorites, {
  required bool serverHttps,
  required String? senderFingerprint,
}) {
  if (!serverHttps || senderFingerprint == null) return null;
  for (final favorite in favorites) {
    if (favorite.fingerprint == senderFingerprint) return favorite;
  }
  return null;
}

class FavoritesService extends ReduxNotifier<List<FavoriteDevice>> {
  final PersistenceService _persistence;

  FavoritesService(this._persistence);

  @override
  List<FavoriteDevice> init() => _persistence.getFavorites();
}

/// Adds a favorite device.
class AddFavoriteAction extends AsyncReduxAction<FavoritesService, List<FavoriteDevice>> {
  final FavoriteDevice device;

  AddFavoriteAction(this.device);

  @override
  Future<List<FavoriteDevice>> reduce() async {
    final updated = List<FavoriteDevice>.unmodifiable([
      ...state,
      device,
    ]);
    await notifier._persistence.setFavorites(updated);
    return updated;
  }
}

/// Updates a favorite device.
class UpdateFavoriteAction extends AsyncReduxAction<FavoritesService, List<FavoriteDevice>> {
  final FavoriteDevice device;

  UpdateFavoriteAction(this.device);

  @override
  Future<List<FavoriteDevice>> reduce() async {
    final index = state.indexWhere((e) => e.id == device.id);
    if (index == -1) {
      // Unknown device
      await Future.microtask(() {});
      return state;
    }
    final updated = List<FavoriteDevice>.unmodifiable(
      <FavoriteDevice>[
        ...state,
      ]..replaceRange(index, index + 1, [device]),
    );
    await notifier._persistence.setFavorites(updated);
    return updated;
  }
}

/// Removes a favorite device.
class RemoveFavoriteAction extends AsyncReduxAction<FavoritesService, List<FavoriteDevice>> {
  final String deviceFingerprint;

  RemoveFavoriteAction({
    required this.deviceFingerprint,
  });

  @override
  Future<List<FavoriteDevice>> reduce() async {
    final index = state.indexWhere((e) => e.fingerprint == deviceFingerprint);
    if (index == -1) {
      // Unknown device
      return state;
    }
    final updated = List<FavoriteDevice>.unmodifiable(
      <FavoriteDevice>[
        ...state,
      ]..removeAt(index),
    );
    await notifier._persistence.setFavorites(updated);
    return updated;
  }
}
