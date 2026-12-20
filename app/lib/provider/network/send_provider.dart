import 'dart:async';
import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_folder_selection.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/send_mode.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/model/state/send/sending_file.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/progress_page.dart';
import 'package:localsend_app/pages/send_page.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/file_transfer_provider.dart';
import 'package:localsend_app/provider/http_provider.dart';
import 'package:localsend_app/provider/network/send_history_store.dart';
import 'package:localsend_app/provider/network/send_recovery_store.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/message_preview.dart';
import 'package:localsend_app/util/native/selected_file_availability.dart';
import 'package:localsend_app/widget/dialogs/pin_dialog.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/model/file_status.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/cancel.dart' as rust_cancel;
import 'package:localsend_isolates/rust/api/http.dart' as rust_http;
import 'package:localsend_isolates/rust/api/model.dart' as rust_model;
import 'package:localsend_isolates/util/file_hash.dart';
import 'package:localsend_isolates/util/rust.dart';
import 'package:localsend_isolates/util/sleep.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/addons.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uri_content/uri_content.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();
final _logger = Logger('Send');
final sendRecoveryPreferencesProvider = Provider<SharedPreferences?>((ref) => null);
final sendHistoryProvider = NotifierProvider<SendHistoryNotifier, List<SendHistoryEntry>>((ref) => SendHistoryNotifier());

class SendHistoryNotifier extends Notifier<List<SendHistoryEntry>> {
  @override
  List<SendHistoryEntry> init() {
    final preferences = ref.read(sendRecoveryPreferencesProvider);
    return preferences == null ? [] : SendHistoryStore(preferences).read();
  }

  void add(SendHistoryEntry entry) {
    state = [entry, ...state.where((existing) => existing.id != entry.id)].take(SendHistoryStore.maxEntries).toList();
  }
}

Future<void> _sendRecoverySaveQueue = Future.value();
Future<void> _sendHistorySaveQueue = Future.value();

class QueuedSend {
  final String id;
  final String peer;
  final int fileCount;

  const QueuedSend({required this.id, required this.peer, required this.fileCount});
}

final queuedSendProvider = NotifierProvider<QueuedSendNotifier, List<QueuedSend>>((ref) => QueuedSendNotifier());

class QueuedSendNotifier extends Notifier<List<QueuedSend>> {
  @override
  List<QueuedSend> init() => const [];

  void add(QueuedSend job) => state = [...state, job];

  void remove(String id) => state = state.where((job) => job.id != id).toList();

  void clear() => state = const [];
}

bool canResumeSend(SendSessionState session) =>
    (session.status == SessionStatus.paused || (session.status == SessionStatus.finishedWithErrors && session.remoteSessionId == null)) &&
    session.target.ip != null &&
    session.files.isNotEmpty &&
    session.files.values.every((file) => file.asset != null || file.path != null || file.bytes != null);

/// This provider manages sending files to other devices.
///
/// In contrast to [serverProvider], this provider does not manage a server.
/// Instead, it only does HTTP requests to other servers.
final sendProvider = NotifierProvider<SendNotifier, Map<String, SendSessionState>>(
  (ref) {
    return SendNotifier();
  },
  onChanged: (_, sessions, ref) {
    final preferences = ref.read(sendRecoveryPreferencesProvider);
    if (preferences == null) return;
    _sendRecoverySaveQueue = _sendRecoverySaveQueue
        .then((_) => SendRecoveryStore(preferences).save(sessions))
        .catchError((Object error, StackTrace stackTrace) => _logger.warning('Could not save send recovery', error, stackTrace));
  },
);

class SendNotifier extends Notifier<Map<String, SendSessionState>> {
  SendNotifier();

  Future<void> _sendTurn = Future.value();
  final _cancelledQueued = <String>{};
  final _beamSessionIds = <String>{};
  final _pausedSessionIds = <String>{};

  /// Cancel tokens of the running checksum calculations.
  /// Session ID -> Cancel token
  final _hashCancelTokens = <String, rust_cancel.RsCancellationToken>{};

  /// Cancel tokens of the running prepare-upload requests.
  /// Cancelling aborts the request, which tells the receiver that the sender
  /// is no longer waiting for a decision.
  /// Session ID -> Cancel token
  final _prepareUploadCancelTokens = <String, rust_cancel.RsCancellationToken>{};

  @override
  Map<String, SendSessionState> init() {
    final preferences = ref.read(sendRecoveryPreferencesProvider);
    return preferences == null ? {} : SendRecoveryStore(preferences).restore();
  }

  /// The debug observer stringifies the state on every change,
  /// so large file maps must be summarized to keep transfers responsive in debug mode.
  @override
  String describeState(Map<String, SendSessionState> state) {
    if (state.values.every((session) => session.files.length <= 10)) {
      return state.toString();
    }
    return state.map((sessionId, session) {
      if (session.files.length <= 10) {
        return MapEntry(sessionId, session.toString());
      }
      return MapEntry(
        sessionId,
        session.copyWith(files: {}).toString().replaceFirst('files: {}', 'files: <${session.files.length} files>'),
      );
    }).toString();
  }

