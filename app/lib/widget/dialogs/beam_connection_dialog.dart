import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_invitation.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/server.dart' as rust;
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:refena_flutter/refena_flutter.dart';

class BeamConnectionDialog extends StatelessWidget {
  const BeamConnectionDialog({super.key});

  @override
  Widget build(BuildContext context) => SimpleDialog(
    title: Text(t.beam.connectWithQr),
    children: [
      ListTile(
        leading: const Icon(Icons.qr_code),
        title: Text(t.beam.showConnectionQr),
        onTap: () async {
          final fingerprint = context.ref.read(securityProvider).certificateHash.toUpperCase();
          final invitation = await rust.issueBeamInvitation();
          if (!context.mounted) {
            if (invitation != null) {
              await rust.revokeBeamInvitation(token: invitation.token);
            }
            return;
          }
          if (invitation == null) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.connectionInvitationUnavailable)));
            return;
          }
          try {
            await showDialog<void>(
              context: context,
              builder: (_) => _ShareInvitation(invitation: invitation, fingerprint: fingerprint),
            );
          } finally {
            await rust.revokeBeamInvitation(token: invitation.token);
          }
        },
      ),
      ListTile(
        leading: const Icon(Icons.qr_code_scanner),
        title: Text(t.beam.scanConnectionQr),
        onTap: () async {
          final peer = await showDialog<Device>(
            context: context,
            builder: (_) => const _ConnectInvitation(),
          );
          if (peer != null && context.mounted) {
            Navigator.of(context).pop(peer);
          }
        },
      ),
    ],
  );
}

class _ShareInvitation extends StatefulWidget {
  final rust.RsBeamInvitation invitation;
  final String fingerprint;

  const _ShareInvitation({required this.invitation, required this.fingerprint});

  @override
  State<_ShareInvitation> createState() => _ShareInvitationState();
}

class _ShareInvitationState extends State<_ShareInvitation> {
  late String _host = widget.invitation.hosts.first;
  late final Timer _timer;
  bool _expired = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(Duration(seconds: widget.invitation.lifetimeSeconds), () => setState(() => _expired = true));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = BeamInvitation(
      host: _host,
      port: widget.invitation.port,
      fingerprint: widget.fingerprint,
      token: widget.invitation.token,
    ).encode();
    return AlertDialog(
      title: Text(t.beam.showConnectionQr),
      content: _expired
          ? Text(t.beam.connectionInvitationExpired)
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 220,
                  child: PrettyQrView.data(
                    data: data,
                    decoration: PrettyQrDecoration(shape: PrettyQrSmoothSymbol(color: Theme.of(context).colorScheme.onSurface)),
                  ),
                ),
                if (widget.invitation.hosts.length > 1)
                  DropdownButton<String>(
                    value: _host,
                    items: [for (final host in widget.invitation.hosts) DropdownMenuItem(value: host, child: Text(host))],
                    onChanged: (host) {
                      if (host != null) {
                        setState(() => _host = host);
                      }
                    },
                  ),
                const SizedBox(height: 12),
                Text(t.beam.connectionInvitationExpiry),
              ],
            ),
      actions: [
        if (!_expired)
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: data)),
            child: Text(t.general.copy),
          ),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t.general.close)),
      ],
    );
  }
}

class _ConnectInvitation extends StatefulWidget {
  const _ConnectInvitation();

  @override
  State<_ConnectInvitation> createState() => _ConnectInvitationState();
}

class _ConnectInvitationState extends State<_ConnectInvitation> {
  final _input = TextEditingController();
  bool _checking = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    if (_checking) {
      return;
    }
    final invitation = BeamInvitation.tryParse(_input.text);
    if (invitation == null) {
      setState(() => _error = t.beam.connectionInvitationInvalid);
      return;
    }
    setState(() {
      _error = null;
      _checking = true;
    });
    final identity = context.ref.read(securityProvider);
    try {
      final peer = await rust.redeemBeamInvitation(
        privateKey: identity.privateKey,
        cert: identity.certificate,
        fingerprint: invitation.fingerprint,
        host: invitation.host,
        port: invitation.port,
        token: invitation.token,
      );
      if (!mounted) {
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(t.beam.confirmConnectionPeer(name: peer.alias)),
          content: Text(invitation.host),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(t.general.cancel)),
            FilledButton(onPressed: () => Navigator.of(context).pop(true), child: Text(t.general.confirm)),
          ],
        ),
      );
      if (mounted && confirmed == true) {
        Navigator.of(context).pop(
          Device(
            signalingId: null,
            ip: invitation.host,
            version: peer.version,
            port: invitation.port,
            https: true,
            fingerprint: invitation.fingerprint,
            alias: peer.alias,
            deviceModel: peer.deviceModel,
            deviceType: DeviceType.values.byName(peer.deviceType?.name ?? 'desktop'),
            download: peer.download,
            channels: [HttpChannel(host: invitation.host, port: invitation.port, https: true, outbound: ChannelOutbound.reachable)],
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = t.beam.connectionInvitationFailed);
      }
    } finally {
      if (mounted) {
        setState(() => _checking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(t.beam.connectWithQr),
    content: TextField(
      controller: _input,
      enabled: !_checking,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(labelText: t.beam.connectionInvitation, errorText: _error, errorMaxLines: 3),
      onSubmitted: (_) => _connect(),
    ),
    actions: [
      if (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS)
        TextButton(
          onPressed: _checking
              ? null
              : () async {
                  final result = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const _ScanInvitation()));
                  if (result != null && mounted) {
                    _input.text = result;
                    await _connect();
                  }
                },
          child: Text(t.beam.scanConnectionQr),
        ),
      TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t.general.cancel)),
      FilledButton(onPressed: _checking ? null : _connect, child: Text(t.general.confirm)),
    ],
  );
}

class _ScanInvitation extends StatefulWidget {
  const _ScanInvitation();

  @override
  State<_ScanInvitation> createState() => _ScanInvitationState();
}

class _ScanInvitationState extends State<_ScanInvitation> {
  bool _finished = false;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(t.beam.scanConnectionQr)),
    body: MobileScanner(
      errorBuilder: (context, error) => Center(child: Text(t.beam.cameraUnavailable, textAlign: TextAlign.center)),
      onDetect: (capture) {
        if (_finished) {
          return;
        }
        for (final barcode in capture.barcodes) {
          final value = barcode.rawValue;
          if (barcode.format == BarcodeFormat.qrCode && value != null) {
            _finished = true;
            Navigator.of(context).pop(value);
            return;
          }
        }
      },
    ),
  );
}
