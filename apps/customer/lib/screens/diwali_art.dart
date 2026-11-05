import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

// Vestra's own Diwali art, drawn in code so it stays sharp and adds nothing to the download.
// Every moving part loops over one 12 second clock, t from 0 to 1.

const diwaliGold = Color(0xFFF7C75B);
const _ivory = Color(0xFFFFF4E0);
const _rani = Color(0xFFE0246F);
const _marigold = Color(0xFFF48B14);
const _peacock = Color(0xFF1BA6A6);
const _leaf = Color(0xFF3F8F4A);

const _still = AlwaysStoppedAnimation(0.2);

typedef _Draw = void Function(Canvas canvas, Size size, double t);

class _Art extends CustomPainter {
  _Art(this.t, this.draw) : super(repaint: t);
  final ValueListenable<double> t;
  final _Draw draw;

  @override
  void paint(Canvas canvas, Size size) => draw(canvas, size, t.value);

  @override
  bool shouldRepaint(_Art old) => old.draw != draw;
}

/// Runs a drawing on the clock. It holds still when the phone asks for less motion.
// shortcut: keeps ticking after it scrolls off Home, add a visibility check if low-end phones struggle.
class _Looping extends StatefulWidget {
  const _Looping(this.draw);
  final _Draw draw;

  @override
  State<_Looping> createState() => _LoopingState();
}

class _LoopingState extends State<_Looping> with SingleTickerProviderStateMixin {
  late final _clock = AnimationController(vsync: this, duration: const Duration(seconds: 12))..addListener(_tick);

  // The scenes are slow ambient motion: drawing them 30 times a second (not every frame) halves their cost.
  final _frame = ValueNotifier(0.0);
  void _tick() {
    if ((_clock.value - _frame.value).abs() >= 1 / 360) _frame.value = _clock.value; // 1/360 of 12 s = 33 ms
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    MediaQuery.disableAnimationsOf(context) ? _clock.stop() : _clock.repeat();
  }

  @override
  void dispose() {
    _clock.dispose();
    _frame.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: CustomPaint(painter: _Art(MediaQuery.disableAnimationsOf(context) ? _still : _frame, widget.draw), size: Size.infinite),
      );
}

double _wave(double t, int cycles, [double phase = 0]) => math.sin((t * cycles + phase) * 2 * math.pi);
double _frac(double v) => v - v.floorToDouble();

Paint _stroke(Color color, double width) => Paint()
  ..color = color
  ..style = PaintingStyle.stroke
  ..strokeCap = StrokeCap.round
  ..strokeWidth = width;

void _halo(Canvas c, Offset at, double r, Color color) => c.drawCircle(
    at, r, Paint()..shader = RadialGradient(colors: [color, color.withValues(alpha: 0)]).createShader(Rect.fromCircle(center: at, radius: r)));

// The pieces -------------------------------------------------------------------------

void _flame(Canvas c, Offset base, double h, double t, double phase) {
  if (h < 0.5) return;
  final tall = h * (1 + 0.07 * _wave(t, 29, phase));
  final sway = h * (0.05 * _wave(t, 17, phase) + 0.025 * _wave(t, 41, phase * 2));
  _halo(c, base + Offset(0, -tall * 0.45), h * 1.7, const Color(0x66FFA733));
  _halo(c, base + Offset(0, -tall * 0.45), h * 0.8, const Color(0x99FFD27A));
  Path drop(double w, double high) => Path()
    ..moveTo(base.dx, base.dy)
    ..cubicTo(base.dx - w, base.dy - high * 0.22, base.dx - w * 0.6, base.dy - high * 0.58, base.dx + sway, base.dy - high)
    ..cubicTo(base.dx + w * 0.6, base.dy - high * 0.58, base.dx + w, base.dy - high * 0.22, base.dx, base.dy);
  final box = Rect.fromLTRB(base.dx - h, base.dy - tall, base.dx + h, base.dy);
  c.drawPath(
      drop(h * 0.3, tall),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFFFB02E), Color(0xFFFF7A1A), Color(0xFFFFC04D)],
        ).createShader(box));
  c.drawPath(drop(h * 0.15, tall * 0.68), Paint()..color = const Color(0xFFFFF6CF));
}

