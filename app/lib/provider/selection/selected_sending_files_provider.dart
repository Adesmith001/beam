import 'dart:convert' show jsonDecode, jsonEncode, utf8;
import 'dart:io';
import 'dart:typed_data';

import 'package:localsend_app/model/beam_folder_selection.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/send_recovery_store.dart';
import 'package:localsend_app/util/native/android_content_size.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/util/send_ignore.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/rust/api/metadata.dart';
import 'package:localsend_isolates/util/content_uri_helper.dart';
import 'package:localsend_isolates/util/file_path_helper.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:share_handler/share_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

final _logger = Logger('SelectedSendingFiles');
const _uuid = Uuid();

/// Manages files selected for sending.
/// Will stay alive even after a session has been completed to send the same files to another device.
final selectionPreferencesProvider = Provider<SharedPreferences?>((ref) => null);
const selectionBasketKey = 'beam.sendingBasket';
Future<void> _basketSaveQueue = Future.value();

(String, String)? _selectionIdentity(CrossFile file) {
  final assetId = file.asset?.id ?? SendRecoveryStore.assetIdFromPath(file.path);
  final source = file.path;
  final identity = assetId != null
      ? ('asset', assetId)
      : source == null || source.isEmpty
      ? null
      : ('path', source);
  if (identity == null) return null;
  // A source can appear both on its own and under one or more folder paths.
  return file.name.contains('/') ? ('folder', jsonEncode([identity.$1, identity.$2, file.name])) : identity;
}

/// Refena dispatches provider change callbacks only with an attached observer.
class SelectionPersistenceObserver extends RefenaObserver {
  @override
  void handleEvent(RefenaEvent event) {}
}

final selectedSendingFilesProvider = ReduxProvider<SelectedSendingFilesNotifier, List<CrossFile>>(
  (ref) => SelectedSendingFilesNotifier(ref.read(selectionPreferencesProvider)),
  onChanged: (_, files, ref) {
    final preferences = ref.read(selectionPreferencesProvider);
    if (preferences != null) {
      _basketSaveQueue = _basketSaveQueue.then((_) => _saveBasket(preferences, files));
    }
  },
);

Future<void> _saveBasket(SharedPreferences preferences, List<CrossFile> files) async {
  try {
    await preferences.setStringList(selectionBasketKey, [
      for (final file in files)
        if (file.asset != null || file.path != null || file.fileType == FileType.text)
          file.copyWith(asset: null, path: file.asset == null ? file.path : SendRecoveryStore.assetPath(file.asset!.id), thumbnail: null).serialize(),
    ]);
  } catch (error) {
    _logger.warning('Could not save sending basket', error);
  }
}

class SelectedSendingFilesNotifier extends ReduxNotifier<List<CrossFile>> {
  SelectedSendingFilesNotifier([this.preferences]);

  final SharedPreferences? preferences;

  @override
  List<CrossFile> init() {
    final files = <CrossFile>[];
    for (final saved in preferences?.getStringList(selectionBasketKey) ?? const <String>[]) {
      try {
        final file = CrossFileMapper.deserialize(saved);
        final path = file.path;
        if (path == null || path.startsWith('content://') || SendRecoveryStore.assetIdFromPath(path) != null || File(path).existsSync()) {
          files.add(file);
        }
      } catch (error) {
        _logger.warning('Could not restore a sending basket item', error);
      }
    }
    return files;
  }
}

/// Adds a message.
class AddMessageAction extends ReduxAction<SelectedSendingFilesNotifier, List<CrossFile>> {
  final String message;
  final int? index;

  AddMessageAction({
    required this.message,
    this.index,
  });

  @override
  List<CrossFile> reduce() {
    final List<int> bytes = utf8.encode(message);
    final file = CrossFile(
      name: '${_uuid.v4()}.txt',
      fileType: FileType.text,
      size: bytes.length,
      thumbnail: null,
      asset: null,
      path: null,
      bytes: bytes,
      lastModified: null,
      lastAccessed: null,
    );

    return List.unmodifiable(
      [
        ...state,
      ]..insert(index ?? state.length, file),
    );
  }
}

/// Updates a message.
class UpdateMessageAction extends ReduxAction<SelectedSendingFilesNotifier, List<CrossFile>> {
  final String message;
  final int index;

  UpdateMessageAction({
    required this.message,
    required this.index,
  });

  @override
  List<CrossFile> reduce() {
    dispatch(RemoveSelectedFileAction(index));
    dispatch(AddMessageAction(message: message, index: index));
    return state;
  }
}

