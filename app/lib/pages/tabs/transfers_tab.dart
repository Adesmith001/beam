import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/pages/progress_page.dart';
import 'package:localsend_app/pages/receive_history_page.dart';
import 'package:localsend_app/provider/file_transfer_provider.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

/// Shows live transfers above the persisted receive history.
class TransfersTab extends StatelessWidget {
  const TransfersTab({super.key});

  @override
  Widget build(BuildContext context) {
    final queued = context.watch(queuedSendProvider);
    final sends = context.watch(sendProvider).values.where((session) => !queued.any((job) => job.id == session.sessionId)).toList();
    final receive = context.watch(serverProvider)?.session;
    final progress = context.watch(fileTransferProvider);
    final sendHistory = context.watch(sendHistoryProvider).where((entry) => !sends.any((session) => session.sessionId == entry.id)).toList();

    return Column(
      children: [
        if (queued.isNotEmpty || sends.isNotEmpty || receive != null)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 280),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final job in queued)
                  ListTile(
                    leading: const Icon(Icons.hourglass_bottom),
                    title: Text(job.peer),
                    subtitle: Text('${t.general.queue} · ${t.general.files}: ${job.fileCount}'),
                    trailing: IconButton(
                      tooltip: t.general.cancel,
                      icon: const Icon(Icons.close),
                      onPressed: () => context.ref.notifier(sendProvider).cancelQueuedSession(job.id),
                    ),
                  ),
                for (final session in sends)
                  _TransferTile(
                    sessionId: session.sessionId,
                    peer: session.target.alias,
                    title: t.progressPage.titleSending,
                    sending: true,
                    status: session.status,
                    canResume: canResumeSend(session),
                    canPause: context.ref.notifier(sendProvider).canPauseSession(session.sessionId),
                    error: session.status == SessionStatus.paused
                        ? null
                        : session.errorMessage ?? (session.files.values.map((file) => file.errorMessage).whereType<String>().firstOrNull),
                    progress: _progress(
                      progress,
                      session.sessionId,
                      [
                        for (final file in session.files.values)
                          if (file.token != null) (file.file.id, file.file.size),
                      ],
                    ),
                  ),
                if (receive != null)
                  _TransferTile(
                    sessionId: receive.sessionId,
                    peer: receive.senderAlias,
                    title: t.progressPage.titleReceiving,
                    sending: false,
                    status: receive.status,
                    progress: _progress(
                      progress,
                      receive.sessionId,
                      [
                        for (final file in receive.files.values)
                          if (file.desiredName != null) (file.file.id, file.file.size),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        if (sendHistory.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 200),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final entry in sendHistory)
                  ListTile(
                    leading: const Icon(Icons.history),
                    title: Text(entry.peer),
                    subtitle: Text('${_historyStatus(entry.status)} · ${t.general.files}: ${entry.fileCount}'),
                  ),
              ],
            ),
          ),
        const Expanded(child: ReceiveHistoryPage(embedded: true)),
      ],
    );
  }

  static double? _progress(FileTransferNotifier notifier, String sessionId, List<(String, int)> files) {
    if (files.isEmpty) return null;
    final total = files.fold<int>(0, (sum, file) => sum + file.$2);
    if (total == 0) {
      return files.fold<double>(0, (sum, file) => sum + notifier.getProgress(sessionId: sessionId, fileId: file.$1)) / files.length;
    }
    return files.fold<double>(0, (sum, file) => sum + file.$2 * notifier.getProgress(sessionId: sessionId, fileId: file.$1)) / total;
  }

  static String _historyStatus(SessionStatus status) => switch (status) {
    SessionStatus.finished => t.general.finished,
    SessionStatus.finishedWithErrors => t.progressPage.total.title.finishedError,
    SessionStatus.canceledBySender => t.progressPage.total.title.canceledSender,
    SessionStatus.canceledByReceiver => t.progressPage.total.title.canceledReceiver,
    SessionStatus.declined => t.sendPage.rejected,
    SessionStatus.recipientBusy => t.sendPage.busy,
    SessionStatus.tooManyAttempts => t.sendPage.tooManyAttempts,
    _ => t.general.finished,
  };
}

