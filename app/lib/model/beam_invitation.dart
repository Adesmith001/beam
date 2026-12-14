import 'dart:io';

class BeamInvitation {
  final String host;
  final int port;
  final String fingerprint;
  final String token;

  const BeamInvitation({required this.host, required this.port, required this.fingerprint, required this.token});

  static final _fingerprintPattern = RegExp(r'^[0-9A-F]{64}$');
  static final _tokenPattern = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

  static BeamInvitation? tryParse(String text) {
    if (text.length > 256) {
      return null;
    }
    final uri = Uri.tryParse(text.trim());
    if (uri == null || uri.scheme != 'beam' || uri.authority != 'connect' || uri.path != '/1' || uri.hasFragment) {
      return null;
    }
    final Map<String, List<String>> query;
    try {
      query = uri.queryParametersAll;
    } on FormatException {
      return null;
    }
    if (query.length != 4 || query.values.any((values) => values.length != 1)) {
      return null;
    }
    final ip = InternetAddress.tryParse(query['host']?.single ?? '');
    final port = int.tryParse(query['port']?.single ?? '');
    final fingerprint = query['peer']?.single;
    final token = query['token']?.single;
    if (ip == null ||
        ip.isLoopback ||
        ip.isMulticast ||
        ip.isLinkLocal ||
        ip.rawAddress.every((octet) => octet == 0) ||
        port == null ||
        port < 1 ||
        port > 65535 ||
        fingerprint == null ||
        !_fingerprintPattern.hasMatch(fingerprint) ||
        token == null ||
        !_tokenPattern.hasMatch(token)) {
      return null;
    }
    return BeamInvitation(host: ip.address, port: port, fingerprint: fingerprint, token: token);
  }

  String encode() => Uri(
    scheme: 'beam',
    host: 'connect',
    path: '/1',
    queryParameters: {'host': host, 'port': port.toString(), 'peer': fingerprint, 'token': token},
  ).toString();
}
