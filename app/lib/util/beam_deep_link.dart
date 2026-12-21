import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/beam_invitation.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/file_picker.dart';
import 'package:localsend_app/widget/dialogs/add_file_dialog.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/server.dart' as rust;
import 'package:refena_flutter/refena_flutter.dart';

const _androidChannel = MethodChannel('org.localsend.localsend_app/localsend');
const _iosChannel = MethodChannel('ios-delegate-channel');

/// Returns true only for valid, non-loopback `beam://connect/1` invitation URLs.
bool isBeamInvitationUrl(String value) => BeamInvitation.tryParse(value.trim()) != null;

/// Registers OS deep-link delivery for `beam://connect/1` URLs on Android and iOS.
/// Must be called once the app widget tree is mounted so dialogs have a context.
void initBeamInvitationDeepLinks(BuildContext context) {
  final platform = Theme.of(context).platform;
  if (platform == TargetPlatform.android) {
    _androidChannel.setMethodCallHandler((call) async {
      if (call.method == 'onBeamLinks' && context.mounted) {
        final links = ((call.arguments as List?) ?? const []).whereType<String>().toList();
        await handleBeamDeepLinks(links, context);
      }
    });
    unawaited(_drainPendingLinks(context, _androidChannel));
  } else if (platform == TargetPlatform.iOS) {
    _iosChannel.setMethodCallHandler((call) async {
      if (call.method == 'onBeamLinks' && context.mounted) {
        final links = ((call.arguments as List?) ?? const []).whereType<String>().toList();
        await handleBeamDeepLinks(links, context);
      }
    });
    unawaited(_drainPendingLinks(context, _iosChannel));
  }
}

Future<void> _drainPendingLinks(BuildContext context, MethodChannel channel) async {
  try {
    final raw = await channel.invokeMethod<List<dynamic>>('getPendingBeamLinks');
    final links = (raw ?? const []).whereType<String>().toList();
    if (links.isNotEmpty && context.mounted) {
      await handleBeamDeepLinks(links, context);
    }
  } on MissingPluginException {
    // Older platform binaries or tests do not implement this method yet.
  } on PlatformException {
    // Ignore links when the platform channel is temporarily unavailable.
  }
}

bool _handlingLinks = false;

/// URLs handled in the last few seconds.
///
/// Android and iOS deliver a warm `beam://` open twice: once through the
/// pending-list drain and once through the live `onBeamLinks` invocation.
/// Both copies arrive within milliseconds, so a short window drops the
/// duplicate while still allowing the user to reopen the same link after
/// cancelling the confirmation dialog.
final Map<String, DateTime> _recentlyHandled = {};
const _duplicateWindow = Duration(seconds: 10);

/// Confirms intent with the user before redeeming the one-time invitation token,
/// then verifies the peer's certificate fingerprint and opens the Send flow.
Future<void> handleBeamDeepLinks(List<String> urls, BuildContext context) async {
  if (_handlingLinks || urls.isEmpty) return;

  final now = DateTime.now();
  _recentlyHandled.removeWhere((_, at) => now.difference(at) > _duplicateWindow);

  final invitations = <BeamInvitation>[];
  var hadInvalidLink = false;
  final seen = <String>{};
  for (final url in urls) {
    final trimmed = url.trim();
    if (seen.add(trimmed)) {
      final invitation = BeamInvitation.tryParse(trimmed);
      if (invitation != null) {
        if (_recentlyHandled.containsKey(trimmed)) {
          continue;
        }
        _recentlyHandled[trimmed] = now;
        invitations.add(invitation);
      } else if (trimmed.toLowerCase().startsWith('beam://')) {
        hadInvalidLink = true;
      }
    }
  }
  if (invitations.isEmpty) {
    if (hadInvalidLink && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(t.beam.connectionInvitationInvalid)));
    }
    return;
  }

  _handlingLinks = true;
  try {
    for (final invitation in invitations) {
      if (!context.mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(t.beam.openLinkInvitationTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(t.beam.openLinkInvitationPrompt(host: invitation.host)),
              const SizedBox(height: 8),
              Text('${invitation.host}:${invitation.port}', style: Theme.of(dialogContext).textTheme.titleSmall),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(t.general.cancel)),
            FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text(t.general.confirm)),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) continue;

      try {
        final identity = context.ref.read(securityProvider);
        final peer = await rust.redeemBeamInvitation(
          privateKey: identity.privateKey,
          cert: identity.certificate,
          fingerprint: invitation.fingerprint,
          host: invitation.host,
          port: invitation.port,
          token: invitation.token,
        );
        if (!context.mounted) return;

        final device = Device(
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
        );

        context.ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.send));

        var files = context.ref.read(selectedSendingFilesProvider);
        if (files.isEmpty) {
          await AddFileDialog.open(
            context: context,
            options: FilePickerOption.getOptionsForPlatform(),
          );
        }
        if (!context.mounted) return;

        files = context.ref.read(selectedSendingFilesProvider);
        if (files.isNotEmpty) {
          await context.ref
              .notifier(sendProvider)
              .startSession(
                target: device,
                files: files,
                background: false,
              );
        }
      } catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(t.beam.connectionInvitationFailed)));
        }
      }
    }
  } finally {
    _handlingLinks = false;
  }
}
