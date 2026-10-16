import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Colours for a glowing header: deep plum washed with a colour, a light glow and a warm one.
typedef GlowPalette = ({Color top, Color bottom, Color glow, Color warm});

GlowPalette glowPalette(Color hue) {
  const night = Color(0xFF14081A);
  return (
    top: Color.alphaBlend(hue.withValues(alpha: 0.35), night),
    bottom: Color.alphaBlend(hue.withValues(alpha: 0.88), night),
    glow: Color.lerp(hue, Colors.white, 0.35)!,
    warm: Color.lerp(hue, const Color(0xFFFFB84A), 0.65)!,
  );
}

/// The glowing header backdrop (customer home, console page titles): [palette] top to bottom, with two soft glows
/// drifting slowly behind [child]. "Remove animations" in system settings keeps the glow but stops the drift.
class GlowBackdrop extends StatefulWidget {
  const GlowBackdrop({super.key, required this.palette, required this.child});
  final GlowPalette palette;
  final Widget child;

  @override
  State<GlowBackdrop> createState() => _GlowBackdropState();
}

class _GlowBackdropState extends State<GlowBackdrop> with SingleTickerProviderStateMixin {
  late final _drift = AnimationController(vsync: this, duration: const Duration(seconds: 7));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _drift.stop();
    } else if (!_drift.isAnimating) {
      _drift.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _drift.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(children: [
        Positioned.fill(child: RepaintBoundary(child: CustomPaint(painter: _GlowPainter(widget.palette, _drift)))),
        widget.child,
      ]);
}

class _GlowPainter extends CustomPainter {
  _GlowPainter(this.p, this.drift) : super(repaint: drift);
  final GlowPalette p;
  final Animation<double> drift;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.clipRect(rect); // the glows are bigger than the box; don't tint what's around it
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [p.top, p.bottom])
            .createShader(rect),
    );
    final t = Curves.easeInOut.transform(drift.value);
    final w = size.width;
    // Capped so a wide console header gets distinct glows rather than one wash.
    _glow(canvas, Offset(w * (0.12 + 0.22 * t), 70 + 30 * t), math.min(w * 0.6, 260), p.glow.withValues(alpha: 0.38));
    _glow(canvas, Offset(w * (0.98 - 0.18 * t), 40 + 60 * (1 - t)), math.min(w * 0.5, 220), p.warm.withValues(alpha: 0.32));
  }

  void _glow(Canvas canvas, Offset centre, double radius, Color color) => canvas.drawCircle(
        centre,
        radius,
        Paint()
          ..shader = RadialGradient(colors: [color, color.withValues(alpha: 0)])
              .createShader(Rect.fromCircle(center: centre, radius: radius)),
      );

  @override
  bool shouldRepaint(_GlowPainter old) => old.p != p;
}
