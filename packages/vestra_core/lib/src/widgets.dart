import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import 'api.dart';
import 'format.dart';
import 'live.dart';
import 'theme.dart';

/// Shows a backend error (or any failure) as a snackbar.
void showError(BuildContext context, Object e) {
  final message = e is ApiException ? e.message : 'Something went wrong. Please try again.';
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

void showNote(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// Runs [action]; on failure shows the error and returns null.
Future<T?> attempt<T>(BuildContext context, Future<T> Function() action) async {
  try {
    return await action();
  } catch (e) {
    if (context.mounted) showError(context, e);
    return null;
  }
}

Color hexColor(String? hex, [Color fallback = const Color(0xFF888888)]) {
  final h = hex?.replaceFirst('#', '');
  if (h == null || h.length != 6) return fallback;
  return Color(int.parse('FF$h', radix: 16));
}

bool isLight(Color c) => c.computeLuminance() > 0.55;

/// The shape drawn on a product swatch, chosen from the category.
enum ItemKind { tee, dress, pants, lips, eyes, bottle, vase }

ItemKind kindFor(String? category) {
  final c = category ?? '';
  if (c.startsWith('home')) return ItemKind.vase;
  if (c.contains('dress')) return ItemKind.dress;
  if (c.contains('bottom')) return ItemKind.pants;
  if (c.contains('lips')) return ItemKind.lips;
  if (c.contains('eyes')) return ItemKind.eyes;
  if (c.contains('skin')) return ItemKind.bottle;
  return ItemKind.tee;
}

class _KindPainter extends CustomPainter {
  _KindPainter(this.kind, this.color);
  final ItemKind kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 64, size.height / 64);
    final p = Path();
    switch (kind) {
      case ItemKind.tee:
        p
          ..moveTo(22, 10)
          ..lineTo(10, 16)
          ..lineTo(14, 28)
          ..lineTo(20, 25)
          ..lineTo(20, 54)
          ..lineTo(44, 54)
          ..lineTo(44, 25)
          ..lineTo(50, 28)
          ..lineTo(54, 16)
          ..lineTo(42, 10)
          ..cubicTo(40, 14, 36, 16, 32, 16)
          ..cubicTo(28, 16, 24, 14, 22, 10);
      case ItemKind.dress:
        p
          ..moveTo(26, 8)
          ..lineTo(38, 8)
          ..lineTo(36, 18)
          ..lineTo(46, 56)
          ..lineTo(18, 56)
          ..lineTo(28, 18);
      case ItemKind.pants:
        p
          ..moveTo(20, 8)
          ..lineTo(44, 8)
          ..lineTo(48, 56)
          ..lineTo(36, 56)
          ..lineTo(32, 26)
          ..lineTo(28, 56)
          ..lineTo(16, 56);
      case ItemKind.lips:
        p
          ..addRRect(RRect.fromLTRBR(25, 30, 39, 56, const Radius.circular(2)))
          ..moveTo(27, 30)
          ..lineTo(29, 14)
          ..lineTo(37, 9)
          ..lineTo(37, 30);
      case ItemKind.eyes:
        p
          ..addRRect(RRect.fromLTRBR(28, 18, 36, 58, const Radius.circular(2)))
          ..moveTo(28, 18)
          ..lineTo(32, 6)
          ..lineTo(36, 18);
      case ItemKind.bottle:
        p
          ..addRect(const Rect.fromLTRB(28, 8, 36, 16))
          ..addRRect(RRect.fromLTRBR(23, 16, 41, 56, const Radius.circular(4)));
      case ItemKind.vase:
        p
          ..moveTo(27, 8)
          ..lineTo(37, 8)
          ..lineTo(36, 18)
          ..cubicTo(48, 26, 48, 48, 40, 56)
          ..lineTo(24, 56)
          ..cubicTo(16, 48, 16, 26, 28, 18);
    }
    p.close();
    canvas.drawPath(p, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_KindPainter old) => old.kind != kind || old.color != color;
}

/// Product picture: the photo when there is one, otherwise a colour swatch with the item's outline.
class ProductSwatch extends StatelessWidget {
  const ProductSwatch(
      {super.key, this.hex, this.category, this.image, this.tag, this.radius = 14, this.fit = BoxFit.cover, this.alignment = Alignment.center});
  final String? hex;
  final String? category;
  final String? image;
  final String? tag;
  final double radius;

  /// cover fills the box (cropping); contain shows the whole photo on a soft wash of the item's colour.
  final BoxFit fit;

  /// Which part of a cropped photo stays in view.
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final base = hexColor(hex);
    final fg = isLight(base) ? Colors.black.withValues(alpha: 0.18) : Colors.white.withValues(alpha: 0.82);
    final swatch = Container(
      color: base,
      alignment: Alignment.center,
      child: FractionallySizedBox(
        widthFactor: 0.5,
        heightFactor: 0.5,
        child: CustomPaint(painter: _KindPainter(kindFor(category), fg)),
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Stack(fit: StackFit.expand, children: [
        if (image != null && fit != BoxFit.cover) ColoredBox(color: Color.alphaBlend(base.withValues(alpha: 0.22), context.colors.surface)),
        image == null
            ? swatch
            : Image.network(
                imageUrl(image!),
                fit: fit,
                alignment: alignment,
                // The swatch stands in while the photo loads, and if it can't.
                frameBuilder: (_, child, frame, sync) => sync || frame != null ? child : swatch,
                errorBuilder: (_, _, _) => swatch,
              ),
        if (tag != null)
          Positioned(
            left: 8,
            top: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(6)),
              child: Text(tag!, style: context.text.labelSmall?.copyWith(color: context.colors.ink, letterSpacing: 0.3)),
            ),
          ),
      ]),
    );
  }
}