/// A clay diya with a dotted pattern; rect is the bowl, the flame rises above it.
void _diya(Canvas c, Rect r, double t, double phase, {double lit = 1}) {
  final w = r.width, h = r.height, cx = r.center.dx, lip = r.top + h * 0.24;
  c.drawOval(Rect.fromCenter(center: Offset(cx, r.bottom), width: w * 0.86, height: h * 0.2), Paint()..color = const Color(0x66000000));
  final body = Path()
    ..moveTo(r.left, lip)
    ..cubicTo(r.left + w * 0.05, r.bottom - h * 0.1, r.left + w * 0.3, r.bottom, cx, r.bottom)
    ..cubicTo(r.right - w * 0.3, r.bottom, r.right - w * 0.05, r.bottom - h * 0.1, r.right, lip)
    ..close();
  c.drawPath(
      body,
      Paint()
        ..shader = const LinearGradient(colors: [Color(0xFF7A2F10), Color(0xFFD9772F), Color(0xFFE9964A), Color(0xFF8A3A14)], stops: [0, 0.42, 0.56, 1])
            .createShader(r));
  final dot = Paint()..color = diwaliGold;
  for (var i = 1; i < 10; i++) {
    final f = i / 10;
    final x = r.left + w * (0.1 + 0.8 * f);
    final y = lip + h * 0.3 + h * 0.2 * (1 - math.pow(2 * f - 1, 2));
    c.drawCircle(Offset(x, y), w * 0.012 + 0.4, dot);
  }
  final rim = Rect.fromCenter(center: Offset(cx, lip), width: w, height: h * 0.42);
  c.drawOval(rim, Paint()..shader = const RadialGradient(colors: [Color(0xFFFFB347), Color(0xFF6B2A0C)]).createShader(rim));
  c.drawOval(rim, _stroke(diwaliGold, 1.1));
  _flame(c, Offset(cx, lip), w * 0.62 * lit, t, phase);
}

void _marigoldFlower(Canvas c, Offset at, double r, {bool yellow = false}) {
  final outer = Paint()..color = yellow ? const Color(0xFFF2B21C) : _marigold;
  final mid = Paint()..color = yellow ? const Color(0xFFFFD24A) : const Color(0xFFFFA92B);
  void ring(double radius, int n, double size, Paint p, double turn) {
    for (var i = 0; i < n; i++) {
      final a = turn + i * 2 * math.pi / n;
      c.drawCircle(at + Offset(math.cos(a), math.sin(a)) * radius, size, p);
    }
  }

  ring(r * 0.72, 9, r * 0.34, outer, 0);
  ring(r * 0.38, 6, r * 0.3, mid, 0.5);
  c.drawCircle(at, r * 0.26, Paint()..color = const Color(0xFFFFDE7A));
}

void _mangoLeaf(Canvas c, Offset at, double angle, double size) {
  c.save();
  c.translate(at.dx, at.dy);
  c.rotate(angle);
  c.drawPath(
      Path()
        ..moveTo(0, 0)
        ..quadraticBezierTo(size * 0.42, size * 0.5, 0, size * 1.4)
        ..quadraticBezierTo(-size * 0.42, size * 0.5, 0, 0),
      Paint()..color = _leaf);
  c.restore();
}

