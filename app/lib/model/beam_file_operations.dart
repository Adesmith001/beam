import 'package:localsend_app/model/beam_file_source.dart';

/// Mutations and native file paths exposed by an app-owned file source.
abstract interface class BeamFileOperations {
  /// A null directory ID refers to the source root.
  Future<void> createFolder(String? directoryId, String name);

  Future<void> rename(BeamFileEntry entry, String name);

  Future<void> copyInto(BeamFileEntry entry, String? directoryId);

  Future<void> moveInto(BeamFileEntry entry, String? directoryId);

  Future<void> delete(BeamFileEntry entry);

  /// Resolves a file for opening through the platform.
  Future<String> openPath(BeamFileEntry entry);
}