class _TransferTile extends StatelessWidget {
  final String sessionId;
  final String peer;
  final String title;
  final bool sending;
  final SessionStatus status;
  final bool canResume;
  final bool canPause;
  final String? error;
  final double? progress;

  const _TransferTile({
    required this.sessionId,
    required this.peer,
    required this.title,
    required this.sending,
    required this.status,
    this.canResume = false,
    this.canPause = false,
    this.error,
    required this.progress,
  });

  @override
  Widget build(BuildContext context) {
    final statusText = switch (status) {
      SessionStatus.waiting => t.sendPage.waiting,
      SessionStatus.sending => title,
      SessionStatus.paused => t.beam.paused,
      SessionStatus.finished => t.general.finished,
      SessionStatus.finishedWithErrors => t.progressPage.total.title.finishedError,
      SessionStatus.canceledBySender => t.progressPage.total.title.canceledSender,
      SessionStatus.canceledByReceiver => t.progressPage.total.title.canceledReceiver,
      SessionStatus.declined => t.sendPage.rejected,
      SessionStatus.recipientBusy => t.sendPage.busy,
      SessionStatus.tooManyAttempts => t.sendPage.tooManyAttempts,
    };
    return ListTile(
      leading: Icon(sending ? Icons.upload_file : Icons.download),
      title: Text(peer),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(statusText),
          if (error != null) Text(error!, maxLines: 2, overflow: TextOverflow.ellipsis),
          if (progress != null) LinearProgressIndicator(value: progress!.clamp(0, 1), semanticsLabel: statusText),
        ],
      ),
      trailing: sending && status == SessionStatus.paused
          ? Wrap(
              children: [
                IconButton(
                  tooltip: t.beam.resume,
                  icon: const Icon(Icons.play_arrow),
                  onPressed: () => context.ref.notifier(sendProvider).resumeSession(sessionId),
                ),
                IconButton(
                  tooltip: t.general.cancel,
                  icon: const Icon(Icons.close),
                  onPressed: () => context.ref.notifier(sendProvider).cancelSession(sessionId),
                ),
              ],
            )
          : canResume
          ? IconButton(
              tooltip: status == SessionStatus.paused ? t.beam.resume : t.beam.retry,
              icon: const Icon(Icons.refresh),
              onPressed: () => context.ref.notifier(sendProvider).resumeSession(sessionId),
            )
          : canPause
          ? Wrap(
              children: [
                IconButton(
                  tooltip: t.beam.pause,
                  icon: const Icon(Icons.pause),
                  onPressed: () => context.ref.notifier(sendProvider).pauseSession(sessionId),
                ),
                IconButton(
                  tooltip: t.general.cancel,
                  icon: const Icon(Icons.close),
                  onPressed: () => context.ref.notifier(sendProvider).cancelSession(sessionId),
                ),
              ],
            )
          : sending && (status == SessionStatus.waiting || status == SessionStatus.sending)
          ? IconButton(
              tooltip: t.general.cancel,
              icon: const Icon(Icons.close),
              onPressed: () => context.ref.notifier(sendProvider).cancelSession(sessionId),
            )
          : !sending && status == SessionStatus.sending
          ? IconButton(
              tooltip: t.general.cancel,
              icon: const Icon(Icons.close),
              onPressed: () {
                if (context.ref.read(serverProvider)?.session?.sessionId == sessionId) {
                  context.ref.notifier(serverProvider).cancelSession();
                }
              },
            )
          : null,
      onTap: status == SessionStatus.waiting
          ? null
          : () => context.push(() => ProgressPage(showAppBar: true, closeSessionOnClose: false, sessionId: sessionId)),
    );
  }
}