/// A kandil: the paper star lantern, on a string that sways from its anchor.
void _kandil(Canvas c, Offset anchor, double string, double s, double swing) {
  c.save();
  c.translate(anchor.dx, anchor.dy);
  c.rotate(swing);
  c.drawLine(Offset.zero, Offset(0, string), _stroke(diwaliGold, 1));
  c.translate(0, string + s);
  _halo(c, Offset.zero, s * 2.6, const Color(0x66FFB347));
  final line = _stroke(diwaliGold, 0.9);
  void piece(List<Offset> pts, Color color) {
    final p = Path()..addPolygon(pts, true);
    c.drawPath(p, Paint()..color = color);
    c.drawPath(p, line);
  }

  for (var i = -2; i <= 2; i++) {
    c.drawLine(Offset(i * s * 0.13, s * 0.95), Offset(i * s * 0.17, s * (1.95 - 0.1 * i.abs())), _stroke(i.isEven ? diwaliGold : _marigold, 1.2));
  }
  for (final m in const [-1.0, 1.0]) {
    piece([Offset(m * s * 0.55, 0), Offset(m * s * 1.1, -s * 0.5), Offset(m * s * 0.3, -s * 0.52)], _marigold);
    piece([Offset(m * s * 0.55, 0), Offset(m * s * 1.1, s * 0.5), Offset(m * s * 0.3, s * 0.52)], _peacock);
  }
  final diamond = [Offset(0, -s), Offset(s * 0.62, 0), Offset(0, s), Offset(-s * 0.62, 0)];
  final core = Path()..addPolygon(diamond, true);
  c.drawPath(
      core,
      Paint()
        ..shader = const RadialGradient(colors: [Color(0xFFFFE38F), _rani]).createShader(Rect.fromCircle(center: Offset.zero, radius: s)));
  c.drawPath(core, line);
  piece([Offset(-s * 0.22, -s * 1.22), Offset(s * 0.22, -s * 1.22), Offset(s * 0.12, -s * 0.95), Offset(-s * 0.12, -s * 0.95)], diwaliGold);
  c.restore();
}

void _rangoli(Canvas c, Offset at, double r) {
  c.save();
  c.translate(at.dx, at.dy);
  void petals(int n, double from, double to, double width, Color color, double turn) {
    for (var i = 0; i < n; i++) {
      c.save();
      c.rotate(turn + i * 2 * math.pi / n);
      c.drawPath(
          Path()
            ..moveTo(0, -from)
            ..quadraticBezierTo(width, -(from + to) / 2, 0, -to)
            ..quadraticBezierTo(-width, -(from + to) / 2, 0, -from),
          Paint()..color = color);
      c.restore();
    }
  }

  c.drawCircle(Offset.zero, r, Paint()..color = const Color(0xFF2B0F3F));
  c.drawCircle(Offset.zero, r, _stroke(diwaliGold, r * 0.04 + 0.4));
  petals(8, r * 0.3, r * 0.95, r * 0.34, _rani, 0);
  petals(8, r * 0.34, r * 0.72, r * 0.18, _peacock, 0);
  petals(8, r * 0.28, r * 0.82, r * 0.24, _marigold, math.pi / 8);
  petals(8, r * 0.3, r * 0.6, r * 0.1, const Color(0xFFFFE08A), math.pi / 8);
  c.drawCircle(Offset.zero, r * 0.3, Paint()..color = diwaliGold);
  petals(6, 0, r * 0.26, r * 0.1, _rani, 0);
  c.drawCircle(Offset.zero, r * 0.07, Paint()..color = const Color(0xFFFFF6CF));
  final bead = Paint()..color = diwaliGold;
  for (var i = 0; i < 24; i++) {
    final a = i * 2 * math.pi / 24;
    c.drawCircle(Offset(math.cos(a), math.sin(a)) * r * 0.98, r * 0.022 + 0.25, bead);
  }
  c.restore();
}

void _lotus(Canvas c, Offset at, double s) {
  for (final (angle, color) in const [(-1.15, Color(0xFFB81C5E)), (1.15, Color(0xFFB81C5E)), (-0.6, _rani), (0.6, _rani), (0.0, Color(0xFFFF5C93))]) {
    c.save();
    c.translate(at.dx, at.dy);
    c.rotate(angle);
    c.drawPath(
        Path()
          ..moveTo(0, 0)
          ..quadraticBezierTo(s * 0.48, -s * 0.55, 0, -s * 1.15)
          ..quadraticBezierTo(-s * 0.48, -s * 0.55, 0, 0),
        Paint()..color = color);
    c.restore();
  }
  c.drawCircle(at + Offset(0, -s * 0.1), s * 0.14, Paint()..color = diwaliGold);
}

void _firework(Canvas c, Offset at, double r, double t, double phase, Color color) {
  final age = _frac(t * 2 + phase);
  if (age > 0.72) return; // the sky rests between bursts
  _burst(c, at, r, age / 0.72, phase, color);
}