class StatusPill extends StatelessWidget {
  const StatusPill(this.label, {super.key, this.color});
  final String label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? context.colors.muted;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(color: c.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(99)),
      // On light pages the coloured wash eats contrast; a little ink keeps the label at 4.5:1.
      child: Text(label, style: context.text.labelSmall?.copyWith(
          color: Theme.of(context).brightness == Brightness.light ? Color.lerp(c, context.colors.ink, 0.2) : c, letterSpacing: 0.2)),
    );
  }
}

class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Text(text.toUpperCase(), style: context.text.labelSmall);
}

class PriceTag extends StatelessWidget {
  const PriceTag({super.key, required this.price, this.mrp, this.size = 15});
  final num price;
  final num? mrp;
  final double size;

  @override
  Widget build(BuildContext context) {
    final off = mrp == null ? 0 : percentOff(price, mrp!);
    return Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 6, children: [
      Text(rupees(price), style: TextStyle(fontSize: size + 1, fontWeight: FontWeight.w800, color: context.colors.ink)),
      if (off > 0) ...[
        Text(rupees(mrp), style: mono(context, size: size - 3, color: context.colors.muted)
            .copyWith(decoration: TextDecoration.lineThrough)),
        Text('$off% off', style: context.text.bodySmall?.copyWith(color: context.colors.ok, fontWeight: FontWeight.w700)),
      ],
    ]);
  }
}

/// Three glowing dots that rise in turn, with an optional line under them ("Searching for kurta…").
class Loader extends StatefulWidget {
  const Loader({super.key, this.label});
  final String? label;

  /// Replaces the dots while a festival look is on.
  static Widget? art;

  @override
  State<Loader> createState() => _LoaderState();
}

class _LoaderState extends State<Loader> with SingleTickerProviderStateMixin {
  late final _t = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100))..repeat();

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  Widget _dot(Color colour, int i) {
    // Each dot rises and brightens during its half of the cycle, a beat after the one before it.
    final phase = (_t.value - i * 0.16) % 1.0;
    final lift = math.sin(math.pi * (phase / 0.5).clamp(0.0, 1.0));
    return Transform.translate(
      offset: Offset(0, -8 * lift),
      child: Container(
        width: 12,
        height: 12,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: colour.withValues(alpha: 0.45 + 0.55 * lift),
          boxShadow: [BoxShadow(color: colour.withValues(alpha: 0.45 * lift), blurRadius: 10)],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Semantics(
        label: widget.label ?? 'Loading',
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Loader.art ?? SizedBox(
            width: 60,
            height: 24,
            child: AnimatedBuilder(
              animation: _t,
              builder: (_, _) => Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [for (var i = 0; i < 3; i++) _dot(c.accent, i)],
              ),
            ),
          ),
          if (widget.label != null) ...[
            const SizedBox(height: 14),
            ExcludeSemantics(child: Text(widget.label!, textAlign: TextAlign.center, style: context.text.bodySmall)),
          ],
        ]),
      ),
    );
  }
}

