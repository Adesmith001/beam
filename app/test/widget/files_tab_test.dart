import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/beam_file_search_page.dart';
import 'package:localsend_app/pages/tabs/files_tab.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/widget/dialogs/loading_dialog.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:refena_flutter/refena_flutter.dart';

void main() {
  testWidgets('cancelling the Android file picker leaves the current screen open', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('org.localsend.localsend_app/localsend');
    final result = Completer<Object?>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
      expect(call.method, 'pickFiles');
      return result.future;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      RefenaScope(
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => Scaffold(body: FilesTab(onChooseDevice: () {})),
                  ),
                ),
                child: const Text('Open files'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open files'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.sendTab.picker.file));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(LoadingDialog), findsOneWidget);
    result.completeError(PlatformException(code: 'CANCELED'));
    await tester.pumpAndSettle();
    expect(find.byType(LoadingDialog), findsNothing);
    expect(find.byType(FilesTab), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('iOS document picker explains possible cloud downloads before opening', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('beam-ios-file-source');
    var pickerCalls = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickDocuments');
      pickerCalls++;
      return [];
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      RefenaScope(
        child: MaterialApp(
          home: Scaffold(body: FilesTab(onChooseDevice: () {})),
        ),
      ),
    );
    final files = find.text(t.sendTab.picker.file);
    await tester.ensureVisible(files);
    await tester.tap(files);
    await tester.pumpAndSettle();
    expect(find.text(t.beam.pickerMayDownload), findsOneWidget);
    expect(pickerCalls, 0);
    await tester.tap(find.text(t.general.cancel));
    await tester.pumpAndSettle();
    expect(pickerCalls, 0);

    await tester.tap(files);
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.general.continueStr));
    await tester.pumpAndSettle();
    expect(pickerCalls, 1);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('iOS picker shows progress until staging finishes', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('beam-ios-file-source');
    final result = Completer<List<Map<String, Object?>>>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) => result.future);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      RefenaScope(
        child: MaterialApp(
          home: Scaffold(body: FilesTab(onChooseDevice: () {})),
        ),
      ),
    );
    final files = find.text(t.sendTab.picker.file);
    await tester.ensureVisible(files);
    await tester.tap(files);
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.general.continueStr));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(LoadingDialog), findsOneWidget);
    result.complete([]);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byType(LoadingDialog), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('desktop search opens without requesting iOS file access', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final temp = (await tester.runAsync(() => Directory.systemTemp.createTemp('beam-desktop-search-')))!;
    addTearDown(() => temp.delete(recursive: true));
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, (call) async => temp.path);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null));

    await tester.pumpWidget(
      RefenaScope(
        child: MaterialApp(
          home: Scaffold(body: FilesTab(onChooseDevice: () {})),
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.text(t.beam.searchFiles));
      for (var i = 0; i < 20 && find.byType(BeamFileSearchPage).evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 100));
      }
    });
    expect(find.byType(BeamFileSearchPage), findsOneWidget);
    expect(await tester.runAsync(() => Directory('${temp.path}/Files').exists()), isTrue);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('adds clipboard text only after the user selects it', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': 'https://beam.example/path'};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    await tester.pumpWidget(
      RefenaScope(
        child: MaterialApp(
          home: Scaffold(body: FilesTab(onChooseDevice: () {})),
        ),
      ),
    );
    final ref = tester.element(find.byType(FilesTab)).ref;
    expect(ref.read(selectedSendingFilesProvider), isEmpty);

    final action = find.text(t.beam.addClipboardText);
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pumpAndSettle();

    expect(ref.read(selectedSendingFilesProvider).single.fileType, FileType.text);
    expect(ref.read(selectedSendingFilesProvider).single.bytes, utf8.encode('https://beam.example/path'));
  });

  testWidgets('only a nonempty selection can continue to device selection', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 700);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    var requests = 0;
    await tester.pumpWidget(
      RefenaScope(
        child: MaterialApp(
          home: Scaffold(body: FilesTab(onChooseDevice: () => requests++)),
        ),
      ),
    );

    final continueLabel = find.text(t.general.continueStr);
    expect(continueLabel, findsNothing);

    final ref = tester.element(find.byType(FilesTab)).ref;
    await ref
        .redux(selectedSendingFilesProvider)
        .dispatchAsync(
          AddFilesAction(
            files: ['notes.txt'],
            converter: (name) async => CrossFile(
              name: name,
              fileType: FileType.text,
              size: 42,
              thumbnail: null,
              asset: null,
              path: null,
              bytes: null,
              lastModified: null,
              lastAccessed: null,
            ),
          ),
        );
    await tester.pumpAndSettle();

    expect(find.text(t.sendTab.selection.files(files: 1)), findsOneWidget);
    await tester.ensureVisible(continueLabel);
    await tester.tap(continueLabel);
    expect(requests, 1);
    expect(ref.read(selectedSendingFilesProvider).single.name, 'notes.txt');
  });
}