/// A firework at [life], 0 to 1 from the bang to the last spark.
void _burst(Canvas c, Offset at, double r, double life, double phase, Color color) {
  if (life <= 0 || life >= 1) return;
  final open = r * (1 - math.pow(1 - life, 3));
  final fade = (1 - life * life).clamp(0.0, 1.0);
  _halo(c, at, open * 0.8, color.withValues(alpha: 0.2 * fade));
  for (var i = 0; i < 18; i++) {
    final a = i * 2 * math.pi / 18 + phase;
    final dir = Offset(math.cos(a), math.sin(a));
    final reach = open * (i.isEven ? 1 : 0.76);
    c.drawLine(at + dir * reach * 0.68, at + dir * reach, _stroke((i.isEven ? color : diwaliGold).withValues(alpha: fade), 1.1));
    c.drawCircle(at + dir * reach + Offset(0, life * 3), 1.3, Paint()..color = _ivory.withValues(alpha: fade));
  }
}

/// Marigold petals drifting down. [fall] counts how far they have come; each whole number is one trip down the screen.
void _petals(Canvas c, Size size, double fall, int count, {double fade = 1}) {
  const colours = [_marigold, Color(0xFFFFC233), _rani];
  for (var i = 0; i < count; i++) {
    final seed = i * 0.6180339887;
    final y = _frac(fall + seed) * (size.height + 24) - 12;
    final x = _frac(seed * 5.3) * size.width + 16 * math.sin((fall + seed) * 2 * math.pi * 2);
    c.save();
    c.translate(x, y);
    c.rotate((fall + seed) * 2 * math.pi * 3);
    c.drawOval(Rect.fromCenter(center: Offset.zero, width: 8, height: 4.4), Paint()..color = colours[i % 3].withValues(alpha: fade));
    c.restore();
  }
}

void _embers(Canvas c, Size size, double t, double fromY) {
  for (var i = 0; i < 26; i++) {
    final seed = i * 0.6180339887;
    final rise = _frac(t * 3 + seed);
    final x = _frac(seed * 3.7) * size.width + 8 * _wave(t, 5, seed);
    final y = fromY * (1 - rise);
    final alpha = math.sin(rise * math.pi) * 0.85;
    c.drawCircle(Offset(x, y), 0.9 + (i % 3) * 0.45, Paint()..color = diwaliGold.withValues(alpha: alpha));
  }
}

/// The jharokha, the carved window arch of a haveli.
Path archPath(Rect r) {
  final w = r.width;
  // The carved head keeps its shape on a tall window; only the straight sides grow.
  final h = math.min(r.height, w * 1.3);
  Offset p(double x, double y) => Offset(r.left + w * x, r.top + h * y);
  final lobe = Radius.circular(w * 0.13);
  return Path()
    ..moveTo(r.left, r.bottom)
    ..lineTo(p(0, 0.46).dx, p(0, 0.46).dy)
    ..arcToPoint(p(0.13, 0.31), radius: lobe)
    ..arcToPoint(p(0.31, 0.17), radius: lobe)
    ..quadraticBezierTo(p(0.43, 0.14).dx, p(0.43, 0.14).dy, p(0.5, 0).dx, p(0.5, 0).dy)
    ..quadraticBezierTo(p(0.57, 0.14).dx, p(0.57, 0.14).dy, p(0.69, 0.17).dx, p(0.69, 0.17).dy)
    ..arcToPoint(p(0.87, 0.31), radius: lobe)
    ..arcToPoint(p(1, 0.46), radius: lobe)
    ..lineTo(r.right, r.bottom)
    ..close();
}

// The scenes -------------------------------------------------------------------------

// Short enough that Home's first screen still shows something to shop below it.
const heroHeight = 300.0;