/// What a screen shows when it couldn't load. Offline, it shows a pulsing "no signal" and tries again by itself every
/// few seconds, so the screen comes back on its own when the internet does.
class RetryPanel extends StatefulWidget {
  const RetryPanel({super.key, required this.error, required this.onRetry});
  final Object error;
  final Future<void> Function() onRetry;

  @override
  State<RetryPanel> createState() => _RetryPanelState();
}

class _RetryPanelState extends State<RetryPanel> with TickerProviderStateMixin {
  static const _every = 5;
  late final _spin = AnimationController(vsync: this, duration: const Duration(milliseconds: 800));
  late final _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1600));
  Timer? _tick;
  int _wait = _every;
  bool _busy = false;

  bool get _offline => widget.error is ApiException && (widget.error as ApiException).code == 'NETWORK';

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_offline || _busy) return;
      _wait <= 1 ? _retry() : setState(() => _wait--);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse.stop();
    } else if (!_pulse.isAnimating) {
      _pulse.repeat();
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _spin.dispose();
    _pulse.dispose();
    super.dispose();
  }

  Future<void> _retry() async {
    setState(() => _busy = true);
    _spin.repeat();
    await widget.onRetry(); // On success the screen replaces this panel.
    if (!mounted) return;
    _spin.stop();
    setState(() {
      _busy = false;
      _wait = _every;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final colour = _offline ? c.accent : c.warn;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 12), // fits the 320 px slots on home

        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            SizedBox(
              width: 120,
              height: 120,
              child: AnimatedBuilder(
                animation: _pulse,
                builder: (_, _) => Stack(alignment: Alignment.center, children: [
                  // Two rings spread out from the icon, half a beat apart.
                  for (final shift in [0.0, 0.5])
                    Builder(builder: (_) {
                      final t = (_pulse.value + shift) % 1.0;
                      return Container(
                        width: 56 + 64 * t,
                        height: 56 + 64 * t,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: colour.withValues(alpha: 0.5 * (1 - t)), width: 2),
                        ),
                      );
                    }),
                  Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: colour.withValues(alpha: 0.12),
                      boxShadow: [BoxShadow(color: colour.withValues(alpha: 0.25), blurRadius: 18)],
                    ),
                    child: Icon(_offline ? Icons.wifi_off_rounded : Icons.cloud_off_rounded, size: 30, color: colour),
                  ),
                ]),
              ),
            ),
            const SizedBox(height: 10),
            Text(_offline ? 'You\'re offline' : 'Couldn\'t load this', textAlign: TextAlign.center, style: context.text.titleLarge),
            const SizedBox(height: 6),
            Text(
              _offline
                  ? (_busy ? 'Trying to reconnect…' : 'Check your internet. Trying again in $_wait s.')
                  : widget.error is ApiException
                      ? (widget.error as ApiException).message
                      : 'Something went wrong. Please try again.',
              textAlign: TextAlign.center,
              style: context.text.bodyMedium?.copyWith(color: c.muted),
            ),
            const SizedBox(height: 18),
            OutlinedButton.icon(
              onPressed: _busy ? null : _retry,
              icon: RotationTransition(turns: _spin, child: const Icon(Icons.refresh_rounded)),
              label: Text(_busy ? 'Retrying' : 'Try again'),
            ),
          ]),
        ),
      ),
    );
  }
}

class MessagePanel extends StatelessWidget {
  const MessagePanel({super.key, required this.icon, required this.title, this.body, this.action, this.onAction});
  final IconData icon;
  final String title;
  final String? body;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 44, color: context.colors.muted),
              const SizedBox(height: 14),
              Text(title, textAlign: TextAlign.center, style: context.text.titleLarge),
              if (body != null) ...[
                const SizedBox(height: 6),
                Text(body!, textAlign: TextAlign.center, style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
              ],
              if (action != null) ...[
                const SizedBox(height: 18),
                OutlinedButton(onPressed: onAction, child: Text(action!)),
              ],
            ]),
          ),
        ),
      );
}

/// Loads data and rebuilds with it. With [every], it reloads on a timer (live screens like tracking).
/// Keeps showing the last good data while reloading; shows a retry panel only if the first load fails.
class Live<T> extends StatefulWidget {
  const Live({super.key, required this.load, required this.builder, this.every, this.topics, this.wrap, this.loadingLabel, this.placeholder});
  final Future<T> Function() load;
  final Widget Function(BuildContext context, T data, Future<void> Function() reload) builder;
  final Duration? every;

