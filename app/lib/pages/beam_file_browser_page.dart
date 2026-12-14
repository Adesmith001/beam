import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';

class BeamFileBrowserPage extends StatefulWidget {
  final BeamFileSource source;

  const BeamFileBrowserPage({required this.source, super.key});

  @override
  State<BeamFileBrowserPage> createState() => _BeamFileBrowserPageState();
}

class _BeamFileBrowserPageState extends State<BeamFileBrowserPage> {
  final _folders = <BeamFileEntry>[];
  late Future<List<BeamFileEntry>> _entries = widget.source.list();
  bool _preparing = false;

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
    setState(() => _preparing = true);
    try {
      final file = await widget.source.prepareSend(entry);
      if (mounted) {
        Navigator.of(context).pop(file);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.fileUnavailable)));
        _reload();
      }
    } finally {
      if (mounted) {
        setState(() => _preparing = false);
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
          title: Text(folder?.name ?? t.beam.appFiles),
        ),
        body: FutureBuilder<List<BeamFileEntry>>(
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
                      Text(t.beam.folderUnavailable, textAlign: TextAlign.center),
                      TextButton(onPressed: _reload, child: Text(t.beam.retry)),
                    ],
                  ),
                ),
              );
            }
            final entries = snapshot.requireData;
            if (entries.isEmpty) {
              return Center(child: Text(t.beam.emptyFolder));
            }
            return ResponsiveListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              itemCount: entries.length,
              itemBuilder: (context, index) {
                final entry = entries[index];
                return ListTile(
                  enabled: entry.isAvailable && !_preparing,
                  leading: Icon(entry.isDirectory ? Icons.folder_outlined : Icons.insert_drive_file_outlined),
                  title: Text(entry.name),
                  subtitle: entry.isAvailable ? (entry.size == null ? null : Text(entry.size!.asReadableFileSize)) : Text(t.beam.fileUnavailable),
                  trailing: Icon(entry.isDirectory ? Icons.chevron_right : Icons.add),
                  onTap: !entry.isAvailable || _preparing
                      ? null
                      : entry.isDirectory
                      ? () => _openFolder(entry)
                      : () async => _select(entry),
                );
              },
            );
          },
        ),
      ),
    );
  }
}
