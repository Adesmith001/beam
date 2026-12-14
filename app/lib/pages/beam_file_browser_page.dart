import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';

class BeamFileBrowserPage extends StatefulWidget {
  final BeamFileSource source;
  final String? title;
  final String? notice;
  final Future<bool> Function(BeamFileEntry? folder)? onAuthorizeFolder;
  final String? Function(BeamFileEntry entry)? unavailableLabel;
  final String? Function(Object error)? errorLabel;

  const BeamFileBrowserPage({
    required this.source,
    this.title,
    this.notice,
    this.onAuthorizeFolder,
    this.unavailableLabel,
    this.errorLabel,
    super.key,
  });

  @override
  State<BeamFileBrowserPage> createState() => _BeamFileBrowserPageState();
}

class _BeamFileBrowserPageState extends State<BeamFileBrowserPage> {
  final _folders = <BeamFileEntry>[];
  late Future<List<BeamFileEntry>> _entries = widget.source.list();
  bool _busy = false;

  void _openFolder(BeamFileEntry folder) {
    setState(() {
      _folders.add(folder);
      _entries = widget.source.list(directoryId: folder.id);
    });
  }

  void _goUp() {
    setState(() {
      _folders.removeLast();
      _entries = widget.source.list(directoryId: _folders.lastOrNull?.id);
    });
  }

  void _reload() {
    setState(() => _entries = widget.source.list(directoryId: _folders.lastOrNull?.id));
  }

  Future<void> _select(BeamFileEntry entry) async {
    setState(() => _busy = true);
    try {
      final file = await widget.source.prepareSend(entry);
      if (mounted) {
        Navigator.of(context).pop(file);
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.errorLabel?.call(error) ?? t.beam.fileUnavailable)));
        _reload();
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _authorizeFolder([BeamFileEntry? folder]) async {
    final authorize = widget.onAuthorizeFolder;
    if (authorize == null || _busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      if (await authorize(folder) && mounted) {
        _folders.clear();
        _reload();
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.errorLabel?.call(error) ?? t.beam.folderUnavailable)));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final folder = _folders.lastOrNull;
    return PopScope<CrossFile>(
      canPop: folder == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _folders.isNotEmpty) {
          _goUp();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          leading: folder == null ? null : BackButton(onPressed: _goUp),
          title: Text(folder?.name ?? widget.title ?? t.beam.appFiles),
          actions: [
            if (widget.onAuthorizeFolder != null)
              IconButton(
                tooltip: t.beam.connectFolder,
                onPressed: _busy ? null : _authorizeFolder,
                icon: const Icon(Icons.add_link),
              ),
          ],
        ),
        body: Column(
          children: [
            if (widget.notice case final notice?)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                child: Text(notice),
              ),
            Expanded(child: _buildEntries(folder)),
          ],
        ),
      ),
    );
  }

  Widget _buildEntries(BeamFileEntry? folder) {
    final canAuthorize = widget.onAuthorizeFolder != null;
    return FutureBuilder<List<BeamFileEntry>>(
      future: _entries,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(widget.errorLabel?.call(snapshot.error!) ?? t.beam.folderUnavailable, textAlign: TextAlign.center),
                  TextButton(onPressed: _busy ? null : _reload, child: Text(t.beam.retry)),
                  if (canAuthorize && folder != null)
                    TextButton(onPressed: _busy ? null : () => _authorizeFolder(folder), child: Text(t.beam.reconnectFolder)),
                ],
              ),
            ),
          );
        }
        final entries = snapshot.requireData;
        if (entries.isEmpty) {
          return Center(child: Text(canAuthorize && folder == null ? t.beam.noConnectedFolders : t.beam.emptyFolder));
        }
        return ResponsiveListView.builder(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final entry = entries[index];
            final canReconnect = !entry.isAvailable && entry.isDirectory && canAuthorize;
            return ListTile(
              enabled: !_busy && (entry.isAvailable || canReconnect),
              leading: Icon(entry.isDirectory ? Icons.folder_outlined : Icons.insert_drive_file_outlined),
              title: Text(entry.name),
              subtitle: entry.isAvailable
                  ? (entry.size == null ? null : Text(entry.size!.asReadableFileSize))
                  : Text(canReconnect ? t.beam.reconnectFolder : widget.unavailableLabel?.call(entry) ?? t.beam.fileUnavailable),
              trailing: Icon(entry.isDirectory ? Icons.chevron_right : Icons.add),
              onTap: _busy
                  ? null
                  : canReconnect
                  ? () => _authorizeFolder(entry)
                  : !entry.isAvailable
                  ? null
                  : entry.isDirectory
                  ? () => _openFolder(entry)
                  : () async => _select(entry),
            );
          },
        );
      },
    );
  }
}
