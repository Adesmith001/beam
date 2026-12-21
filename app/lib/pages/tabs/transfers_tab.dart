import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/progress_page.dart';
import 'package:localsend_app/pages/receive_history_page.dart';
import 'package:localsend_app/provider/file_transfer_provider.dart';
import 'package:localsend_app/provider/network/send_history_store.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

/// Shows live transfers above send history and persisted receive history.
class TransfersTab extends StatelessWidget {
  const TransfersTab({super.key});

  @override
  Widget build(BuildContext context) {
    final queued = context.watch(queuedSendProvider);
    final sends = context.watch(sendProvider).values.where((session) => !queued.any((job) => job.id == session.sessionId)).toList();
    final receive = context.watch(serverProvider)?.session;
    final progress = context.watch(fileTransferProvider);
    final sendHistory = context.watch(sendHistoryProvider).where((entry) => !sends.any((session) => session.sessionId == entry.id)).toList();

    final header = <Widget>[
      if (queued.isNotEmpty || sends.isNotEmpty || receive != null) ...[
        for (final job in queued)
          _TileMargin(
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.hourglass_bottom),
              title: Text(job.peer),
              subtitle: Text('${t.general.queue} · ${t.general.files}: ${job.fileCount}'),
              trailing: IconButton(
                tooltip: t.general.cancel,
                icon: const Icon(Icons.close),
                onPressed: () => context.ref.notifier(sendProvider).cancelQueuedSession(job.id),
              ),
            ),
          ),
        for (final session in sends)
          _TileMargin(
            child: _TransferTile(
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
          ),
        if (receive != null)
          _TileMargin(
            child: _TransferTile(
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
          ),
        const SizedBox(height: 12),
        const Divider(height: 1),
      ],
      if (sendHistory.isNotEmpty) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(5, 16, 5, 4),
          child: Text(t.beam.sendHistory, style: Theme.of(context).textTheme.titleMedium),
        ),
        for (final entry in sendHistory)
          _TileMargin(
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.history),
              title: Text(entry.peer),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${_historyStatus(entry.status)} · ${t.general.files}: ${entry.fileCount} · ${entry.totalBytes.asReadableFileSize}'),
                  if (entry.errorMessage != null)
                    Text(
                      entry.errorMessage!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Theme.of(context).colorScheme.error),
                    ),
                ],
              ),
              onTap: () => _showHistoryDetails(context, entry),
            ),
          ),
      ],
    ];

    return ReceiveHistoryPage(embedded: true, header: header);
  }

  static Future<void> _showHistoryDetails(BuildContext context, SendHistoryEntry entry) async {
    final retrySelected = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final finishedAt = DateTime.fromMillisecondsSinceEpoch(entry.finishedAt).toLocal();
        final dateLabel =
            '${finishedAt.year}-${finishedAt.month.toString().padLeft(2, '0')}-${finishedAt.day.toString().padLeft(2, '0')} '
            '${finishedAt.hour.toString().padLeft(2, '0')}:${finishedAt.minute.toString().padLeft(2, '0')}';
        final failed = entry.status != SessionStatus.finished;
        return AlertDialog(
          title: Text(entry.peer),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_historyStatus(entry.status), style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 12),
              Text('${t.general.files}: ${entry.fileCount} · ${entry.totalBytes.asReadableFileSize}'),
              const SizedBox(height: 4),
              Text(dateLabel, style: Theme.of(context).textTheme.bodySmall),
              if (entry.errorMessage != null) ...[
                const SizedBox(height: 12),
                Text(entry.errorMessage!, style: TextStyle(color: Theme.of(context).textTheme.bodySmall?.color)),
              ],
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(t.general.close)),
            if (failed)
              FilledButton.tonal(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(t.beam.retry),
              ),
          ],
        );
      },
    );
    if (retrySelected == true && context.mounted) {
      context.ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.send));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.retrySelectFiles(name: entry.peer))));
    }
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

class _TileMargin extends StatelessWidget {
  final Widget child;

  const _TileMargin({required this.child});

  @override
  Widget build(BuildContext context) {
    return Padding(padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 2), child: child);
  }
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
      contentPadding: EdgeInsets.zero,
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
