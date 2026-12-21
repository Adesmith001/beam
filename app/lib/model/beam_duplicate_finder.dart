import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:localsend_app/model/beam_file_index.dart';
import 'package:localsend_app/model/beam_file_operations.dart';
import 'package:localsend_app/model/beam_file_source.dart';

class BeamDuplicateGroup {
  final int size;
  final List<BeamIndexedFile> files;

  const BeamDuplicateGroup({required this.size, required this.files});

  int get recoverableBytes => size * (files.length - 1);
}

class BeamDuplicateScanResult {
  final List<BeamDuplicateGroup> groups;
  final int candidateCount;
  final int hashedCount;
  final int unreadableCount;
  final int unknownSizeCount;
  final bool cancelled;

  const BeamDuplicateScanResult({
    required this.groups,
    required this.candidateCount,
    required this.hashedCount,
    required this.unreadableCount,
    required this.unknownSizeCount,
    required this.cancelled,
  });
}

class BeamDuplicateCleanupResult {
  final List<BeamIndexedFile> deleted;
  final int failedCount;

  const BeamDuplicateCleanupResult({required this.deleted, required this.failedCount});

  int get deletedCount => deleted.length;

  int get deletedBytes => deleted.fold(0, (sum, file) {
    final size = file.entry.size;
    return sum + (size == null || size < 0 ? 0 : size);
  });
}

class _ScanCancelled implements Exception {}

/// Reads only files with a matching indexed size and hashes them as streams.
/// Results are snapshots: callers should refresh the index before another scan.
class BeamDuplicateFinder {
  final Map<String, BeamFileSource> sources;

  const BeamDuplicateFinder(this.sources);

  /// Deletes only copies belonging to a source that supports file deletion
  /// ([BeamFileOperations], i.e. Beam's own app files). SAF connected folders,
  /// bookmarked iOS folders and MediaStore items are never deleted.
  Future<BeamDuplicateCleanupResult> deleteCopies(Iterable<BeamIndexedFile> copies) async {
    final deleted = <BeamIndexedFile>[];
    var failedCount = 0;
    final done = <String>{};
    for (final file in copies) {
      final identity = '${file.sourceId}\u0000${file.entry.id}';
      if (!done.add(identity)) continue;
      final source = sources[file.sourceId];
      final BeamFileOperations? deletable = source is BeamFileOperations ? source : null;
      if (deletable == null || file.entry.isDirectory || !file.entry.isAvailable) {
        failedCount++;
        continue;
      }
      try {
        await deletable.delete(file.entry);
        deleted.add(file);
      } catch (_) {
        failedCount++;
      }
    }
    return BeamDuplicateCleanupResult(deleted: List.unmodifiable(deleted), failedCount: failedCount);
  }

  Future<BeamDuplicateScanResult> scan(
    Iterable<BeamIndexedFile> indexedFiles, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) async {
    final bySize = <int, List<BeamIndexedFile>>{};
    var unknownSizeCount = 0;
    for (final file in indexedFiles) {
      if (file.entry.isDirectory) continue;
      final size = file.entry.size;
      if (size == null || size < 0) {
        unknownSizeCount++;
      } else {
        bySize.putIfAbsent(size, () => []).add(file);
      }
    }
    final candidates = [
      for (final group in bySize.values)
        if (group.length > 1) ...group,
    ];
    final byContent = <(int, String), List<BeamIndexedFile>>{};
    var hashedCount = 0;
    var unreadableCount = 0;
    var completed = 0;
    onProgress?.call(0, candidates.length);
    try {
      for (final file in candidates) {
        if (isCancelled?.call() == true) throw _ScanCancelled();
        final source = sources[file.sourceId];
        if (source == null) {
          unreadableCount++;
        } else {
          final digest = await _hash(source, file.entry, isCancelled);
          if (digest == null) {
            unreadableCount++;
          } else {
            hashedCount++;
            byContent.putIfAbsent((file.entry.size!, digest), () => []).add(file);
          }
        }
        onProgress?.call(++completed, candidates.length);
      }
    } on _ScanCancelled {
      return BeamDuplicateScanResult(
        groups: const [],
        candidateCount: candidates.length,
        hashedCount: hashedCount,
        unreadableCount: unreadableCount,
        unknownSizeCount: unknownSizeCount,
        cancelled: true,
      );
    }
    final groups = [
      for (final entry in byContent.entries)
        if (entry.value.length > 1) BeamDuplicateGroup(size: entry.key.$1, files: List.unmodifiable(entry.value)),
    ]..sort((a, b) => b.recoverableBytes.compareTo(a.recoverableBytes));
    return BeamDuplicateScanResult(
      groups: groups,
      candidateCount: candidates.length,
      hashedCount: hashedCount,
      unreadableCount: unreadableCount,
      unknownSizeCount: unknownSizeCount,
      cancelled: false,
    );
  }

  Future<String?> _hash(BeamFileSource source, BeamFileEntry entry, bool Function()? isCancelled) async {
    final digests = <Digest>[];
    final sink = sha256.startChunkedConversion(ChunkedConversionSink<Digest>.withCallback(digests.addAll));
    var count = 0;
    try {
      await for (final bytes in source.openRead(entry)) {
        if (isCancelled?.call() == true) throw _ScanCancelled();
        count += bytes.length;
        if (count > entry.size!) return null;
        sink.add(bytes);
      }
      if (isCancelled?.call() == true) throw _ScanCancelled();
      if (count != entry.size) return null;
      sink.close();
      return digests.single.toString();
    } on _ScanCancelled {
      rethrow;
    } catch (_) {
      return null;
    }
  }
}