void _heroScene(Canvas c, Size size, double t) {
  final w = size.width, h = size.height, cx = w / 2;
  final floor = h * 0.86;
  final archW = math.min(w * 0.66, 280.0);
  final arch = Rect.fromLTRB(cx - archW / 2, h * 0.075, cx + archW / 2, floor + 4);

  _firework(c, Offset(w * 0.1, h * 0.46), 40, t, 0.1, _rani);
  _firework(c, Offset(w * 0.9, h * 0.4), 46, t, 0.45, diwaliGold);
  _firework(c, Offset(w * 0.08, h * 0.17), 30, t, 0.72, _peacock);
  _firework(c, Offset(w * 0.93, h * 0.14), 26, t, 0.28, _marigold);
  _petals(c, size, t * 3, 12, fade: 0.8);
  _kandil(c, Offset(w * 0.075, 0), h * 0.09, 17, 0.05 * _wave(t, 6));
  _kandil(c, Offset(w * 0.925, 0), h * 0.13, 17, 0.05 * _wave(t, 6, 0.4));

  // The floor fades into the page.
  c.drawRect(
      Rect.fromLTRB(0, floor - 2, w, h),
      Paint()
        ..shader = const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFF3A1650), Color(0x00170A24)])
            .createShader(Rect.fromLTRB(0, floor - 2, w, h)));

  final window = archPath(arch);
  c.drawPath(window, _stroke(const Color(0x66FFB347), 12)..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8));
  c.drawPath(
      window,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF250D38), Color(0xFF5E1650), Color(0xFFB23E28), Color(0xFFF2922E)],
          stops: [0, 0.58, 0.84, 1],
        ).createShader(arch));
  c.save();
  c.clipPath(window);
  // A lamp hangs from the peak, and sparks rise inside the window.
  _kandil(c, Offset(cx, arch.top), 18, 11, 0.04 * _wave(t, 6, 0.2));
  _embers(c, size, t, floor);
  c.restore();
  c.drawPath(window, _stroke(const Color(0xFF8E5A16), 6));
  c.drawPath(window, _stroke(diwaliGold, 2));

  // Marigolds and leaves along the sill.
  for (var i = 0; i < 9; i++) {
    final x = arch.left + arch.width * i / 8;
    _mangoLeaf(c, Offset(x, floor + 1), i.isEven ? 2.6 : -2.6, 7);
    _marigoldFlower(c, Offset(x, floor + 5), 6.2, yellow: i.isOdd);
  }

  c.save();
  c.translate(cx, floor + 24);
  c.scale(1, 0.3);
  _rangoli(c, Offset.zero, 74);
  c.restore();
  _lotus(c, Offset(w * 0.12, floor + 22), 19);
  _lotus(c, Offset(w * 0.88, floor + 22), 19);
  _diya(c, Rect.fromCenter(center: Offset(w * 0.25, floor + 24), width: 42, height: 22), t, 0.3);
  _diya(c, Rect.fromCenter(center: Offset(w * 0.75, floor + 24), width: 42, height: 22), t, 0.7);
  _diya(c, Rect.fromCenter(center: Offset(cx, floor + 6), width: 104, height: 48), t, 0);
}

void _toranScene(Canvas c, Size size, double t) {
  const swags = 3;
  final w = size.width;
  final span = w / swags;
  double dipAt(double f) => 1 + 2 * f * (1 - f) * 18;
  final wire = _stroke(const Color(0x99FFE2A8), 1);
  for (var s = 0; s < swags; s++) {
    final x0 = s * span;
    c.drawPath(
        Path()
          ..moveTo(x0, 1)
          ..quadraticBezierTo(x0 + span / 2, 19, x0 + span, 1),
        wire);
    for (var i = 0; i < 8; i++) {
      final f = i / 8;
      final at = Offset(x0 + span * f, dipAt(f));
      if (i.isEven) {
        _mangoLeaf(c, at, i % 4 == 0 ? 0.5 : -0.5, 5);
        _marigoldFlower(c, at, 5.2, yellow: i % 4 == 2);
      } else {
        final on = 0.55 + 0.45 * _wave(t, 9, i * 0.37 + s * 0.2);
        _halo(c, at, 7, diwaliGold.withValues(alpha: 0.6 * on));
        c.drawCircle(at, 1.8, Paint()..color = Color.lerp(const Color(0xFFB9791F), const Color(0xFFFFF0C4), on)!);
      }
    }
  }
  // Strands in the gap between the delivery time and the wallet.
  for (final (x, long, phase) in const [(0.5, 24.0, 0.0), (0.585, 38.0, 0.3), (0.67, 26.0, 0.6)]) {
    final top = Offset(w * x, 8);
    c.save();
    c.translate(top.dx, top.dy);
    c.rotate(0.05 * _wave(t, 6, phase));
    c.drawLine(Offset.zero, Offset(0, long), _stroke(diwaliGold, 0.9));
    _marigoldFlower(c, Offset(0, long * 0.5), 3.6, yellow: phase == 0.3);
    c.drawPath(
        Path()
          ..moveTo(0, long)
          ..quadraticBezierTo(4.5, long + 5, 0, long + 10)
          ..quadraticBezierTo(-4.5, long + 5, 0, long),
        Paint()..color = diwaliGold);
    c.restore();
  }
}