  /// Live event topics (e.g. {'order'}) that reload at once. While instant updates are on, [every] polls half as often.
  final Set<String>? topics;

  /// A line under the loading animation, e.g. 'Searching for "kurta"…'.
  final String? loadingLabel;

  /// Shown instead of the loading animation, e.g. a shimmering outline of the cards to come.
  final Widget? placeholder;

  /// Wraps the loading and error states, e.g. in a SliverToBoxAdapter when Live sits in a scroll view.
  final Widget Function(Widget child)? wrap;

  @override
  State<Live<T>> createState() => _LiveState<T>();
}

class _LiveState<T> extends State<Live<T>> {
  T? _data;
  Object? _error;
  bool _loaded = false;
  Timer? _timer;
  StreamSubscription<void>? _live;
  int _ticks = 0;
  int _latest = 0; // the newest reload: an older one answering late is dropped

  @override
  void initState() {
    super.initState();
    reload();
    if (widget.every != null) {
      _timer = Timer.periodic(widget.every!, (_) {
        if (widget.topics != null && liveConnected && (_ticks++).isOdd) return;
        reload();
      });
    }
    if (widget.topics != null) _live = onLive(widget.topics!, reload);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _live?.cancel();
    super.dispose();
  }

  Future<void> reload() async {
    final mine = ++_latest;
    try {
      final data = await widget.load();
      if (!mounted || mine != _latest) return;
      setState(() {
        _data = data;
        _error = null;
        _loaded = true;
      });
    } catch (e) {
      if (mounted && mine == _latest) setState(() => _error = e);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loaded) return widget.builder(context, _data as T, reload);
    final wrap = widget.wrap ?? (Widget w) => w;
    if (_error != null) return wrap(RetryPanel(error: _error!, onRetry: reload));
    return wrap(widget.placeholder ?? Loader(label: widget.loadingLabel));
  }
}

/// "Rider is here · 2:15", counting up from [since] (when the rider reached the store) every second.
class RiderHere extends StatelessWidget {
  const RiderHere({super.key, required this.since, this.style});
  final dynamic since;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => StreamBuilder<void>(
        stream: Stream.periodic(const Duration(seconds: 1)),
        builder: (context, _) {
          final s = math.max(0, DateTime.now().difference(parseTime(since) ?? DateTime.now()).inSeconds);
          return Text('Rider is here · ${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}',
              style: style ?? mono(context, weight: FontWeight.w700, color: context.colors.ok));
        },
      );
}

/// "2:41", counting down [seconds] from when it was given (a new value restarts it). Calls [onEnd] once at zero.
class Countdown extends StatefulWidget {
  const Countdown({super.key, required this.seconds, this.onEnd, this.style});
  final int seconds;
  final VoidCallback? onEnd;
  final TextStyle? style;

  @override
  State<Countdown> createState() => _CountdownState();
}

class _CountdownState extends State<Countdown> {
  late DateTime _end;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(Countdown old) {
    super.didUpdateWidget(old);
    if (old.seconds != widget.seconds) _start();
  }

  void _start() {
    _end = DateTime.now().add(Duration(seconds: widget.seconds));
    _tick?.cancel();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {});
      if (!DateTime.now().isBefore(_end)) {
        _tick?.cancel();
        widget.onEnd?.call();
      }
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final left = _end.difference(DateTime.now()).inSeconds.clamp(0, 99999);
    return Text('${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')}', style: widget.style ?? mono(context, weight: FontWeight.w700));
  }
}

/// A full-width button that shows a spinner while its async action runs.
class BusyButton extends StatefulWidget {
  const BusyButton({super.key, required this.onPressed, required this.child, this.outlined = false});
  final Future<void> Function()? onPressed;
  final Widget child;
  final bool outlined;

  @override
  State<BusyButton> createState() => _BusyButtonState();
}

class _BusyButtonState extends State<BusyButton> {
  bool _busy = false;

  Future<void> _run() async {
    setState(() => _busy = true);
    try {
      await widget.onPressed!();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final onPressed = widget.onPressed == null || _busy ? null : _run;
    final child = _busy
        ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5))
        : widget.child;
    return SizedBox(
      width: double.infinity,
      child: widget.outlined
          ? OutlinedButton(onPressed: onPressed, child: child)
          : FilledButton(onPressed: onPressed, child: child),
    );
  }
}

