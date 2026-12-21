import 'dart:async';
import 'dart:io' show Platform;

import 'package:dart_mappable/dart_mappable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_displaymode/flutter_displaymode.dart';
import 'package:localsend_app/config/refena.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/gen/assets.gen.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/whats_new_page.dart';
import 'package:localsend_app/provider/animation_provider.dart';
import 'package:localsend_app/provider/app_arguments_provider.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/send_recovery_store.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
// [FOSS_REMOVE_START]
import 'package:localsend_app/provider/purchase_provider.dart';
// [FOSS_REMOVE_END]
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/provider/tv_provider.dart';
import 'package:localsend_app/provider/version_provider.dart';
import 'package:localsend_app/provider/whats_new_provider.dart';
import 'package:localsend_app/provider/window_dimensions_provider.dart';
import 'package:localsend_app/util/beam_deep_link.dart';
import 'package:localsend_app/util/changelog.dart';
import 'package:localsend_app/util/i18n.dart';
import 'package:localsend_app/util/native/android_beam_file_source.dart';
import 'package:localsend_app/util/native/autostart_helper.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/context_menu_helper.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/util/native/device_info_helper.dart';
import 'package:localsend_app/util/native/exit_helper.dart';
import 'package:localsend_app/util/native/macos_channel.dart';
import 'package:localsend_app/util/native/mobile_staging_cleanup.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/util/native/tray_helper.dart';
import 'package:localsend_app/util/notification_strings.dart';
import 'package:localsend_app/util/ui/dynamic_colors.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/dialogs/local_network_dialog.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/model/dto/multicast_dto.dart';
import 'package:localsend_isolates/rust/api/logging.dart' as rust_logging;
import 'package:localsend_isolates/util/logger.dart';
import 'package:localsend_isolates/util/rust_init.dart';
import 'package:localsend_isolates/util/show_instance.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:logging/logging.dart';
import 'package:marionette_flutter/marionette_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/addons.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:share_handler/share_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

final _logger = Logger('Init');