void _diyaRowScene(Canvas c, Size size, double t) {
  const n = 5;
  for (var i = 0; i < n; i++) {
    final big = i == 2;
    final bowl = big ? const Size(64, 30) : const Size(44, 22);
    final at = Offset(size.width * (i + 0.5) / n, size.height - bowl.height / 2 - 2);
    _diya(c, Rect.fromCenter(center: at, width: bowl.width, height: bowl.height), t, i * 0.23);
  }
}

void _loaderScene(Canvas c, Size size, double t) {
  for (var i = 0; i < 3; i++) {
    // Each lamp lights in turn, a beat after the one before it.
    final lit = math.sin(math.pi * (_frac(t * 10 - i * 0.2) / 0.6).clamp(0.0, 1.0));
    _diya(c, Rect.fromCenter(center: Offset(size.width * (i + 0.5) / 3, size.height - 8), width: 26, height: 13), t, i * 0.3, lit: lit);
  }
}

void _celebrationScene(Canvas c, Size size, double p) {
  const shots = [
    (0.0, 0.5, 0.3, _rani),
    (0.08, 0.18, 0.18, diwaliGold),
    (0.18, 0.84, 0.2, _peacock),
    (0.3, 0.3, 0.42, _marigold),
    (0.42, 0.72, 0.4, _rani),
    (0.55, 0.14, 0.28, diwaliGold),
    (0.66, 0.6, 0.16, _ivory),
  ];
  for (final (start, x, y, colour) in shots) {
    _burst(c, Offset(size.width * x, size.height * y), size.width * 0.3, (p - start) / 0.34, start * 7, colour);
  }
  _petals(c, size, p * 1.1 - 0.15, 46, fade: p > 0.8 ? (1 - p) / 0.2 : 1);
}

void _introBackdrop(Canvas c, Size size, double p) {
  final w = size.width, h = size.height;
  _burst(c, Offset(w * 0.2, h * 0.2), w * 0.28, (p - 0.26) / 0.5, 0.1, _rani);
  _burst(c, Offset(w * 0.8, h * 0.16), w * 0.3, (p - 0.36) / 0.5, 0.4, diwaliGold);
  _burst(c, Offset(w * 0.5, h * 0.09), w * 0.22, (p - 0.5) / 0.46, 0.7, _peacock);
  _burst(c, Offset(w * 0.12, h * 0.74), w * 0.2, (p - 0.44) / 0.5, 0.2, _marigold);
  _burst(c, Offset(w * 0.88, h * 0.78), w * 0.22, (p - 0.54) / 0.44, 0.6, _rani);
  _petals(c, size, p * 1.2 - 0.2, 34);
}

// The widgets ------------------------------------------------------------------------

/// Three lamps lighting in turn, while something loads.
class DiyaLoader extends StatelessWidget {
  const DiyaLoader({super.key});

  @override
  Widget build(BuildContext context) => const SizedBox(width: 108, height: 46, child: _Looping(_loaderScene));
}

/// The launch sky: fireworks and falling petals, at [progress] from 0 to 1.
class DiwaliIntroSky extends StatelessWidget {
  const DiwaliIntroSky({super.key, required this.progress});
  final double progress;

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _Art(_still, (c, s, _) => _introBackdrop(c, s, progress)), size: Size.infinite);
}

/// The lamp that lights as the app opens.
class DiwaliIntroLamp extends StatelessWidget {
  const DiwaliIntroLamp({super.key, required this.progress});
  final double progress;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: const Size(150, 128),
        painter: _Art(_still, (c, s, _) {
          final lit = Curves.easeOutBack.transform(((progress - 0.1) / 0.22).clamp(0.0, 1.0));
          final flameAt = Offset(s.width / 2, s.height * 0.55);
          _halo(c, flameAt, 230 * lit, const Color(0x55FF9A2E));
          // The flicker runs on a slower clock than the intro, to match the lamps on Home.
          _diya(c, Rect.fromCenter(center: Offset(s.width / 2, s.height - 26), width: 118, height: 52), progress * 0.2, 0, lit: lit);
        }),
      );
}

