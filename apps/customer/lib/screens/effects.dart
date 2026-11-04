import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'diwali_art.dart';
import 'season.dart';
import 'shop.dart';

/// A soft light sweeping across [child], for outlines of content that is still loading. Still when the phone asks
/// for less motion.
class Shimmer extends StatefulWidget {
  const Shimmer({super.key, required this.child});
  final Widget child;

  @override
  State<Shimmer> createState() => _ShimmerState();
}

class _ShimmerState extends State<Shimmer> with SingleTickerProviderStateMixin {
  late final _t = AnimationController(vsync: this, duration: const Duration(milliseconds: 1300))..repeat();

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return widget.child;
    final c = context.colors;
    return AnimatedBuilder(
      animation: _t,
      child: widget.child,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcATop,
        shaderCallback: (rect) => LinearGradient(
          colors: [c.line, c.surface, c.line],
          stops: const [0.35, 0.5, 0.65],
          transform: _Slide(_t.value),
        ).createShader(rect),
        child: child,
      ),
    );
  }
}

class _Slide extends GradientTransform {
  const _Slide(this.t);
  final double t;

  @override
  Matrix4 transform(Rect bounds, {TextDirection? textDirection}) =>
      Matrix4.translationValues(bounds.width * (2 * t - 1), 0, 0);
}

/// The outline of a product card while it loads.
class _BoneCard extends StatelessWidget {
  const _BoneCard();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget bar(double w) => FractionallySizedBox(
          widthFactor: w,
          child: Container(height: 12, decoration: BoxDecoration(color: c.line, borderRadius: BorderRadius.circular(6))),
        );
    return Container(
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      clipBehavior: Clip.antiAlias,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(child: Container(color: c.line)),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 12, 10, 14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 8, children: [bar(0.4), bar(0.85), bar(0.55)]),
        ),
      ]),
    );
  }
}

/// A shimmering grid of card outlines, the same shape as the product grid.
class SkeletonGrid extends StatelessWidget {
  const SkeletonGrid({super.key, this.padding = const EdgeInsets.all(16)});
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Shimmer(
        child: GridView.builder(
          physics: const NeverScrollableScrollPhysics(),
          padding: padding,
          gridDelegate: productGridDelegate,
          itemCount: 6,
          itemBuilder: (_, _) => const _BoneCard(),
        ),
      );
}

/// A shimmering row of card outlines for a sideways strip.
class SkeletonRail extends StatelessWidget {
  const SkeletonRail({super.key, this.width = 172});
  final double width;

  @override
  Widget build(BuildContext context) => Shimmer(
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          itemCount: 4,
          separatorBuilder: (_, _) => const SizedBox(width: 12),
          itemBuilder: (_, _) => SizedBox(width: width, child: const _BoneCard()),
        ),
      );
}

/// A burst of confetti falling once over the screen, e.g. when an order is placed. Taps pass straight through.
class Confetti extends StatefulWidget {
  const Confetti({super.key});

  @override
  State<Confetti> createState() => _ConfettiState();
}

class _ConfettiState extends State<Confetti> with SingleTickerProviderStateMixin {
  late final _t = AnimationController(vsync: this, duration: const Duration(milliseconds: 2600))..forward();
  final _bits = List.generate(80, (i) => _Bit(math.Random(i)));

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return const SizedBox.shrink();
    if (isDiwali) return const DiwaliCelebration();
    final c = context.colors;
    final palette = [c.accent, c.ok, const Color(0xFFF5B83D), const Color(0xFF7C5CFF), const Color(0xFF2EB8E6)];
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: _t,
        builder: (context, _) => CustomPaint(painter: _ConfettiPainter(_bits, _t.value, palette), size: Size.infinite),
      ),
    );
  }
}

class _Bit {
  _Bit(math.Random r)
      : x = r.nextDouble(),
        delay = r.nextDouble() * 0.25,
        fall = 0.7 + r.nextDouble() * 0.6,
        sway = r.nextDouble() * math.pi * 2,
        spin = (r.nextDouble() - 0.5) * 14,
        colour = r.nextInt(5),
        long = r.nextBool();
  final double x, delay, fall, sway, spin;
  final int colour;
  final bool long;
}

class _ConfettiPainter extends CustomPainter {
  _ConfettiPainter(this.bits, this.t, this.palette);
  final List<_Bit> bits;
  final double t;
  final List<Color> palette;

  @override
  void paint(Canvas canvas, Size size) {
    for (final b in bits) {
      final p = ((t - b.delay) / (1 - b.delay)).clamp(0.0, 1.0);
      if (p == 0) continue;
      final y = -20 + (size.height + 40) * b.fall * p * p;
      final x = b.x * size.width + math.sin(b.sway + p * 9) * 18;
      final fade = p > 0.75 ? (1 - p) / 0.25 : 1.0;
      canvas
        ..save()
        ..translate(x, y)
        ..rotate(b.spin * p);
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromCenter(center: Offset.zero, width: b.long ? 12 : 7, height: 6), const Radius.circular(2)),
        Paint()..color = palette[b.colour].withValues(alpha: fade),
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ConfettiPainter old) => old.t != t;
}

/// Six dots flying out of a heart that was just filled.
class HeartBurst extends StatelessWidget {
  const HeartBurst({super.key, required this.t, required this.radius});

  /// 0 to 1 through the burst.
  final double t;
  final double radius;

  @override
  Widget build(BuildContext context) => isDiwali
      ? SparkBurst(t: t, radius: radius * 1.7)
      : IgnorePointer(child: CustomPaint(painter: _BurstPainter(t, radius, context.colors.accent)));
}

class _BurstPainter extends CustomPainter {
  _BurstPainter(this.t, this.radius, this.colour);
  final double t, radius;
  final Color colour;

  @override
  void paint(Canvas canvas, Size size) {
    if (t <= 0 || t >= 1) return;
    final centre = size.center(Offset.zero);
    final paint = Paint()..color = colour.withValues(alpha: 1 - t);
    for (var i = 0; i < 6; i++) {
      final a = i * math.pi / 3 - math.pi / 2;
      final d = radius * (0.6 + 0.9 * Curves.easeOut.transform(t));
      canvas.drawCircle(centre + Offset(math.cos(a), math.sin(a)) * d, 2.6 * (1 - t) + 0.8, paint);
    }
  }

  @override
  bool shouldRepaint(_BurstPainter old) => old.t != t;
}