  /// Reprepares an interrupted send with its original Beam transfer and file IDs.
  /// The receiver authenticates that ID against the certificate and manifest.
  Future<void> resumeSession(String sessionId) async {
    final session = state[sessionId];
    if (session == null || !canResumeSend(session) || ref.read(queuedSendProvider).any((job) => job.id == sessionId)) {
      return;
    }
    await startSession(
      target: session.target,
      files: const [],
      background: true,
      resumedSessionId: sessionId,
      resumedFiles: session.files,
    );
  }

  bool canPauseSession(String sessionId) => _beamSessionIds.contains(sessionId) && state[sessionId]?.status == SessionStatus.sending;

  void pauseSession(String sessionId) {
    final session = state[sessionId];
    if (session == null || !canPauseSession(sessionId)) return;
    _pausedSessionIds.add(sessionId);
    state = state.updateSession(
      sessionId: sessionId,
      state: (s) => s?.copyWith(status: SessionStatus.paused, errorMessage: null),
    );
    _cancelRunningRequests(session);
    TransferNotification.stop(sessionId);
  }

  /// Starts a session.
  /// If [background] is true, then the session closes itself on success and no pages will be open
  /// If [background] is false, then this method will open pages by itself and waits for user input to close the session.
  Future<void> startSession({
    required Device target,
    required List<CrossFile> files,
    required bool background,
    String? resumedSessionId,
    Map<String, SendingFile>? resumedFiles,
  }) async {
    final sessionId = resumedSessionId ?? _uuid.v4();
    final selectedFiles = resumedFiles == null ? [for (final file in files) (id: _uuid.v4(), file: file)] : null;
    if (selectedFiles != null) {
      state = state.updateSession(
        sessionId: sessionId,
        state: (_) => SendSessionState(
          sessionId: sessionId,
          remoteSessionId: null,
          background: background,
          status: SessionStatus.waiting,
          target: target,
          files: {
            for (final (:id, :file) in selectedFiles)
              id: SendingFile(
                file: FileDto(
                  id: id,
                  fileName: file.name,
                  size: file.size,
                  fileType: file.fileType,
                  hash: null,
                  preview: null,
                  metadata: file.lastModified != null || file.lastAccessed != null
                      ? FileMetadata(lastModified: file.lastModified, lastAccessed: file.lastAccessed)
                      : null,
                ),
                token: null,
                thumbnail: file.thumbnail,
                asset: file.asset,
                path: file.path,
                bytes: file.bytes,
                errorMessage: null,
              ),
          },
          hashedFileCount: 0,
          startTime: null,
          endTime: null,
          sendingTasks: [],
          errorMessage: null,
        ),
      );
    }
    final previousTurn = _sendTurn;
    final turnFinished = Completer<void>();
    _sendTurn = turnFinished.future;
    ref.notifier(queuedSendProvider).add(QueuedSend(id: sessionId, peer: target.alias, fileCount: resumedFiles?.length ?? files.length));
    try {
      await previousTurn;
      if (_cancelledQueued.remove(sessionId)) return;
      Map<String, SendingFile>? readyFiles = resumedFiles;
      var readySelection = selectedFiles;
      final sources = resumedFiles ?? state[sessionId]?.files;
      if (sources != null && sources.values.any((file) => file.asset != null || SendRecoveryStore.assetIdFromPath(file.path) != null)) {
        try {
          final reopened = await SendRecoveryStore.reopenAssets(sources);
          if (resumedFiles != null) {
            readyFiles = reopened;
          } else if (selectedFiles != null) {
            readySelection = [
              for (final selected in selectedFiles)
                (
                  id: selected.id,
                  file: selected.file.copyWith(asset: reopened[selected.id]!.asset, path: reopened[selected.id]!.path),
                ),
            ];
          }
        } catch (error) {
          state = state.updateSession(
            sessionId: sessionId,
            state: (current) => current?.copyWith(status: SessionStatus.finishedWithErrors, errorMessage: error.toString()),
          );
          return;
        }
      }
      if (_cancelledQueued.remove(sessionId) || state[sessionId] == null) return;
      ref.notifier(queuedSendProvider).remove(sessionId);
      await _runSession(
        target: target,
        files: files,
        background: background,
        sessionId: sessionId,
        resumedFiles: readyFiles,
        selectedFilesOverride: readySelection,
      );
    } finally {
      final completed = state[sessionId];
      if (completed != null &&
          const {
            SessionStatus.declined,
            SessionStatus.recipientBusy,
            SessionStatus.tooManyAttempts,
            SessionStatus.canceledBySender,
          }.contains(completed.status)) {
        _recordHistory(completed, completed.status);
      }
      ref.notifier(queuedSendProvider).remove(sessionId);
      turnFinished.complete();
    }
  }

  /// Removes a job that has not yet started contacting its receiver.
  void cancelQueuedSession(String sessionId) {
    if (!ref.read(queuedSendProvider).any((job) => job.id == sessionId)) return;
    final session = state[sessionId];
    if (session != null) {
      _recordHistory(session, SessionStatus.canceledBySender);
    }
    _cancelledQueued.add(sessionId);
    ref.notifier(queuedSendProvider).remove(sessionId);
    state = state.removeSession(ref, sessionId);
  }