/// The Diwali logo's dot: where "vestra." has its pink dot, a diya flame. [lit] from 0 to 1 lights it.
class DiwaliLogoFlame extends StatelessWidget {
  const DiwaliLogoFlame({super.key, required this.lit, required this.progress, this.height = 56});
  final double lit, progress, height;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size(height * 0.46, height),
        // The base sits on the wordmark's baseline, about a quarter of the line above its bottom.
        painter: _Art(_still, (c, s, _) => _flame(c, Offset(s.width / 2, s.height * 0.76), s.height * 0.5 * lit, progress * 0.2, 0.5)),
      );
}

/// Fireworks and marigold petals, once over the screen: an order placed, money added. Taps pass through.
class DiwaliCelebration extends StatefulWidget {
  const DiwaliCelebration({super.key});

  @override
  State<DiwaliCelebration> createState() => _DiwaliCelebrationState();
}

class _DiwaliCelebrationState extends State<DiwaliCelebration> with SingleTickerProviderStateMixin {
  late final _t = AnimationController(vsync: this, duration: const Duration(milliseconds: 4200))..forward();

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: RepaintBoundary(child: CustomPaint(painter: _Art(_t, _celebrationScene), size: Size.infinite)),
      );
}

/// A small firework around a button: added to the bag, or saved to the wishlist.
class SparkBurst extends StatelessWidget {
  const SparkBurst({super.key, required this.t, required this.radius});

  /// 0 to 1 through the burst.
  final double t;
  final double radius;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: CustomPaint(painter: _Art(_still, (c, s, _) => _burst(c, s.center(Offset.zero), radius, t, 0.3, _rani))),
      );
}

/// New pages open through the arch window, with a gold edge. Dropped in as the theme's page transition.
class ArchPageTransitions extends PageTransitionsBuilder {
  const ArchPageTransitions();

  @override
  Widget buildTransitions<T>(PageRoute<T> route, BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation, Widget child) =>
      MediaQuery.disableAnimationsOf(context) ? child : _ArchReveal(animation: animation, behind: secondaryAnimation, child: child);
}

// [from] is the opening's size at t = 0, as a share of the full swing.
Rect _archOpening(Size s, double t, [double from = 0]) {
  final w = s.longestSide * 2.4 * (from + (1 - from) * t);
  return Rect.fromCenter(center: s.center(Offset(0, s.height * 0.1)), width: w, height: w * 1.35);
}

class _ArchClip extends CustomClipper<Path> {
  const _ArchClip(this.t, this.from);
  final double t, from;

  @override
  Path getClip(Size size) => archPath(_archOpening(size, t, from));

  @override
  bool shouldReclip(_ArchClip old) => old.t != t || old.from != from;
}

class _ArchReveal extends StatelessWidget {
  const _ArchReveal({required this.animation, required this.behind, required this.child});
  final Animation<double> animation, behind;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: Listenable.merge([animation, behind]),
        child: child,
        builder: (context, page) {
          // Opening starts fast and already page-sized, so the new page shows at once instead of after a slow empty
          // arch; closing (back) starts fast too and shrinks all the way.
          final closing = animation.status == AnimationStatus.reverse;
          final t = (closing ? Curves.easeInCubic : Curves.easeOutCubic).transform(animation.value);
          final from = closing ? 0.0 : 0.3;
          final open = t >= 1;
          // The same widgets at every step, so the page keeps its state when the opening finishes.
          return Transform.scale(
            scale: 1 - 0.04 * Curves.easeOut.transform(behind.value),
            child: Stack(fit: StackFit.expand, children: [
              ClipPath(clipper: _ArchClip(t, from), clipBehavior: open ? Clip.none : Clip.antiAlias, child: page),
              IgnorePointer(
                child: CustomPaint(
                  painter: _Art(_still, (c, s, _) {
                    if (open || t <= 0) return;
                    final edge = archPath(_archOpening(s, t, from));
                    c.drawPath(edge, _stroke(const Color(0x88FFB347), 9));
                    c.drawPath(edge, _stroke(diwaliGold, 2.5));
                  }),
                ),
              ),
            ]),
          );
        },
      );
}

