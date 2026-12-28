import 'dart:math';

import 'package:flutter/material.dart';

/// Horizontal peak meter on a dB scale (-60..0 dBFS).
class LevelMeter extends StatelessWidget {
  const LevelMeter({super.key, required this.level, this.active = true});

  final double level; // linear 0..1
  final bool active;

  static double toFraction(double linear) {
    if (linear <= 0.001) return 0;
    final db = 20 * log(linear) / ln10;
    return ((db + 60) / 60).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final f = active ? toFraction(level) : 0.0;
    final color = f > 0.95 ? scheme.error : (f > 0.8 ? Colors.amber : scheme.primary);
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: SizedBox(
        height: 8,
        child: Stack(children: [
          Positioned.fill(child: ColoredBox(color: scheme.surfaceContainerHighest)),
          FractionallySizedBox(
            widthFactor: f,
            child: AnimatedContainer(duration: const Duration(milliseconds: 60), color: color),
          ),
        ]),
      ),
    );
  }
}