/// Asks a yes/no question inside the app.
Future<bool> confirm(BuildContext context, String title, String body, {String yes = 'Yes', String no = 'Not now'}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text(no)),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(64, 44)),
          onPressed: () => Navigator.pop(context, true),
          child: Text(yes),
        ),
      ],
    ),
  );
  return ok ?? false;
}

/// Narrow, centred column for phone-shaped screens when the app runs in a wide browser window.
class PhoneFrame extends StatelessWidget {
  const PhoneFrame({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: context.colors.bg,
        child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 480), child: child)),
      );
}

/// The Vestra wordmark: lowercase name with a magenta full stop.
class Wordmark extends StatelessWidget {
  const Wordmark({super.key, this.size = 28, this.suffix});
  final double size;
  final String? suffix;

  @override
  Widget build(BuildContext context) {
    final style = context.text.headlineMedium?.copyWith(
        fontFamily: 'Bricolage Grotesque', package: 'vestra_core', fontSize: size, fontWeight: FontWeight.w800, letterSpacing: -0.8);
    return Text.rich(TextSpan(style: style, children: [
      const TextSpan(text: 'vestra'),
      TextSpan(text: '.', style: TextStyle(color: context.colors.accent)),
      if (suffix != null)
        TextSpan(text: ' $suffix', style: style?.copyWith(fontWeight: FontWeight.w600, color: context.colors.muted)),
    ]));
  }
}

/// A number with a caption under it, for dashboards and summaries.
class StatTile extends StatelessWidget {
  const StatTile(this.label, this.value, {super.key, this.tone, this.onTap});
  final String label;
  final String value;
  final Color? tone;

  /// Opens what's behind the number; the tile then shows an arrow.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: context.colors.surface,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(16),
          child: Container(
            constraints: const BoxConstraints(minWidth: 150),
            padding: const EdgeInsets.all(14),
            child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Flexible(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  // One line always: a long value ("1h 26m") shrinks to fit a narrow tile instead of wrapping.
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(value, maxLines: 1, style: mono(context, size: 20, weight: FontWeight.w700, color: tone)),
                  ),
                  Text(label, style: context.text.bodySmall),
                ]),
              ),
              if (onTap != null) ...[
                const SizedBox(width: 8),
                Icon(Icons.arrow_outward_rounded, size: 16, color: context.colors.muted),
              ],
            ]),
          ),
        ),
      );
}

/// What a complaint is about: the label people see and its icon. Keys match support_tickets.kind.
const complaintKinds = <String, (String, IconData)>{
  'wrong_item': ('Wrong item delivered', Icons.swap_horiz_rounded),
  'damaged': ('Damaged or defective item', Icons.heart_broken_outlined),
  'missing_item': ('Item missing from my order', Icons.inventory_2_outlined),
  'late': ('Order arrived late', Icons.schedule_rounded),
  'rider': ('Problem with the rider', Icons.two_wheeler_rounded),
  'payment': ('Payment or refund issue', Icons.currency_rupee_rounded),
  'other': ('Something else', Icons.help_outline_rounded),
};

/// Documents a rider uploads before their first order: label, what the photo should show, icon.
/// Keys match kyc_documents.doc_type.
const kycDocs = <String, (String, String, IconData)>{
  'selfie': ('Profile photo', 'A selfie, clearly lit. No helmet, cap or sunglasses.', Icons.face_rounded),
  'aadhaar': ('Aadhaar card', 'Front of the card. Cover the first 8 digits with paper; we only need the last 4.', Icons.badge_outlined),
  'pan': ('PAN card', 'Front of the card, with your name and PAN readable. Needed for tax on your pay.', Icons.credit_card_outlined),
  'driving_licence': ('Driving licence', 'Front side, with every word readable.', Icons.credit_card_rounded),
  'vehicle_rc': ('Vehicle RC', 'Registration certificate of the bike you ride.', Icons.two_wheeler_rounded),
  'vehicle_photo': ('Vehicle photo', 'Your bike or scooter from the side, with the number plate showing.', Icons.photo_camera_back_outlined),
  'bank': ('Bank proof', 'Cancelled cheque or passbook page with your name and account number. Your pay goes here.', Icons.account_balance_outlined),
};

