import 'dart:ui';

import 'package:flutter/material.dart';

class BeamGlassPanel extends StatelessWidget {
  final Widget child;

  const BeamGlassPanel({required this.child, super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    const radius = BorderRadius.all(Radius.circular(24));

    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Material(
          color: colors.surface.withValues(alpha: 0.8),
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: colors.outlineVariant),
          ),
          child: child,
        ),
      ),
    );
  }
}