  Future<void> _runSession({
    required Device target,
    required List<CrossFile> files,
    required bool background,
    required String sessionId,
    Map<String, SendingFile>? resumedFiles,
    List<({String id, CrossFile file})>? selectedFilesOverride,
  }) async {
    // Pinned to the device the user picked, so the request is not sent at all
    // if someone else answers on that address.
    final client = ref.read(httpProvider).pinnedTo(target.fingerprint);
    _pausedSessionIds.remove(sessionId);
    client.setBeamTransferId(transferId: sessionId);
    final createChecksums = ref.read(settingsProvider).createChecksums;
    final resumeHasHashes = resumedFiles?.values.any((file) => file.file.hash != null) ?? false;

    // The ids are assigned upfront, so the checksums calculated below
    // can be mapped back to the corresponding file.
    final selectedFiles =
        selectedFilesOverride ??
        [
          if (resumedFiles == null)
            for (final file in files) (id: _uuid.v4(), file: file)
          else
            for (final entry in resumedFiles.entries)
              (
                id: entry.key,
                file: CrossFile(
                  name: entry.value.file.fileName,
                  fileType: entry.value.file.fileType,
                  size: entry.value.file.size,
                  thumbnail: null,
                  asset: entry.value.asset,
                  path: entry.value.path,
                  bytes: entry.value.bytes,
                  lastModified: entry.value.file.metadata?.lastModified,
                  lastAccessed: entry.value.file.metadata?.lastAccessed,
                ),
              ),
        ];

    state = state.updateSession(
      sessionId: sessionId,
      state: (_) => SendSessionState(
        sessionId: sessionId,
        remoteSessionId: null,
        background: background,
        status: SessionStatus.waiting,
        target: target,
        files: {
          for (final (:id, :file) in selectedFiles)
            id: SendingFile(
              file:
                  resumedFiles?[id]?.file ??
                  FileDto(
                    id: id,
                    fileName: file.name,
                    size: file.size,
                    fileType: file.fileType,
                    hash: null,
                    // calculated below
                    preview: files.length == 1 && file.fileType == FileType.text ? createMessagePreview(file.bytes) : null,
                    metadata: file.lastModified != null || file.lastAccessed != null
                        ? FileMetadata(
                            lastModified: file.lastModified,
                            lastAccessed: file.lastAccessed,
                          )
                        : null,
                  ),
              token: null,
              thumbnail: file.thumbnail,
              asset: file.asset,
              path: file.path,
              bytes: file.bytes,
              errorMessage: null,
            ),
        },
        // Skipping the checksums marks all files as hashed, so the UI does not
        // show the checksum progress.
        hashedFileCount: createChecksums || resumeHasHashes ? 0 : selectedFiles.length,
        startTime: null,
        endTime: null,
        sendingTasks: [],
        errorMessage: null,
      ),
    );

    ref
        .notifier(fileTransferProvider)
        .setStatuses(
          sessionId: sessionId,
          statuses: {for (final f in selectedFiles) f.id: FileStatus.queue},
        );

    if (!background) {
      // ignore: use_build_context_synchronously, unawaited_futures
      Routerino.context.push(
        () => SendPage(showAppBar: false, closeSessionOnClose: true, sessionId: sessionId),
        transition: RouterinoTransition.fade(),
      );
    }

    final unavailable = await firstUnavailableSelectedFile(selectedFiles.map((entry) => entry.file));
    if (state[sessionId]?.status != SessionStatus.waiting) return;
    if (unavailable != null) {
      state = state.updateSession(
        sessionId: sessionId,
        state: (session) => session?.copyWith(
          status: SessionStatus.finishedWithErrors,
          errorMessage: '${unavailable.name}: ${t.beam.fileUnavailable}',
        ),
      );
      return;
    }

    // Calculate the checksums which are part of the request.
    // The files are read and hashed in Rust, one file after another.
    final hashes = <String, String>{};
    var beamSupported = false;
    if (target.https && target.ip != null) {
      try {
        beamSupported = await client.supportsBeamManifest(ip: target.ip!, port: target.port);
      } catch (error) {
        _logger.fine('Could not confirm Beam transfer support', error);
      }
    }
    if (state[sessionId] == null) return;
    if (beamSupported) {
      _beamSessionIds.add(sessionId);
    } else {
      _beamSessionIds.remove(sessionId);
    }
    if (beamSupported && !validBeamTransferPaths(selectedFiles.map((entry) => entry.file.name))) {
      _beamSessionIds.remove(sessionId);
      state = state.updateSession(
        sessionId: sessionId,
        state: (session) => session?.copyWith(status: SessionStatus.finishedWithErrors, errorMessage: t.beam.folderSelectionFailed),
      );
      return;
    }
    final shouldHashFiles = createChecksums || beamSupported || resumeHasHashes;
    if (state[sessionId] == null) {
      return;
    }
    if (shouldHashFiles) {
      if (!createChecksums) {
        state = state.updateSession(sessionId: sessionId, state: (session) => session?.copyWith(hashedFileCount: 0));
      }
      final hashCancelToken = rust_cancel.createCancellationToken();
      _hashCancelTokens[sessionId] = hashCancelToken;
      try {
        for (final (:id, :file) in selectedFiles) {
          try {
            hashes[id] = await calculateFileHash(
              path: file.path,
              bytes: file.bytes,
              cancelToken: hashCancelToken,
              onProgress: (bytes) {
                if (state[sessionId] == null) {
                  // session has been canceled while calculating the checksums
                  return;
                }
                ref
                    .notifier(fileTransferProvider)
                    .setProgress(
                      sessionId: sessionId,
                      fileId: id,
                      progress: file.size == 0 ? 1 : (bytes / file.size).clamp(0, 1),
                    );
              },
            );
            final previousHash = resumedFiles?[id]?.file.hash;
            if (previousHash != null && hashes[id] != previousHash) {
              state = state.updateSession(
                sessionId: sessionId,
                state: (s) => s?.copyWith(
                  status: SessionStatus.finishedWithErrors,
                  errorMessage: 'The source changed since this transfer started.',
                ),
              );
              return;
            }
          } catch (e) {
            if (state[sessionId] != null) {
              // Errors caused by the cancellation are not logged.
              _logger.warning('Could not calculate the checksum of ${file.name}', e);
              if (beamSupported || resumedFiles?[id]?.file.hash != null) {
                state = state.updateSession(
                  sessionId: sessionId,
                  state: (s) => s?.copyWith(
                    status: SessionStatus.finishedWithErrors,
                    errorMessage: 'Could not read ${file.name} to verify its contents.',
                  ),
                );
                return;
              }
            }
          }

          if (state[sessionId] == null) {
            // session has been canceled while calculating the checksums
            return;
          }

          // Also set for files whose hashing failed, so the progress bar stays
          // consistent with the files that are left.
          ref.notifier(fileTransferProvider).setProgress(sessionId: sessionId, fileId: id, progress: 1);
          state = state.updateSession(
            sessionId: sessionId,
            state: (s) => s?.copyWith(hashedFileCount: s.hashedFileCount + 1),
          );
        }
      } finally {
        _hashCancelTokens.remove(sessionId);
      }
    }

    final hashedState = state[sessionId];
    if (hashedState == null) {
      // session has been canceled while calculating the checksums
      return;
    }

    final requestState = hashedState.copyWith(
      files: hashedState.files.map(
        (id, sendingFile) => MapEntry(id, sendingFile.copyWith(file: sendingFile.file.withHash(hashes[id]))),
      ),
    );
    state = state.updateSession(
      sessionId: sessionId,
      state: (_) => requestState,
    );

    final originDevice = ref.read(deviceFullInfoProvider);
    final requestDto = rust_model.PrepareUploadRequestDto(
      info: rust_model.RegisterDto(
        alias: originDevice.alias,
        version: originDevice.version,
        deviceModel: originDevice.deviceModel,
        deviceType: originDevice.deviceType.toRust(),
        token: originDevice.fingerprint,
        port: originDevice.port,
        protocol: originDevice.https ? rust_model.ProtocolType.https : rust_model.ProtocolType.http,
        hasWebInterface: originDevice.download,
      ),
      files: {
        for (final entry in requestState.files.entries) entry.key: entry.value.file.toRust(),
      },
    );

    rust_http.PrepareUploadResult? response;
    bool invalidPin;
    bool retryBusy;
    var busyRetries = 0;
    bool pinFirstAttempt = true;

    String? pin;
    final prepareUploadCancelToken = rust_cancel.createCancellationToken();
    _prepareUploadCancelTokens[sessionId] = prepareUploadCancelToken;
    try {
      do {
        invalidPin = false;
        retryBusy = false;
        try {
          response = await client.prepareUpload(
            protocol: target.getProtocolType(),
            ip: target.ip!,
            port: target.port,
            payload: requestDto,
            // The peer is already verified during the TLS handshake by the
            // fingerprint the client is pinned to.
            publicKey: null,
            pin: pin,
            cancelToken: prepareUploadCancelToken,
          );
          // Every answered request is reported: a failure observed in the
          // meantime (e.g. while the PIN dialog was open) must be overwritten.
          _reportOutbound(target);
        } on rust_http.RsHttpClientError_StatusCode catch (e) {
          // Declined, busy, wrong PIN, ...: the peer answered, so it was reached.
          _reportOutbound(target);
          switch (e.status) {
            case 401:
              invalidPin = true;

              // wait until animation is finished
              await sleepAsync(500);
              if (state[sessionId] == null) {
                // session has been canceled in the meantime
                return;
              }

              pin = await showDialog<String>(
                context: Routerino.context, // ignore: use_build_context_synchronously
                builder: (_) => PinDialog(
                  obscureText: true,
                  showInvalidPin: !pinFirstAttempt,
                ),
              );

              pinFirstAttempt = false;

              if (state[sessionId] == null) {
                // session has been canceled while the dialog was open
                return;
              }

              if (pin == null) {
                state = state.updateSession(
                  sessionId: sessionId,
                  state: (s) => s?.copyWith(
                    status: SessionStatus.canceledBySender,
                  ),
                );
                return;
              }
              break;
            case 403:
              state = state.updateSession(
                sessionId: sessionId,
                state: (s) => s?.copyWith(
                  status: SessionStatus.declined,
                ),
              );
              return;
            case 409:
              if (beamSupported && resumedFiles != null && busyRetries < 5) {
                busyRetries++;
                retryBusy = true;
                await sleepAsync(200 * busyRetries);
                if (state[sessionId] == null) return;
                break;
              }
              state = state.updateSession(
                sessionId: sessionId,
                state: (s) => s?.copyWith(
                  status: SessionStatus.recipientBusy,
                ),
              );
              return;
            case 429:
              state = state.updateSession(
                sessionId: sessionId,
                state: (s) => s?.copyWith(
                  status: SessionStatus.tooManyAttempts,
                ),
              );
              return;
            default:
              state = state.updateSession(
                sessionId: sessionId,
                state: (s) => s?.copyWith(
                  status: SessionStatus.finishedWithErrors,
                  errorMessage: e.humanErrorMessage,
                ),
              );
              return;
          }
        } catch (e) {
          if (e is rust_http.RsHttpClientError_Unreachable) {
            // Only a request without any response says that the address
            // cannot be dialed; a canceled request does not.
            _reportOutbound(target, error: e.field0);
          } else if (e is rust_http.RsHttpClientError_Reqwest) {
            // The peer answered, its response just could not be read.
            _reportOutbound(target);
          }
          state = state.updateSession(
            sessionId: sessionId,
            state: (s) => s?.copyWith(
              status: SessionStatus.finishedWithErrors,
              errorMessage: e.humanErrorMessage,
            ),
          );
          return;
        }
      } while (invalidPin || retryBusy);
    } finally {
      _prepareUploadCancelTokens.remove(sessionId);
    }

    if (response == null) {
      return;
    }

    if (state[sessionId] == null) {
      // The session has been canceled locally while the response was on its way,
      // so the session the receiver just created must be canceled as well.
      final remoteSessionId = response.response?.sessionId;
      if (remoteSessionId != null) {
        unawaited(_notifyReceiverCancel(target, remoteSessionId));
      }
      return;
    }

    final Map<String, String> fileMap;
    if (response.statusCode == 204) {
      // Nothing selected
      // Interpret this as "Read and close"
      fileMap = {};
    } else {
      try {
        fileMap = response.response!.files;
        final remoteSessionId = response.response!.sessionId;
        state = state.updateSession(
          sessionId: sessionId,
          state: (s) => s?.copyWith(
            remoteSessionId: remoteSessionId,
          ),
        );
      } catch (e) {
        state = state.updateSession(
          sessionId: sessionId,
          state: (s) => s?.copyWith(
            status: SessionStatus.finishedWithErrors,
            errorMessage: e.humanErrorMessage,
          ),
        );
        return;
      }
    }

    if (fileMap.isEmpty) {
      // receiver has nothing selected
      state = state.updateSession(
        sessionId: sessionId,
        state: (s) => s?.copyWith(
          status: SessionStatus.finished,
        ),
      );

      if (state[sessionId]?.background == false) {
        // Pop back to the existing HomePage instead of pushing a new one:
        // a second HomePage attaches a second PageView to the shared PageController,
        // and removing routes without animation orphans a hero in flight.
        ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.send));
        ref.global.dispatch(NavigateAction.popUntilRoot());
      }

