import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/selected_files_page.dart';
import 'package:localsend_app/provider/network/send_recovery_store.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _TestSelection extends SelectedSendingFilesNotifier {
  final List<CrossFile> files;

  _TestSelection(this.files);

  @override
  List<CrossFile> init() => files;
}

void main() {
  testWidgets('a removed photo-library item stays visible with a warning', (tester) async {
    const channel = MethodChannel('com.fluttercandies/photo_manager');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'fetchEntityProperties');
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final file = CrossFile(
      name: 'photo.jpg',
      fileType: FileType.image,
      size: 4,
      thumbnail: null,
      asset: null,
      path: SendRecoveryStore.assetPath('deleted-photo'),
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await tester.pumpWidget(
      RefenaScope(
        overrides: [
          selectedSendingFilesProvider.overrideWithNotifier((_) => _TestSelection([file])),
        ],
        child: MaterialApp(
          theme: ThemeData(inputDecorationTheme: const InputDecorationTheme(fillColor: Colors.grey)),
          home: const SelectedFilesPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('photo.jpg'), findsOneWidget);
    expect(find.text(t.beam.fileUnavailable), findsOneWidget);
  });

  testWidgets('revoked Android document access is shown without dropping the selection', (tester) async {
    const channel = MethodChannel('org.localsend.localsend_app/localsend');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'beamContentSize');
      if ((call.arguments as Map)['uri'] == 'content://provider/document/valid') return null;
      throw PlatformException(code: 'unavailable');
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final file = CrossFile(
      name: 'document.txt',
      fileType: FileType.text,
      size: 4,
      thumbnail: null,
      asset: null,
      path: 'content://provider/document/123',
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    final readable = file.copyWith(name: 'readable.txt', path: 'content://provider/document/valid');
    await tester.pumpWidget(
      RefenaScope(
        overrides: [
          selectedSendingFilesProvider.overrideWithNotifier((_) => _TestSelection([file, readable])),
        ],
        child: MaterialApp(
          theme: ThemeData(inputDecorationTheme: const InputDecorationTheme(fillColor: Colors.grey)),
          home: const SelectedFilesPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('document.txt'), findsOneWidget);
    expect(find.text('readable.txt'), findsOneWidget);
    expect(find.text(t.beam.fileUnavailable), findsOneWidget);
    expect(find.byIcon(Icons.delete), findsNWidgets(2));
  });

  testWidgets('a missing selected file is visible with a recovery warning', (tester) async {
    final root = (await tester.runAsync(() => Directory.systemTemp.createTemp('beam-missing-selection-')))!;
    addTearDown(() => root.delete(recursive: true));
    final file = CrossFile(
      name: 'missing.txt',
      fileType: FileType.text,
      size: 4,
      thumbnail: null,
      asset: null,
      path: '${root.path}/missing.txt',
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
    await tester.pumpWidget(
      RefenaScope(
        overrides: [
          selectedSendingFilesProvider.overrideWithNotifier((_) => _TestSelection([file])),
        ],
        child: MaterialApp(
          theme: ThemeData(inputDecorationTheme: const InputDecorationTheme(fillColor: Colors.grey)),
          home: const SelectedFilesPage(),
        ),
      ),
    );
    await tester.runAsync(() async {
      for (var i = 0; i < 20 && find.text(t.beam.fileUnavailable).evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    expect(find.text('missing.txt'), findsOneWidget);
    expect(find.text(t.beam.fileUnavailable), findsOneWidget);
    expect(find.byIcon(Icons.delete), findsOneWidget);
  });

  Future<void> pumpSelection(WidgetTester tester, String text) async {
    final bytes = utf8.encode(text);
    await tester.pumpWidget(
      RefenaScope(
        overrides: [
          selectedSendingFilesProvider.overrideWithNotifier(
            (_) => _TestSelection([
              CrossFile(
                name: 'message.txt',
                fileType: FileType.text,
                size: bytes.length,
                thumbnail: null,
                asset: null,
                path: null,
                bytes: bytes,
                lastModified: null,
                lastAccessed: null,
              ),
            ]),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(inputDecorationTheme: const InputDecorationTheme(fillColor: Colors.grey)),
          home: const SelectedFilesPage(),
        ),
      ),
    );
  }

  testWidgets('short messages remain readable and editable', (tester) async {
    await pumpSelection(tester, '你好');
    expect(find.text('"你好"'), findsOneWidget);
    expect(find.byIcon(Icons.edit), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('large clipboard text stays editable without laying out the full content', (tester) async {
    final text = 'a' * 105000;
    await pumpSelection(tester, text);
    expect(find.textContaining(text), findsNothing);
    expect(find.textContaining('"aaa'), findsOneWidget);
    expect(find.byIcon(Icons.edit), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byIcon(Icons.edit));
    await tester.pumpAndSettle();
    expect(tester.widget<TextFormField>(find.byType(TextFormField)).controller!.text, text);
  });
}