/// The hanging marigold toran across the top of Home's header.
class HeaderToran extends StatelessWidget {
  const HeaderToran({super.key});

  @override
  Widget build(BuildContext context) => const _Looping(_toranScene);
}

/// A small rangoli, used beside festival headings.
class Rangoli extends StatelessWidget {
  const Rangoli({super.key, this.size = 26});
  final double size;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size.square(size),
        painter: _Art(_still, (c, s, _) => _rangoli(c, s.center(Offset.zero), s.width / 2)),
      );
}

/// A short garland under festival headings.
class GarlandDivider extends StatelessWidget {
  const GarlandDivider({super.key, this.width = 190});
  final double width;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size(width, 18),
        painter: _Art(_still, (c, s, _) {
          c.drawPath(
              Path()
                ..moveTo(0, 6)
                ..quadraticBezierTo(s.width / 2, 10.8, s.width, 6),
              _stroke(diwaliGold.withValues(alpha: 0.7), 1));
          for (var i = 0; i < 11; i++) {
            final f = i / 10;
            final at = Offset(s.width * f, 6 + 8 * f * (1 - f) * 1.2);
            if (i.isOdd) _mangoLeaf(c, at, i < 5 ? 0.7 : -0.7, 4);
            _marigoldFlower(c, at, i == 5 ? 6 : 4.4, yellow: i.isOdd);
          }
        }),
      );
}

/// The window arch shape, for photos.
class ArchClipper extends CustomClipper<Path> {
  const ArchClipper();

  @override
  Path getClip(Size size) => archPath(Offset.zero & size);

  @override
  bool shouldReclip(ArchClipper old) => false;
}

/// The gold edge of an arch photo, with a marigold at its peak.
class ArchFrame extends StatelessWidget {
  const ArchFrame({super.key});

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: CustomPaint(
          size: Size.infinite,
          painter: _Art(_still, (c, s, _) {
            c.drawPath(archPath(Offset.zero & s), _stroke(diwaliGold, 1.6));
            _marigoldFlower(c, Offset(s.width / 2, 5), 6.5);
          }),
        ),
      );
}

/// The top of the All tab: a lit window, lamps and fireworks.
class DiwaliHero extends StatelessWidget {
  const DiwaliHero({super.key});

  @override
  Widget build(BuildContext context) => Semantics(
        header: true,
        label: 'Happy Diwali. The festival of lights, at your door in minutes.',
        excludeSemantics: true,
        child: SizedBox(
          height: heroHeight,
          child: Stack(fit: StackFit.expand, children: [
            const _Looping(_heroScene),
            // Display words: the size is part of the drawing, so they stay put at large text sizes.
            MediaQuery.withNoTextScaling(
              child: Column(children: [
                const SizedBox(height: heroHeight * 0.24),
                Text('H A P P Y', style: context.text.labelMedium?.copyWith(color: _ivory, fontWeight: FontWeight.w800, letterSpacing: 2)),
                Text('Diwali', style: festiveDisplay(context, size: 48, color: diwaliGold)),
                const SizedBox(height: 2),
                SizedBox(
                  width: 180,
                  child: Text('The festival of lights, at your door in minutes',
                      textAlign: TextAlign.center,
                      style: context.text.bodySmall?.copyWith(color: _ivory, fontWeight: FontWeight.w700, height: 1.25)),
                ),
              ]),
            ),
          ]),
        ),
      );
}

/// Closes the All tab.
class DiwaliSignoff extends StatelessWidget {
  const DiwaliSignoff({super.key});

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Shubh Deepavali, from all of us at Vestra',
        excludeSemantics: true,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 84), // clears the floating Creators pill
          child: Column(children: [
            const SizedBox(width: 300, height: 84, child: _Looping(_diyaRowScene)),
            const SizedBox(height: 10),
            Text('Shubh Deepavali', style: editorial(context, size: 32)),
            const SizedBox(height: 2),
            Text('From all of us at Vestra', style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
          ]),
        ),
      );
}
