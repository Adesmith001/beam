import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/widget/beam_glass_panel.dart';

class BeamOnboardingPage extends StatefulWidget {
  final String initialAlias;
  final Future<void> Function(String alias) onContinue;

  const BeamOnboardingPage({required this.initialAlias, required this.onContinue, super.key});

  @override
  State<BeamOnboardingPage> createState() => _BeamOnboardingPageState();
}

class _BeamOnboardingPageState extends State<BeamOnboardingPage> {
  late final _alias = TextEditingController(text: widget.initialAlias);
  bool _saving = false;

  @override
  void dispose() {
    _alias.dispose();
    super.dispose();
  }

  Future<void> _continue() async {
    if (_saving) {
      return;
    }
    setState(() => _saving = true);
    try {
      final alias = _alias.text.trim();
      await widget.onContinue(alias.isEmpty ? widget.initialAlias : alias);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.beam.saveDeviceNameError)));
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: BeamGlassPanel(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(t.beam.onboardingTitle, style: theme.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w700)),
                      const SizedBox(height: 12),
                      Text(t.beam.onboardingDescription, style: theme.textTheme.bodyLarge),
                      const SizedBox(height: 24),
                      TextField(
                        controller: _alias,
                        enabled: !_saving,
                        decoration: InputDecoration(labelText: t.beam.deviceName),
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) async => _continue(),
                      ),
                      const SizedBox(height: 20),
                      FilledButton(onPressed: _saving ? null : _continue, child: Text(t.general.continueStr)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