/// Stages a clipboard file so the selection can survive an app restart.
class AddBinaryAction extends AsyncReduxAction<SelectedSendingFilesNotifier, List<CrossFile>> {
  final Uint8List bytes;
  final FileType fileType;
  final String fileName;
  final Directory? supportDirectory;

  AddBinaryAction({
    required this.bytes,
    required this.fileType,
    required this.fileName,
    this.supportDirectory,
  });

  @override
  Future<List<CrossFile>> reduce() async {
    final support = supportDirectory ?? await getApplicationSupportDirectory();
    final root = await Directory(p.join(support.path, 'beam-clipboard')).create(recursive: true);
    final staging = await root.createTemp();
    final safeName = p.basename(fileName);
    if (safeName.isEmpty || safeName == '.' || safeName == '..') {
      await staging.delete(recursive: true);
      throw ArgumentError.value(fileName, 'fileName');
    }
    final path = p.join(staging.path, safeName);
    try {
      await File(path).writeAsBytes(bytes, flush: true);
    } catch (_) {
      await staging.delete(recursive: true);
      rethrow;
    }
    final file = CrossFile(
      name: safeName,
      fileType: fileType,
      size: bytes.length,
      thumbnail: null,
      asset: null,
      path: path,
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );

    return List.unmodifiable([
      ...state,
      file,
    ]);
  }
}

/// Adds one or more files to the list.
class AddFilesAction<T> extends AsyncReduxAction<SelectedSendingFilesNotifier, List<CrossFile>> {
  final Iterable<T> files;
  final Future<CrossFile> Function(T) converter;

  AddFilesAction({
    required this.files,
    required this.converter,
  });

  @override
  Future<List<CrossFile>> reduce() async {
    final newFiles = <CrossFile>[];
    final selected = <(String, String)>{for (final file in state) ?_selectionIdentity(file)};
    for (final file in files) {
      // we do it sequential because there are bugs
      //  https://github.com/fluttercandies/flutter_photo_manager/issues/589

      final crossFile = await converter(file);
      final key = _selectionIdentity(crossFile);
      if (key == null || selected.add(key)) {
        newFiles.add(crossFile);
      }
    }
    return List.unmodifiable([
      ...state,
      ...newFiles,
    ]);
  }
}

/// Adds readable files while counting items that could not be imported.
class AddFilesBestEffortAction<T> extends AsyncReduxActionWithResult<SelectedSendingFilesNotifier, List<CrossFile>, int> {
  final Iterable<T> files;
  final Future<CrossFile> Function(T) converter;
  final void Function(Object error, StackTrace stackTrace) onError;

  AddFilesBestEffortAction({required this.files, required this.converter, required this.onError});

  @override
  Future<(List<CrossFile>, int)> reduce() async {
    final added = <CrossFile>[];
    final selected = <(String, String)>{for (final file in state) ?_selectionIdentity(file)};
    var failures = 0;
    for (final item in files) {
      try {
        final file = await converter(item);
        final key = _selectionIdentity(file);
        if (key == null || selected.add(key)) added.add(file);
      } catch (error, stackTrace) {
        failures++;
        onError(error, stackTrace);
      }
    }
    return (List<CrossFile>.unmodifiable([...state, ...added]), failures);
  }
}

/// Adds files inside the directory recursively.
class AddDirectoryAction extends AsyncReduxAction<SelectedSendingFilesNotifier, List<CrossFile>> {
  final String directoryPath;
  final void Function(String path)? onSkippedLink;
  final void Function(String path)? onEmptyFolder;

  AddDirectoryAction(this.directoryPath, {this.onSkippedLink, this.onEmptyFolder});

