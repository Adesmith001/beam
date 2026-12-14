import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/pages/beam_onboarding_page.dart';

void main() {
  testWidgets('onboarding trims an edited name and keeps the generated name when left blank', (tester) async {
    final savedNames = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: BeamOnboardingPage(
          initialAlias: 'Blue Fox',
          onContinue: (alias) async {
            savedNames.add(alias);
          },
        ),
      ),
    );

    expect(find.text('Blue Fox'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '  Studio Phone  ');
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), ' ');
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(savedNames, ['Studio Phone', 'Blue Fox']);
  });
}