/// Will be called before the MaterialApp started
Future<RefenaContainer> preInit(List<String> args) async {
  if (kDebugMode) {
    // Lets the Marionette MCP server drive the app (tap, scroll, screenshot).
    MarionetteBinding.ensureInitialized();
  } else {
    WidgetsFlutterBinding.ensureInitialized();
  }

  initLogger(args.contains('-v') || args.contains('--verbose') ? Level.ALL : Level.INFO);

  if (checkPlatform([TargetPlatform.linux])) {
    try {
      cacheWaylandStatus(await isWaylandDisplay());
    } catch (e) {
      _logger.warning('Reading display backend failed; using session type: $e');
    }
  }

  MapperContainer.globals.use(const FileDtoMapper());

  await initRustLib();

  if (kDebugMode) {
    try {
      await rust_logging.enableDebugLogging();
    } catch (e) {
      _logger.warning('Enabling debug logging failed', e);
    }
  }

  final dynamicColors = await getDynamicColors();

  final persistenceService = await PersistenceService.initialize(
    supportsDynamicColors: dynamicColors != null,
  );

  if (persistenceService.isFirstAppStart && !persistenceService.isPortableMode()) {
    await enableContextMenu();
  }

  await initI18n();

  TransferNotification.init(notificationStrings);

  bool startHidden = false;
  if (checkPlatformIsDesktop()) {
    // Check if this app is already open and let it "show up".
    // If this is the case, then exit the current instance.

    final handedOver = await notifyRunningInstance(
      securityContext: persistenceService.getSecurityContext(),
      port: persistenceService.getPort(),
      https: persistenceService.isHttps(),
      showToken: persistenceService.getShowToken(),
      args: args,
    );
    if (handedOver) {
      await exitApp(); // Another instance does exist
    }

    // initialize tray AFTER i18n has been initialized
    try {
      await initTray();
    } catch (e) {
      _logger.warning('Initializing tray failed: $e');
    }

    // initialize size and position
    await WindowManager.instance.ensureInitialized();
    if (checkPlatformIsNotWaylandDesktop()) {
      await windowManager.setAlwaysOnTop(persistenceService.getAlwaysOnTop());
    }
    await WindowDimensionsController(persistenceService).initDimensionsConfiguration();
    if (args.contains(startHiddenFlag)) {
      // keep this app hidden
      startHidden = true;
    } else if (defaultTargetPlatform == TargetPlatform.macOS) {
      startHidden = await isLaunchedAsLoginItem() && await getLaunchAtLoginMinimized();
    }

    if (startHidden) {
      unawaited(hideToTray());
    } else {
      unawaited(showFromTray());
    }

    if (defaultTargetPlatform == TargetPlatform.macOS) {
      await setupStatusBar();
    }
  }

  setDefaultRouteTransition();

  final sendRecoveryPreferences = await SharedPreferences.getInstance();
  if (!kIsWeb && (Platform.isIOS || Platform.isAndroid)) {
    try {
      await pruneUnusedMobileStaging(
        support: Platform.isIOS ? await getApplicationSupportDirectory() : (await getAndroidBeamStagingRoot()).parent,
        directoryName: Platform.isIOS ? 'beam-ios-staging' : 'beam-android-staging',
        basketRecords: sendRecoveryPreferences.getStringList(selectionBasketKey) ?? const [],
        recoveryRecords: sendRecoveryPreferences.getStringList(SendRecoveryStore.key) ?? const [],
      );
    } catch (error, stackTrace) {
      _logger.warning('Could not clean old mobile staging files', error, stackTrace);
    }
  }

  final container = RefenaContainer(
    observers: [
      if (kDebugMode) CustomRefenaObserver(),
      SelectionPersistenceObserver(),
    ],
    overrides: [
      persistenceProvider.overrideWithValue(persistenceService),
      sendRecoveryPreferencesProvider.overrideWithValue(sendRecoveryPreferences),
      selectionPreferencesProvider.overrideWithValue(sendRecoveryPreferences),
      deviceRawInfoProvider.overrideWithValue(await getDeviceInfo()),
      appArgumentsProvider.overrideWithValue(args),
      tvProvider.overrideWithValue(await checkIfTv()),
      dynamicColorsProvider.overrideWithValue(dynamicColors),
      sleepProvider.overrideWithInitialState((ref) => startHidden),
    ],
    platformHint: RefenaScope.getPlatformHint(), // help Refena know the correct platform
  );

  // compatibility for Routerino. TODO: Remove Routerino
  Routerino.navigatorKey = container.read(navigationProvider).key;

  // initialize multi-threading
  await container.set(
    parentIsolateProvider.overrideWithNotifier((ref) {
      final settings = ref.read(settingsProvider);
      return IsolateController(
        initialState: ParentIsolateState.initial(
          SyncState(
            rootIsolateToken: RootIsolateToken.instance!,
            securityContext: persistenceService.getSecurityContext(),
            deviceInfo: ref.read(deviceInfoProvider),
            alias: settings.alias,
            port: settings.port,
            networkWhitelist: settings.networkWhitelist,
            networkBlacklist: settings.networkBlacklist,
            protocol: settings.https ? ProtocolType.https : ProtocolType.http,
            multicastGroup: settings.multicastGroup,
            discoveryTimeout: settings.discoveryTimeout,
            serverRunning: true,
            download: false,
            discoverable: settings.discoverable,
          ),
        ),
      );
    }),
  );

  await container.redux(parentIsolateProvider).dispatchAsync(IsolateSetupAction());

  return container;
}

StreamSubscription? _sharedMediaSubscription;