      closeSession(sessionId);
      return;
    }

    final sendingFiles = {
      for (final file in requestState.files.values)
        file.file.id: fileMap.containsKey(file.file.id) ? file.copyWith(token: fileMap[file.file.id]) : file,
    };

    // Recreate the transfer state: the hash progress is no longer needed and must not be
    // mistaken for upload progress, which starts at zero for every file.
    final transferNotifier = ref.notifier(fileTransferProvider);
    transferNotifier.removeSession(sessionId);
    transferNotifier.setStatuses(
      sessionId: sessionId,
      statuses: {for (final file in sendingFiles.values) file.file.id: file.token != null ? FileStatus.queue : FileStatus.skipped},
    );

    if (state[sessionId]?.background == false) {
      final background = ref.read(settingsProvider).sendMode == SendMode.multiple;

      unawaited(
        // ignore: use_build_context_synchronously
        Routerino.context
            .pushAndRemoveUntil(
              removeUntil: HomePage,
              transition: RouterinoTransition.fade(),
              // immediately is not possible: https://github.com/flutter/flutter/issues/121910
              builder: () => ProgressPage(
                showAppBar: background,
                closeSessionOnClose: !background,
                sessionId: sessionId,
              ),
            )
            .then((_) {
              if (background) {
                // The page was popped (e.g. backing out mid-transfer), so the session
                // runs in background again and is removed silently on success.
                setBackground(sessionId, true);
              }
            }),
      );
    }

    state = state.updateSession(
      sessionId: sessionId,
      state: (s) => s?.copyWith(
        status: SessionStatus.sending,
        files: sendingFiles,
      ),
    );
    if (state[sessionId]?.status != SessionStatus.sending) return;

    // Keep the process alive for the whole transfer. Started here, while the app is still in the
    // foreground, because Android 12+ rejects starting a foreground service from the background.
    TransferNotification.start(sessionId: sessionId, receiving: false);

    await _sendLoop(sessionId, sendingFiles);
  }

  /// Tells the discovery whether [target] could be reached at the address it
  /// was dialed at: without an [error] the address is marked as working in
  /// the outgoing direction, with one — the reason — as failed.
  /// Does nothing for a device without an address (WebRTC only).
  void _reportOutbound(Device target, {String? error}) {
    final ip = target.ip;
    if (ip == null) {
      return;
    }

    try {
      ref
          .redux(parentIsolateProvider)
          .dispatch(
            IsolateDiscoveryReportOutboundAction(
              fingerprint: target.fingerprint,
              channel: HttpChannel(host: ip, port: target.port, https: target.https),
              error: error,
            ),
          );
    } catch (e) {
      // Only diagnostics: must never fail the transfer.
      _logger.warning('Could not report the dialed address to the discovery', e);
    }
  }

  /// Reports the total session progress to the foreground service notification,
  /// so that it stays up to date while the app is minimized.
  void _updateForegroundServiceProgress(String sessionId) {
    if (!TransferNotification.shouldUpdate) {
      // Checked before the sum below because progress events arrive several times per second per file.
      return;
    }

    final session = state[sessionId];
    if (session == null) {
      return;
    }

    final transferNotifier = ref.read(fileTransferProvider);
    int currentBytes = 0;
    int totalBytes = 0;
    for (final sendingFile in session.files.values) {
      if (transferNotifier.getStatus(sessionId: sessionId, fileId: sendingFile.file.id) == FileStatus.skipped) {
        // not accepted by the receiver
        continue;
      }
      final size = sendingFile.file.size;
      totalBytes += size;
      currentBytes += (transferNotifier.getProgress(sessionId: sessionId, fileId: sendingFile.file.id) * size).round();
    }

    TransferNotification.update(
      sessionId: sessionId,
      currentBytes: currentBytes,
      totalBytes: totalBytes,
      startTime: session.startTime,
      endTime: session.endTime,
    );
  }

  Future<void> _sendLoop(String sessionId, Map<String, SendingFile> files) async {
    state = state.updateSession(
      sessionId: sessionId,
      state: (s) => s?.copyWith(startTime: DateTime.now().millisecondsSinceEpoch),
    );

    await _sendFiles(
      sessionId: sessionId,
      files: files.values.toList(),
    );

    _finish(sessionId: sessionId);
  }

  void _finish({required String sessionId}) {
    final sessionState = state[sessionId];
    if (sessionState == null) {
      return;
    }

    // The transfer is over, the process no longer needs to be kept alive for it.
    TransferNotification.stop(sessionId);

    if (sessionState.status == SessionStatus.paused) return;
    _beamSessionIds.remove(sessionId);

    if (state[sessionId]!.status != SessionStatus.sending) {
      _logger.info('Transfer was canceled.');
    } else {
      final hasError = ref.read(fileTransferProvider).getStatuses(sessionId).any((status) => status == FileStatus.failed);
      _recordHistory(sessionState, hasError ? SessionStatus.finishedWithErrors : SessionStatus.finished);
      if (!hasError && sessionState.background == true) {
        // close session because everything is fine and it is in background
        closeSession(sessionId);
        _logger.info('Transfer finished and session removed.');
      } else {
        // keep session alive when there are errors or currently in foreground
        state = state.updateSession(
          sessionId: sessionId,
          state: (s) => s?.copyWith(
            status: hasError ? SessionStatus.finishedWithErrors : SessionStatus.finished,
            endTime: DateTime.now().millisecondsSinceEpoch,
          ),
        );

        if (hasError) {
          _logger.info('Transfer finished with errors.');
        } else {
          _logger.info('Transfer finished successfully.');
        }
      }
    }
  }

  final uriContent = UriContent();

  /// Sends a single file. Currently only used to retry a failed file.
  Future<void> sendFile({
    required String sessionId,
    required SendingFile file,
    required bool isRetry,
  }) async {
    if (file.token == null) {
      return;
    }

    final status = state[sessionId]?.status;
    const allowedStates = {SessionStatus.sending, SessionStatus.finishedWithErrors};
    if (status == null || !allowedStates.contains(status)) {
      return;
    }

    if (isRetry) {
      _logger.info('Retrying ${file.file.fileName}');

      ref.notifier(fileTransferProvider).setStatus(sessionId: sessionId, fileId: file.file.id, status: FileStatus.queue);
      state = state.updateSession(
        sessionId: sessionId,
        state: (s) => s?.copyWith(
          status: SessionStatus.sending,
          files: s.files.map((key, value) {
            if (key == file.file.id) {
              return MapEntry(key, value.copyWith(errorMessage: null));
            }
            return MapEntry(key, value);
          }),
        ),
      );
    }

    await _sendFiles(
      sessionId: sessionId,
      files: [file],
    );

    if (isRetry) {
      if (state[sessionId] != null && ref.read(fileTransferProvider).getStatuses(sessionId).isFinishedOrError) {
        _finish(sessionId: sessionId);
      }
    }
  }

  /// Sends the given [files] as one isolate task.
  /// The isolate iterates through the list and reports the state of each file
  /// via [HttpUploadEvent]s.
  /// Files without a token (i.e. not selected by the receiver) are skipped.
  Future<void> _sendFiles({
    required String sessionId,
    required List<SendingFile> files,
  }) async {
    final sessionState = state[sessionId];
    if (sessionState == null) {
      return;
    }

    final uploadFiles = [
      for (final file in files)
        if (file.token != null)
          HttpUploadFile(
            remoteFileToken: file.token!,
            fileId: file.file.id,
            filePath: file.path,
            fileBytes: file.bytes,
            fileSize: file.file.size,
          ),
    ];

    if (uploadFiles.isEmpty) {
      return;
    }

    final taskResult = ref
        .redux(parentIsolateProvider)
        .dispatchTakeResult(
          IsolateHttpUploadFilesAction(
            localSessionId: sessionId,
            remoteSessionId: sessionState.remoteSessionId,
            files: uploadFiles,
            device: sessionState.target,
          ),
        );

    state = state.updateSession(
      sessionId: sessionId,
      state: (s) => s?.copyWith(
        sendingTasks: [
          ...?s.sendingTasks,
          SendingTask(
            taskId: taskResult.taskId,
          ),
        ],
      ),
    );

    try {
      await for (final event in taskResult.events) {
        switch (event) {
          case HttpUploadFileStartedEvent():
            _logger.info('Sending ${state[sessionId]?.files[event.fileId]?.file.fileName}');
            ref.notifier(fileTransferProvider).setStatus(sessionId: sessionId, fileId: event.fileId, status: FileStatus.sending);
          case HttpUploadFileProgressEvent():
            ref
                .notifier(fileTransferProvider)
                .setProgress(
                  sessionId: sessionId,
                  fileId: event.fileId,
                  progress: event.progress,
                );
            _updateForegroundServiceProgress(sessionId);
          case HttpUploadFileFinishedEvent():
            // set progress to 100% when successfully finished
            ref
                .notifier(fileTransferProvider)
                .setProgress(
                  sessionId: sessionId,
                  fileId: event.fileId,
                  progress: 1,
                );
            _updateForegroundServiceProgress(sessionId);
            ref.notifier(fileTransferProvider).setStatus(sessionId: sessionId, fileId: event.fileId, status: FileStatus.finished);
          case HttpUploadFileFailedEvent():
            _logger.warning('Error while sending file ${state[sessionId]?.files[event.fileId]?.file.fileName}: ${event.error}');
            ref.notifier(fileTransferProvider).setStatus(sessionId: sessionId, fileId: event.fileId, status: FileStatus.failed);
            state = state.updateSession(
              sessionId: sessionId,
              state: (s) => s?.withFileError(event.fileId, event.error),
            );
        }
      }
    } catch (e, st) {
      // the whole task failed, mark all files of this task that did not finish as failed
      _logger.warning('Error while sending files', e, st);
      final error = e.humanErrorMessage;
      final transferNotifier = ref.notifier(fileTransferProvider);
      final failedFileIds = uploadFiles
          .map((file) => file.fileId)
          .where((id) => const {FileStatus.queue, FileStatus.sending}.contains(transferNotifier.getStatus(sessionId: sessionId, fileId: id)))
          .toSet();
      transferNotifier.setStatuses(
        sessionId: sessionId,
        statuses: {for (final id in failedFileIds) id: FileStatus.failed},
      );
      state = state.updateSession(
        sessionId: sessionId,
        state: (s) => s?.copyWith(
          files: s.files.map((key, value) {
            if (failedFileIds.contains(key)) {
              return MapEntry(key, value.copyWith(errorMessage: error));
            }
            return MapEntry(key, value);
          }),
        ),
      );
    } finally {
      state = state.updateSession(
        sessionId: sessionId,
        state: (s) => s?.copyWith(
          sendingTasks: s.sendingTasks?.where((task) => task.taskId != taskResult.taskId).toList(),
        ),
      );
    }
  }

  /// Closes the send-session and sends a cancel event to the receiver.
  void cancelSession(String sessionId) {
    final sessionState = state[sessionId];
    if (sessionState == null) {
      return;
    }
    final remoteSessionId = sessionState.remoteSessionId;

    _cancelRunningRequests(sessionState);

    state = state.updateSession(
      sessionId: sessionId,
      state: (session) => session?.copyWith(status: SessionStatus.canceledBySender),
    );

    if (remoteSessionId == null) {
      closeSession(sessionId);
      return;
    }

    // notify the receiver
    unawaited(_notifyReceiverCancel(sessionState.target, remoteSessionId));

    // finally, close session locally
    closeSession(sessionId);
  }

  /// Tells [target] that its session [remoteSessionId] is canceled.
  /// Errors are only logged.
  Future<void> _notifyReceiverCancel(Device target, String remoteSessionId) async {
    try {
      await ref
          .read(httpProvider)
          .pinnedTo(target.fingerprint)
          .cancel(
            protocol: target.getProtocolType(),
            ip: target.ip!,
            port: target.port,
            sessionId: remoteSessionId,
          );
    } catch (e) {
      _logger.warning('Error while canceling session', e);
    }
  }

  void cancelSessionByReceiver(String sessionId) {
    final sessionState = state[sessionId];
    if (sessionState == null) {
      return;
    }
    _recordHistory(sessionState, SessionStatus.canceledByReceiver);
    TransferNotification.stop(sessionId);
    _cancelRunningRequests(sessionState);

    state = state.updateSession(
      sessionId: sessionId,
      state: (s) => s?.copyWith(
        status: SessionStatus.canceledByReceiver,
        endTime: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  void _cancelRunningRequests(SendSessionState state) {
    _hashCancelTokens.remove(state.sessionId)?.cancel();
    _prepareUploadCancelTokens.remove(state.sessionId)?.cancel();

    for (final task in state.sendingTasks ?? <SendingTask>[]) {
      ref
          .redux(parentIsolateProvider)
          .dispatch(
            IsolateHttpUploadCancelAction(
              taskId: task.taskId,
            ),
          );
    }
  }

  /// Leaves the waiting screen while retaining failures that can be retried.
  void leaveWaitingScreen(String sessionId) {
    final session = state[sessionId];
    if (session == null) return;
    if (session.status == SessionStatus.finishedWithErrors && canResumeSend(session)) {
      setBackground(sessionId, true);
    } else if (const {
      SessionStatus.finished,
      SessionStatus.finishedWithErrors,
      SessionStatus.declined,
      SessionStatus.recipientBusy,
      SessionStatus.tooManyAttempts,
      SessionStatus.canceledBySender,
      SessionStatus.canceledByReceiver,
    }.contains(session.status)) {
      if (session.status == SessionStatus.finishedWithErrors && session.remoteSessionId != null) {
        unawaited(_notifyReceiverCancel(session.target, session.remoteSessionId!));
      }
      closeSession(sessionId);
    } else {
      cancelSession(sessionId);
    }
  }

  void _recordHistory(SendSessionState session, SessionStatus status) {
    final preferences = ref.read(sendRecoveryPreferencesProvider);
    if (preferences == null || session.files.isEmpty) return;
    final entry = SendHistoryEntry.fromSession(session, status);
    ref.notifier(sendHistoryProvider).add(entry);
    _sendHistorySaveQueue = _sendHistorySaveQueue
        .then((_) => SendHistoryStore(preferences).record(entry))
        .catchError((Object error, StackTrace stackTrace) => _logger.warning('Could not save send history', error, stackTrace));
  }

  /// Closes the session
  void closeSession(String sessionId) {
    final sessionState = state[sessionId];
    if (sessionState == null) {
      return;
    }
    if (const {
      SessionStatus.finished,
      SessionStatus.finishedWithErrors,
      SessionStatus.canceledBySender,
      SessionStatus.canceledByReceiver,
    }.contains(sessionState.status)) {
      _recordHistory(sessionState, sessionState.status);
    }
    TransferNotification.stop(sessionId);
    _beamSessionIds.remove(sessionId);
    _pausedSessionIds.remove(sessionId);
    _hashCancelTokens.remove(sessionId)?.cancel();
    _prepareUploadCancelTokens.remove(sessionId)?.cancel();
    state = state.removeSession(ref, sessionId);
    if (sessionState.status == SessionStatus.finished && ref.read(settingsProvider).sendMode == SendMode.single) {
      // clear selected files
      ref.redux(selectedSendingFilesProvider).dispatch(ClearSelectionAction());
    }
  }

  void clearAllSessions() {
    _cancelledQueued.addAll(ref.read(queuedSendProvider).map((job) => job.id));
    ref.notifier(queuedSendProvider).clear();
    _beamSessionIds.clear();
    _pausedSessionIds.clear();
    for (final sessionId in state.keys) {
      TransferNotification.stop(sessionId);
    }
    for (final cancelToken in _hashCancelTokens.values) {
      cancelToken.cancel();
    }
    _hashCancelTokens.clear();
    for (final cancelToken in _prepareUploadCancelTokens.values) {
      cancelToken.cancel();
    }
    _prepareUploadCancelTokens.clear();
    state = {};
    ref.notifier(fileTransferProvider).removeAllSessions();
  }

  void setBackground(String sessionId, bool background) {
    state = state.updateSession(
      sessionId: sessionId,
      state: (s) => s?.copyWith(background: background),
    );
  }
}

extension on Map<String, SendSessionState> {
  Map<String, SendSessionState> updateSession({
    required String sessionId,
    required SendSessionState? Function(SendSessionState? old) state,
  }) {
    final newState = state(this[sessionId]);
    if (newState == null) {
      // no change
      return this;
    }
    return {
      ...this,
      sessionId: newState,
    };
  }

  Map<String, SendSessionState> removeSession(Ref ref, String sessionId) {
    ref.notifier(fileTransferProvider).removeSession(sessionId);
    return {...this}..remove(sessionId);
  }
}

extension on SendSessionState {
  SendSessionState withFileError(String fileId, String? errorMessage) {
    return copyWith(
      files: {...files}
        ..update(
          fileId,
          (file) => file.copyWith(
            errorMessage: errorMessage,
          ),
        ),
    );
  }
}
