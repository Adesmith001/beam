import 'package:flutter/material.dart';
import 'package:localsend_app/gen/assets.gen.dart';

class BeamLogo extends StatelessWidget {
  final bool withText;
  final double size;
  final Color? textColor;

  const BeamLogo({required this.withText, this.size = 160, this.textColor, super.key});

  @override
  Widget build(BuildContext context) {
    final logo = Assets.img.logo512.image(
      width: size,
      height: size,
    );

    if (withText) {
      return Column(
        children: [
          logo,
          Text(
            'Beam',
            style: TextStyle(fontSize: 40, fontWeight: FontWeight.w800, letterSpacing: -1.5, color: textColor),
            textAlign: TextAlign.center,
          ),
        ],
      );
    } else {
      return logo;
    }
  }
}
