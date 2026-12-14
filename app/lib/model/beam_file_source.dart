import 'package:localsend_app/model/cross_file.dart';

class BeamFileEntry {
  /// A source-specific identifier. The browser treats this as opaque.
  final String id;
  final String name;
  final bool isDirectory;
  final bool isAvailable;
  final int? size;
  final DateTime? modified;

  const BeamFileEntry({
    required this.id,
    required this.name,
    required this.isDirectory,
    this.isAvailable = true,
    this.size,
    this.modified,
  });
}

abstract interface class BeamFileSource {
  /// Lists the source root when [directoryId] is null.
  Future<List<BeamFileEntry>> list({String? directoryId});

  Stream<List<int>> openRead(BeamFileEntry entry);

  /// Supplies the existing transport with a path, a provider handle, or a staged file.
  Future<CrossFile> prepareSend(BeamFileEntry entry);
}
