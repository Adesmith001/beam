import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/persistence/receive_history_entry.dart';
import 'package:localsend_app/pages/receive_history_page.dart';
import 'package:localsend_app/provider/receive_history_provider.dart';
import 'package:localsend_app/provider/tv_provider.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:system_date_time_format/system_date_time_format.dart';

import '../mocks.mocks.dart';

class _History extends ReceiveHistoryService {
  final List<ReceiveHistoryEntry> entries;
  _History(this.entries) : super(MockPersistenceService());

  @override
  List<ReceiveHistoryEntry> init() => entries;
}

class _DateFormat extends Fake implements SystemDateTimeFormat {
  @override
  Future<Patterns> getAllPatterns() async => const Patterns();
}

void main() {
  testWidgets('history offers folder actions only for filesystem paths', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    ReceiveHistoryEntry entry(String id, String? path) => ReceiveHistoryEntry(
      id: id,
      fileName: '$id.txt',
      fileType: FileType.text,
      path: path,
      savedToGallery: false,
      isMessage: false,
      fileSize: 1,
      senderAlias: 'Peer',
      timestamp: DateTime(2026),
    );
    Widget app() => RefenaScope(
      overrides: [
        receiveHistoryProvider.overrideWithNotifier(
          (_) => _History([entry('uri', 'content://provider/document/id'), entry('local', '/tmp/local.txt'), entry('missing', null)]),
        ),
        tvProvider.overrideWithValue(false),
      ],
      child: SDTFScope(
        format: _DateFormat(),
        child: MaterialApp(
          theme: ThemeData(inputDecorationTheme: const InputDecorationTheme(fillColor: Colors.grey)),
          home: const ReceiveHistoryPage(),
        ),
      ),
    );
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    final menus = find.byWidgetPredicate((widget) => widget is PopupMenuButton);
    await tester.tap(menus.at(0));
    await tester.pumpAndSettle();
    expect(find.text(t.receiveHistoryPage.entryActions.open), findsOneWidget);
    expect(find.text(t.receiveHistoryPage.entryActions.showInFolder), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    await tester.tap(menus.at(1));
    await tester.pumpAndSettle();
    expect(find.text(t.receiveHistoryPage.entryActions.open), findsOneWidget);
    expect(find.text(t.receiveHistoryPage.entryActions.showInFolder), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    await tester.tap(menus.at(2));
    await tester.pumpAndSettle();
    expect(find.text(t.receiveHistoryPage.entryActions.open), findsNothing);
    expect(find.text(t.receiveHistoryPage.entryActions.showInFolder), findsNothing);
    expect(find.text(t.receiveHistoryPage.entryActions.info), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await tester.tap(find.byWidgetPredicate((widget) => widget is PopupMenuButton).at(1));
    await tester.pumpAndSettle();
    expect(find.text(t.receiveHistoryPage.entryActions.open), findsOneWidget);
    expect(find.text(t.receiveHistoryPage.entryActions.showInFolder), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });
}