  @override
  Future<List<CrossFile>> reduce() async {
    _logger.info('Reading files in $directoryPath');
    final newFiles = <CrossFile>[];
    final selected = <(String, String)>{for (final file in state) ?_selectionIdentity(file)};
    final directoryName = p.basename(directoryPath);
    if (!isTransferableFolderComponent(directoryName)) throw const FormatException('Invalid folder name');
    final names = <String>{};
    final root = p.normalize(p.absolute(directoryPath));
    final directories = <String>{root};
    final nonEmpty = <String>{};
    final sendIgnore = SendIgnore();
    await for (final entity in Directory(directoryPath).list(recursive: true, followLinks: false)) {
      if (entity is File || entity is Directory) {
        final relative = p.relative(entity.path, from: directoryPath).replaceAll('\\', '/');
        if (!relative.split('/').every(isTransferableFolderComponent) || !names.add(relative.toLowerCase())) {
          throw const FormatException('Invalid or conflicting folder entry name');
        }
      }
      if (entity is File) {
        var parent = p.normalize(p.absolute(p.dirname(entity.path)));
        while (parent == root || p.isWithin(root, parent)) {
          nonEmpty.add(parent);
          if (parent == root) break;
          parent = p.dirname(parent);
        }
        final innerRelative = p.relative(entity.path, from: directoryPath).replaceAll('\\', '/');
        final relative = '$directoryName/$innerRelative';
        if (sendIgnore.isIgnoreFile(p.basename(entity.path))) {
          sendIgnore.loadIgnoreContent(
            parentPath: innerRelative.contains('/') ? p.dirname(innerRelative) : null,
            ignoreContents: await entity.readAsLines(),
          );
          _logger.info('Loaded ignore file: $innerRelative');
          continue;
        } else if (sendIgnore.isIgnored(innerRelative)) {
          _logger.info('Ignored: $innerRelative');
          continue;
        }

        _logger.info('Add file $relative');

        final metadata = await readFileMetadata(path: entity.path);
        final file = CrossFile(
          name: relative,
          fileType: relative.guessFileType(),
          size: entity.lengthSync(),
          thumbnail: null,
          asset: null,
          path: entity.path,
          bytes: null,
          lastModified: metadata?.modified,
          lastAccessed: metadata?.accessed,
        );

        final key = _selectionIdentity(file);
        if (key == null || selected.add(key)) {
          newFiles.add(file);
        }
      } else if (entity is Directory) {
        directories.add(p.normalize(p.absolute(entity.path)));
      } else if (entity is Link) {
        onSkippedLink?.call(entity.path);
      }
    }
    for (final directory in directories.difference(nonEmpty)) {
      onEmptyFolder?.call(directory);
    }

    return List.unmodifiable([
      ...state,
      ...newFiles,
    ]);
  }
}

/// A special [AddDirectoryAction] specifically for Android.
class AddAndroidDirectoryAction extends AsyncReduxAction<SelectedSendingFilesNotifier, List<CrossFile>> {
  final android_channel.PickDirectoryResult result;
  final void Function()? onEmptyFolder;

  AddAndroidDirectoryAction(this.result, {this.onEmptyFolder});

  @override
  Future<List<CrossFile>> reduce() async {
    final newFiles = <CrossFile>[];
    final selected = <(String, String)>{for (final file in state) ?_selectionIdentity(file)};
    _logger.info('Reading files in ${result.directoryUri}');
    final basePath = ContentUriHelper.getPathFromTreeUri(result.directoryUri);
    if (basePath == null) {
      throw const FormatException('Cannot determine the selected folder path');
    }
    final folderName = ContentUriHelper.getEntityNameFromPath(basePath);
    if (folderName == null) {
      throw const FormatException('Cannot determine the selected folder name');
    }
    if (result.files.isEmpty || result.hasEmptyFolders) onEmptyFolder?.call();
    final names = <String, String>{};
    final directoryNames = <String, String>{};
    String? nativeRoot;

    for (final file in result.files) {
      if (!file.isAvailable) throw const FormatException('A folder entry is unavailable');
      final nativePath = file.relativePath;
      if (nativePath == null && !isTransferableFolderComponent(folderName)) throw const FormatException('Invalid folder name');
      final relative =
          nativePath ??
          ContentUriHelper.guessRelativePathFromPickedFileContentUri(
            folderContentUri: result.directoryUri,
            basePath: basePath,
            folderName: folderName,
            uri: file.uri,
          );
      if (relative == null) {
        throw const FormatException('Cannot determine a folder entry path');
      }
      final components = relative.split('/');
      if (components.length < 2 || !components.every(isTransferableFolderComponent)) throw const FormatException('Invalid folder entry name');
      if (nativePath != null) {
        if (!file.uri.startsWith('${result.directoryUri}/document/') || components.last != file.name) {
          throw const FormatException('Invalid folder entry');
        }
        nativeRoot ??= components.first;
        if (nativeRoot != components.first) throw const FormatException('Conflicting folder roots');
      }
      var separator = relative.indexOf('/');
      while (separator >= 0) {
        final directory = relative.substring(0, separator);
        final key = directory.toLowerCase();
        final previousDirectory = directoryNames[key];
        if (previousDirectory != null && previousDirectory != directory) throw const FormatException('Conflicting folder names');
        directoryNames[key] = directory;
        separator = relative.indexOf('/', separator + 1);
      }
      final previous = names[relative.toLowerCase()];
      if (previous != null && previous != file.uri) throw const FormatException('Conflicting folder entry names');
      names[relative.toLowerCase()] = file.uri;
      _logger.info('Add file $relative (${file.uri})');

      final size = file.size < 0 ? await resolveAndroidContentSize(Uri.parse(file.uri)) : file.size;
      final crossFile = CrossFile(
        name: relative,
        fileType: file.name.guessFileType(),
        size: size,
        thumbnail: null,
        asset: null,
        path: file.uri,
        bytes: null,
        // SAF only provides milliseconds, so there is no point statting in Rust.
        lastModified: file.lastModified,
        lastAccessed: null,
      );

      final key = _selectionIdentity(crossFile);
      if (key == null || selected.add(key)) {
        newFiles.add(crossFile);
      }
    }

    for (final name in names.keys) {
      var separator = name.indexOf('/');
      while (separator >= 0) {
        if (names.containsKey(name.substring(0, separator))) throw const FormatException('File conflicts with a folder');
        separator = name.indexOf('/', separator + 1);
      }
    }
    return List.unmodifiable([
      ...state,
      ...newFiles,
    ]);
  }
}

