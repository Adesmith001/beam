import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/beam_deep_link.dart';

String _validLink({required String token}) {
  return 'beam://connect/1?host=192.168.1.20&port=53317&peer=${List.filled(64, 'A').join()}&token=$token';
}

void main() {
  test('isBeamInvitationUrl accepts only valid beam://connect/1 invitations', () {
    expect(isBeamInvitationUrl(_validLink(token: '00000000-0000-4000-8000-000000000001')), isTrue);
    expect(isBeamInvitationUrl('  ${_validLink(token: '00000000-0000-4000-8000-000000000001')}  '), isTrue);

    final invalidLink = 'beam://connect/1?host=127.0.0.1&port=53317&peer=${List.filled(64, 'A').join()}&token=00000000-0000-4000-8000-000000000001';
    expect(isBeamInvitationUrl(invalidLink), isFalse);
    expect(isBeamInvitationUrl('beam://chat/hello'), isFalse);
    expect(isBeamInvitationUrl('https://example.com'), isFalse);
    expect(isBeamInvitationUrl('just some chat text'), isFalse);
    expect(isBeamInvitationUrl(''), isFalse);
  });

  testWidgets('an invalid beam:// link shows a snackbar instead of opening chat', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));

    await handleBeamDeepLinks(['beam://connect/2?host=192.168.1.20'], tester.element(find.byType(Scaffold)));
    await tester.pump();

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('This is not a valid Beam invitation.'), findsOneWidget);
  });

  testWidgets('a valid invitation asks for confirmation and can be cancelled', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));

    final handling = handleBeamDeepLinks([_validLink(token: '00000000-0000-4000-8000-000000000002')], context);
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Open Beam invitation?'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await handling;

    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('the same link is not offered twice in quick succession', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    final link = _validLink(token: '00000000-0000-4000-8000-000000000003');

    final first = handleBeamDeepLinks([link], context);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await first;

    // The platform delivers warm links twice (pending drain + onBeamLinks).
    final second = handleBeamDeepLinks([link], context);
    await tester.pumpAndSettle();
    await second;

    expect(find.byType(AlertDialog), findsNothing);
  });
}
