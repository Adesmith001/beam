import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/util/native/open_file.dart';
import 'package:localsend_isolates/model/file_type.dart';

void main() {
  testWidgets('an unavailable received Android document shows a recovery dialog', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('org.localsend.localsend_app/localsend');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openContentUri');
      throw PlatformException(code: 'OPEN_CONTENT_FAILED');
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    var removed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => Scaffold(
                    body: Builder(
                      builder: (context) => TextButton(
                        onPressed: () => openFile(context, FileType.text, 'content://provider/document/1', onDeleteTap: () => removed++),
                        child: const Text('Open document'),
                      ),
                    ),
                  ),
                ),
              ),
              child: const Text('Open history'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open history'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open document'));
    await tester.pumpAndSettle();
    expect(find.text(t.dialogs.cannotOpenFile.title), findsOneWidget);
    await tester.tap(find.text(t.general.close));
    await tester.pumpAndSettle();
    expect(find.text('Open document'), findsOneWidget);
    expect(removed, 0);
    await tester.tap(find.text('Open document'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.receiveHistoryPage.entryActions.deleteFromHistory));
    await tester.pumpAndSettle();
    expect(removed, 1);
    expect(find.text('Open document'), findsOneWidget);
    expect(find.text(t.dialogs.cannotOpenFile.title), findsNothing);
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });
}