/// Will be called when home page has been initialized
Future<void> postInit(BuildContext context, Ref ref, bool appStart) async {
  await updateSystemOverlayStyle(context);

  if (checkPlatform([TargetPlatform.android])) {
    // On some TVs, requesting a high refresh rate can trigger HDMI resync and blank the display when entering or leaving the app.
    // https://github.com/localsend/localsend/issues/3452
    if (!ref.read(tvProvider)) {
      try {
        await FlutterDisplayMode.setHighRefreshRate();
      } catch (e) {
        _logger.warning('Setting high refresh rate failed', e);
      }
    }

    // Android 17+ blocks multicast discovery and LAN connections until this permission is granted,
    // so ask before the server and discovery start.
    final localNetworkGranted = await requestLocalNetworkPermissionAndroid();
    if (!localNetworkGranted) {
      _logger.warning('Local network permission denied. Discovery and transfers may not work.');
      if (context.mounted) {
        await context.pushBottomSheet(() => const LocalNetworkDialog());
      }
    }
  }

  try {
    await ref.notifier(serverProvider).startServerFromSettings();
  } catch (e) {
    if (context.mounted) {
      context.showSnackBar(e.toString());
    }
  }

  try {
    ref.redux(nearbyDevicesProvider).dispatchAsync(StartDiscoveryListener()); // ignore: unawaited_futures
  } catch (e) {
    _logger.warning('Starting discovery listener failed', e);
  }

  // ignore: dead_code
  if (webRTCEnabled) {
    ref.redux(signalingProvider).dispatch(SetupSignalingConnection());
  }

  if (appStart) {
    if (context.mounted && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS)) {
      initBeamInvitationDeepLinks(context);
    }
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      // handle dropped files
      pendingFilesStream.listen((files) async {
        await ref.global.dispatchAsync(
          HandleAppStartArgumentsAction(
            args: files,
          ),
        );
      });

      // handle dropped strings
      pendingStringsStream.listen((pendingStrings) {
        final links = pendingStrings.where(isBeamInvitationUrl).toList();
        for (final string in pendingStrings) {
          if (!isBeamInvitationUrl(string)) {
            ref.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: string));
          }
        }
        if (links.length != pendingStrings.length) {
          ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.send));
        }
        if (links.isNotEmpty) {
          final navigatorContext = ref.read(navigationProvider).key.currentContext;
          if (navigatorContext != null && navigatorContext.mounted) {
            unawaited(handleBeamDeepLinks(links, navigatorContext));
          }
        }
      });

      await setupMethodCallHandler();
    } else {
      final args = ref.read(appArgumentsProvider);
      await ref.global.dispatchAsync(
        HandleAppStartArgumentsAction(
          args: args,
        ),
      );
    }
  }

  if (checkPlatformCanReceiveShareIntent()) {
    final shareHandler = ShareHandlerPlatform.instance;

    void reportShareError(Object error, StackTrace stackTrace) {
      _logger.warning('Could not import shared content', error, stackTrace);
      if (context.mounted) context.showSnackBar(t.beam.fileUnavailable);
    }

    if (appStart) {
      try {
        final initialSharedPayload = await shareHandler.getInitialSharedMedia();
        if (initialSharedPayload != null) {
          await ref.global.dispatchAsync(_HandleShareIntentAction(payload: initialSharedPayload, onError: reportShareError));
          await shareHandler.resetInitialSharedMedia();
        }
      } catch (error, stackTrace) {
        // The pending payload may still be needed on a later launch.
        reportShareError(error, stackTrace);
      }
    }

    _sharedMediaSubscription?.cancel(); // ignore: unawaited_futures
    _sharedMediaSubscription = shareHandler.sharedMediaStream.listen((SharedMedia payload) async {
      try {
        await ref.global.dispatchAsync(_HandleShareIntentAction(payload: payload, onError: reportShareError));
      } catch (error, stackTrace) {
        reportShareError(error, stackTrace);
      }
    }, onError: (Object error, StackTrace stackTrace) => reportShareError(error, stackTrace));

    if (checkPlatform([TargetPlatform.android])) {
      // Both messages above travel through the same messenger in order, so the stream is
      // guaranteed to be attached natively before MainActivity replays held-back intents.
      await flushPendingShareIntentsAndroid();
    }
  }

  final version = (await ref.future(versionProvider)).version;
  if (!ref.read(persistenceProvider).isFirstAppStart) {
    final lastVersion = ref.read(persistenceProvider).getWhatsNew();
    WhatsNewPage? whatsNew = WhatsNewPage.fromLastVersion(lastVersion: lastVersion);
    if (whatsNew != null) {
      // ignore: unawaited_futures
      ref.global.dispatchAsync(NavigateAction.push(whatsNew));
    } else if (lastVersion != null && isNewerVersion(version, lastVersion)) {
      final releases = parseChangelog(await rootBundle.loadString(Assets.changelog));
      final release = releases.where((release) => release.version == version).firstOrNull;
      if (release != null) {
        // Without a dedicated page, a banner in the receive tab is less intrusive than a popup.
        ref.notifier(whatsNewBannerProvider).setState((_) => release);
      }
    }
  }

  await ref.read(persistenceProvider).setWhatsNew(version);

  // [FOSS_REMOVE_START]
  if (checkPlatformSupportPayment()) {
    // ignore: unawaited_futures
    ref.redux(purchaseProvider).dispatchAsync(InitPurchaseStream());
  }
  // [FOSS_REMOVE_END]
}

class _HandleShareIntentAction extends AsyncGlobalAction {
  final SharedMedia payload;
  final void Function(Object, StackTrace) onError;

  _HandleShareIntentAction({
    required this.payload,
    required this.onError,
  });

  @override
  Future<void> reduce() async {
    final message = payload.content;
    final attachments = payload.attachments?.where((a) => a != null).cast<SharedAttachment>().toList() ?? <SharedAttachment>[];
    if (message != null && isBeamInvitationUrl(message)) {
      final navigatorContext = ref.read(navigationProvider).key.currentContext;
      if (navigatorContext != null) {
        await handleBeamDeepLinks([message], navigatorContext);
      }
    } else if (message != null && message.trim().isNotEmpty) {
      ref.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: message));
    }
    await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsyncTakeResult(
          AddFilesBestEffortAction(
            files: attachments,
            converter: CrossFileConverters.convertSharedAttachment,
            onError: onError,
          ),
        );

    ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.send));
  }
}
