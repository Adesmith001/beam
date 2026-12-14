import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/beam_invitation.dart';

void main() {
  final invitation = BeamInvitation(
    host: 'fd00::10',
    port: 53317,
    fingerprint: List.filled(64, 'A').join(),
    token: '39019feb-a0f2-4ee8-9cb4-35e85308a653',
  );

  test('round-trips an invitation with an IPv6 address', () {
    final parsed = BeamInvitation.tryParse(invitation.encode());
    expect(parsed?.host, invitation.host);
    expect(parsed?.port, invitation.port);
    expect(parsed?.fingerprint, invitation.fingerprint);
    expect(parsed?.token, invitation.token);
  });

  test('rejects unexpected routes, invalid bytes, duplicate values and invalid endpoints', () {
    final valid = invitation.encode();
    for (final invalid in [
      'https://example.com',
      valid.replaceFirst('/1', '/2'),
      '$valid&port=443',
      valid.replaceFirst('53317', '65536'),
      valid.replaceFirst(Uri.encodeQueryComponent(invitation.host), 'localhost'),
      valid.replaceFirst(invitation.fingerprint, '%FF'),
      valid.replaceFirst(invitation.token, 'unknown'),
      '$valid#extra',
    ]) {
      expect(BeamInvitation.tryParse(invalid), isNull, reason: invalid);
    }
  });
}