/// Removes a file from the basket; active transfers may still need its bytes.
class RemoveSelectedFileAction extends ReduxAction<SelectedSendingFilesNotifier, List<CrossFile>> {
  final int index;

  RemoveSelectedFileAction(this.index);

  @override
  List<CrossFile> reduce() {
    return List<CrossFile>.unmodifiable([...state]..removeAt(index));
  }
}

/// Loads the selection from the arguments of the app start.
/// Returns `true` if files were added.
class LoadSelectionFromArgsAction extends AsyncReduxActionWithResult<SelectedSendingFilesNotifier, List<CrossFile>, bool> {
  final List<String> args;
  final void Function(Object, StackTrace)? onShareError;
  final void Function()? onEmptyFolder;
  final Future<CrossFile> Function(SharedAttachment)? sharedAttachmentConverter;
  final Future<CrossFile> Function(File)? fileConverter;

  LoadSelectionFromArgsAction(this.args, {this.onShareError, this.onEmptyFolder, this.sharedAttachmentConverter, this.fileConverter});

  @override
  Future<(List<CrossFile>, bool)> reduce() async {
    bool filesAdded = false;
    bool nextShare = false;
    bool nextText = false;
    for (final arg in args) {
      if (arg == '--share') {
        nextShare = true;
        continue;
      }
      if (arg == '--text' || arg == '-t') {
        nextText = true;
        continue;
      }
      if (nextShare) {
        nextShare = false;
        final previousCount = state.length;
        final SharedMedia payload;
        try {
          payload = SharedMedia.decode(jsonDecode(arg));
        } catch (error, stackTrace) {
          _logger.warning('Could not decode shared content', error, stackTrace);
          onShareError?.call(error, stackTrace);
          continue;
        }
        final message = payload.content;
        if (message != null && message.trim().isNotEmpty) {
          dispatch(AddMessageAction(message: message));
        }
        await dispatchAsyncTakeResult(
          AddFilesBestEffortAction(
            files: payload.attachments?.where((a) => a != null).cast<SharedAttachment>() ?? <SharedAttachment>[],
            converter: sharedAttachmentConverter ?? CrossFileConverters.convertSharedAttachment,
            onError: (error, stackTrace) {
              _logger.warning('Could not import shared attachment', error, stackTrace);
              onShareError?.call(error, stackTrace);
            },
          ),
        );
        filesAdded = filesAdded || state.length > previousCount;
        continue;
      }
      if (nextText) {
        nextText = false;
        if (arg.trim().isNotEmpty) {
          dispatch(AddMessageAction(message: arg.trim()));
          filesAdded = true;
        }
        continue;
      }
      if (arg.startsWith('-')) {
        continue;
      }

      final file = File(arg);
      final directory = Directory(arg);

      try {
        final previousCount = state.length;
        if (file.existsSync()) {
          await dispatchAsync(
            AddFilesAction(
              files: [file],
              converter: fileConverter ?? CrossFileConverters.convertFile,
            ),
          );
        } else if (directory.existsSync()) {
          await dispatchAsync(
            AddDirectoryAction(
              arg,
              onSkippedLink: (path) => onShareError?.call(FileSystemException('Symbolic link skipped', path), StackTrace.current),
              onEmptyFolder: (_) => onEmptyFolder?.call(),
            ),
          );
        } else {
          throw FileSystemException('File or folder is unavailable', arg);
        }
        filesAdded = filesAdded || state.length > previousCount;
      } catch (error, stackTrace) {
        _logger.warning('Could not import launch item', error, stackTrace);
        onShareError?.call(error, stackTrace);
      }
    }

    return (state, filesAdded);
  }
}

/// Clears the basket without deleting files that transfers may still reference.
class ClearSelectionAction extends ReduxAction<SelectedSendingFilesNotifier, List<CrossFile>> {
  @override
  List<CrossFile> reduce() {
    return const [];
  }
}