const bloodGroups = ['A+', 'A-', 'B+', 'B-', 'AB+', 'AB-', 'O+', 'O-'];

/// Takes or picks a photo, shrinks it, and uploads it privately into [bucket]. Returns its path, or null if
/// the person cancels. [camera] true or false skips the "camera or gallery" sheet.
Future<String?> pickPrivatePhoto(BuildContext context, String bucket, {bool selfie = false, bool? camera}) async {
  final photo = await pickPhoto(context, selfie: selfie, camera: camera);
  return photo == null ? null : uploadPrivate(bucket, photo.$1, photo.$2);
}

/// Takes or picks a photo and shrinks it, keeping it on the phone. Returns its bytes and extension (jpeg, png or
/// webp), or null if the person cancels.
Future<(Uint8List, String)?> pickPhoto(BuildContext context, {bool selfie = false, bool? camera, double size = 1600}) async {
  final source = camera != null ? (camera ? ImageSource.camera : ImageSource.gallery) : await showModalBottomSheet<ImageSource>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.photo_camera_outlined),
          title: Text(selfie ? 'Take a selfie' : 'Take a photo'),
          onTap: () => Navigator.pop(context, ImageSource.camera),
        ),
        ListTile(
          leading: const Icon(Icons.photo_library_outlined),
          title: const Text('Choose from gallery'),
          onTap: () => Navigator.pop(context, ImageSource.gallery),
        ),
      ]),
    ),
  );
  if (source == null) return null;
  final file = await ImagePicker().pickImage(
    source: source,
    maxWidth: size,
    maxHeight: size,
    imageQuality: 80,
    preferredCameraDevice: selfie ? CameraDevice.front : CameraDevice.rear,
  );
  if (file == null) return null;
  final name = file.name.toLowerCase();
  final ext = name.endsWith('.png') ? 'png' : (name.endsWith('.webp') ? 'webp' : 'jpeg');
  return (await file.readAsBytes(), ext);
}

/// Picks a short MP4 video from the gallery and uploads it into the signed-in person's folder of [bucket]. Returns
/// its path, or null if the person cancels.
Future<String?> pickPrivateVideo(String bucket) async {
  final file = await ImagePicker().pickVideo(source: ImageSource.gallery, maxDuration: const Duration(seconds: 60));
  if (file == null) return null;
  if (!file.name.toLowerCase().endsWith('.mp4')) throw ApiException('BAD_VIDEO', 'Use an MP4 video.');
  final bytes = await file.readAsBytes();
  if (bytes.length > 25 << 20) throw ApiException('UPLOAD', 'That video is too big. Use one under 25 MB.');
  return uploadPrivate(bucket, bytes, 'mp4');
}

/// A photo from a private bucket, opened with the signed-in person's access.
class PrivateImage extends StatelessWidget {
  const PrivateImage({super.key, required this.bucket, required this.path, this.fit = BoxFit.cover});
  final String bucket;
  final String path;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: privateFile(bucket, path),
        builder: (context, s) => s.hasData
            ? Image.memory(s.data!, fit: fit, gaplessPlayback: true)
            : ColoredBox(
                color: context.colors.tint,
                child: Center(
                  child: s.hasError
                      ? Icon(Icons.broken_image_outlined, color: context.colors.muted)
                      : const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                ),
              ),
      );
}

/// Tappable thumbnails of private photos; a tap opens one full size with pinch-to-zoom.
class PhotoThumbs extends StatelessWidget {
  const PhotoThumbs({super.key, required this.bucket, required this.paths, this.size = 72});
  final String bucket;
  final List<String> paths;
  final double size;

  @override
  Widget build(BuildContext context) => Wrap(spacing: 8, runSpacing: 8, children: [
        for (final p in paths)
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => showPhoto(context, PrivateImage(bucket: bucket, path: p, fit: BoxFit.contain)),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox.square(dimension: size, child: PrivateImage(bucket: bucket, path: p)),
            ),
          ),
      ]);
}

void showPhoto(BuildContext context, Widget photo) => showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        clipBehavior: Clip.antiAlias,
        child: Stack(children: [
          InteractiveViewer(maxScale: 5, child: photo),
          Positioned(
            top: 6,
            right: 6,
            child: IconButton.filledTonal(
              tooltip: 'Close',
              icon: const Icon(Icons.close_rounded),
              onPressed: () => Navigator.pop(context),
            ),
          ),
        ]),
      ),
    );
