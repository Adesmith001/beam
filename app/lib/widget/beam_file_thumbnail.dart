import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localsend_app/model/beam_file_operations.dart';
import 'package:localsend_app/model/beam_file_source.dart';
import 'package:localsend_app/util/native/android_beam_file_source.dart';
import 'package:localsend_app/util/native/ios_beam_file_source.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/util/file_path_helper.dart';

IconData beamFileIcon(BeamFileEntry entry) {
  if (entry.isDirectory) {
    return Icons.folder_outlined;
  }
  return switch (entry.name.guessFileType()) {
    FileType.image => Icons.image_outlined,
    FileType.video => Icons.movie_outlined,
    FileType.pdf => Icons.picture_as_pdf_outlined,
    _ => Icons.insert_drive_file_outlined,
  };
}

class BeamFileThumbnail extends StatefulWidget {
  final BeamFileSource source;
  final BeamFileEntry entry;

  const BeamFileThumbnail({required this.source, required this.entry, super.key});

  @override
  State<BeamFileThumbnail> createState() => _BeamFileThumbnailState();
}

class _BeamFileThumbnailState extends State<BeamFileThumbnail> {
  late Future<ImageProvider<Object>?> _image = _load();

  @override
  void didUpdateWidget(covariant BeamFileThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.id != widget.entry.id || oldWidget.entry.modified != widget.entry.modified || oldWidget.source != widget.source) {
      _image = _load();
    }
  }

  Future<ImageProvider<Object>?> _load() async {
    final source = widget.source;
    final entry = widget.entry;
    if (!entry.isAvailable || entry.isDirectory) {
      return null;
    }
    if (source is IosBeamPhotoSource) {
      final bytes = await source.loadThumbnail(entry);
      return bytes == null ? null : MemoryImage(bytes);
    }
    if (source is BeamFileOperations && entry.name.guessFileType() == FileType.image) {
      final file = File(await (source as BeamFileOperations).openPath(entry));
      return ResizeImage(FileImage(file), width: 256, height: 256, policy: ResizeImagePolicy.fit);
    }
    final bytes = await loadAndroidBeamThumbnail(source, entry);
    return bytes == null ? null : MemoryImage(bytes);
  }

  @override
  Widget build(BuildContext context) {
    final placeholder = Center(child: Icon(beamFileIcon(widget.entry), size: 32));
    return FutureBuilder<ImageProvider<Object>?>(
      future: _image,
      builder: (context, snapshot) {
        final image = snapshot.data;
        return image == null ? placeholder : Image(image: image, fit: BoxFit.contain, errorBuilder: (_, _, _) => placeholder);
      },
    );
  }
}
