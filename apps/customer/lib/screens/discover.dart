import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'product.dart';
import 'wishlist.dart';

/// Swipe to discover: right saves to the wishlist, left skips. The deck learns from each swipe.
class DiscoverScreen extends StatefulWidget {
  const DiscoverScreen({super.key});

  @override
  State<DiscoverScreen> createState() => _DiscoverScreenState();
}

class _DiscoverScreenState extends State<DiscoverScreen> with SingleTickerProviderStateMixin {
  final _deck = <Json>[];
  final _done = <(Json, bool)>[]; // swiped cards, newest last, for undo
  bool _loading = true;
  Object? _error;
  Offset _drag = Offset.zero;
  late final _fly = AnimationController(vsync: this, duration: const Duration(milliseconds: 260));
  Animation<Offset>? _flight;

  @override
  void initState() {
    super.initState();
    _fly.addListener(() => setState(() => _drag = _flight!.value));
    _more();
  }

  @override
  void dispose() {
    _fly.dispose();
    super.dispose();
  }

  Future<void> _more() async {
    try {
      final next = asList(await api('discover_deck', {'p_store': app.storeId, 'p_limit': 20}));
      final have = {for (final c in _deck) c['id'], for (final (c, _) in _done) c['id']};
      if (mounted) setState(() => _deck.addAll(next.where((c) => !have.contains(c['id']))));
    } catch (e) {
      _error = e;
    }
    if (mounted) setState(() => _loading = false);
  }

  /// Animates the top card to [to]; when it leaves the screen, records the swipe.
  Future<void> _animate(Offset to, {bool? liked}) async {
    _flight = Tween(begin: _drag, end: to).animate(CurvedAnimation(parent: _fly, curve: Curves.easeOutCubic));
    await _fly.forward(from: 0);
    if (liked == null) return;
    final card = _deck.removeAt(0);
    setState(() {
      _drag = Offset.zero;
      _done.add((card, liked));
    });
    HapticFeedback.selectionClick();
    if (!mounted) return;
    await attempt(context, () async {
      await api('discover_swipe', {'p_product': card['id'], 'p_liked': liked});
      if (liked) await app.loadWishlist();
    });
    if (_deck.length < 4) await _more();
  }

  void _swipe(bool liked) {
    if (_deck.isEmpty || _fly.isAnimating) return;
    final w = MediaQuery.sizeOf(context).width;
    _animate(Offset(liked ? w * 1.4 : -w * 1.4, _drag.dy + 40), liked: liked);
  }

  Future<void> _undo() async {
    if (_done.isEmpty || _fly.isAnimating) return;
    final (card, liked) = _done.removeLast();
    setState(() => _deck.insert(0, card));
    await attempt(context, () async {
      await api('discover_undo', {'p_product': card['id']});
      if (liked) await app.loadWishlist();
    });
  }

  void _release(DragEndDetails d) {
    final w = MediaQuery.sizeOf(context).width;
    final vx = d.velocity.pixelsPerSecond.dx;
    if (_drag.dx.abs() > w * 0.28 || vx.abs() > 900) {
      _swipe((_drag.dx.abs() > w * 0.28 ? _drag.dx : vx) > 0);
    } else {
      _animate(Offset.zero);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final w = MediaQuery.sizeOf(context).width;
    final pull = (_drag.dx / (w * 0.28)).clamp(-1.0, 1.0);
    return Scaffold(
      appBar: AppBar(title: const Text('Discover'), actions: [
        IconButton(
          tooltip: 'Your wishlist',
          icon: const Icon(Icons.favorite_border_rounded),
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WishlistScreen())),
        ),
      ]),
      body: _loading
          ? const Loader(label: 'Picking pieces for you…')
          : _deck.isEmpty
              ? (_error != null
                  ? RetryPanel(error: _error!, onRetry: () async {
                      setState(() => _loading = true);
                      await _more();
                    })
                  : MessagePanel(
                      icon: Icons.auto_awesome_rounded,
                      title: 'You\'ve seen everything for now',
                      body: 'New pieces arrive every week. Your saves are in the wishlist.',
                      action: 'Open wishlist',
                      onAction: () => Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => const WishlistScreen())),
                    ))
              : Column(children: [
                  Text('Right to save · left to skip', style: context.text.bodySmall?.copyWith(color: c.muted)),
                  const SizedBox(height: 10),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: Stack(clipBehavior: Clip.none, children: [
                        if (_deck.length > 1)
                          Positioned.fill(
                            child: Transform.scale(scale: 0.94 + 0.06 * pull.abs(), child: _Card(product: _deck[1])),
                          ),
                        Positioned.fill(
                          child: GestureDetector(
                            onPanUpdate: (d) => setState(() => _drag += d.delta),
                            onPanEnd: _release,
                            onTap: () => Navigator.push(
                                context, MaterialPageRoute(builder: (_) => ProductScreen(id: _deck.first['id'] as String))),
                            child: Transform.translate(
                              offset: _drag,
                              child: Transform.rotate(
                                angle: _drag.dx / w * 0.35,
                                child: _Card(product: _deck.first, pull: pull),
                              ),
                            ),
                          ),
                        ),
                      ]),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 16, 24, 20),
                    child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                      _RoundButton(icon: Icons.close_rounded, label: 'Skip', colour: c.muted, onTap: () => _swipe(false)),
                      _RoundButton(
                          icon: Icons.undo_rounded, label: 'Undo', colour: c.ink, small: true, onTap: _done.isEmpty ? null : _undo),
                      _RoundButton(icon: Icons.favorite_rounded, label: 'Save', colour: c.accent, onTap: () => _swipe(true)),
                    ]),
                  ),
                ]),
    );
  }
}

/// One product as a big card, with SAVE or SKIP fading in as it is pulled ([pull] -1 to 1).
class _Card extends StatelessWidget {
  const _Card({required this.product, this.pull = 0});
  final Json product;
  final double pull;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final p = product;
    final price = p['price'] as num;
    final mrp = (p['mrp'] as num?) ?? price;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(28),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.18), blurRadius: 24, offset: const Offset(0, 10))],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(28),
        child: Stack(fit: StackFit.expand, children: [
          ProductSwatch(hex: p['colour_hex'] as String?, category: p['category'] as String?, image: p['image'] as String?, radius: 0),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.center,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Color(0xCC000000)],
              ),
            ),
          ),
          Positioned(
            left: 20,
            right: 20,
            bottom: 20,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${p['brand']}', style: context.text.titleSmall?.copyWith(color: Colors.white70)),
              Text('${p['title']}', style: context.text.headlineSmall?.copyWith(color: Colors.white)),
              const SizedBox(height: 6),
              Row(children: [
                Text(rupees(price), style: mono(context, size: 18, weight: FontWeight.w800, color: Colors.white)),
                if (mrp > price) ...[
                  const SizedBox(width: 8),
                  Text(rupees(mrp),
                      style: mono(context, color: Colors.white60).copyWith(decoration: TextDecoration.lineThrough)),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(color: c.ok, borderRadius: BorderRadius.circular(8)),
                    child: Text('${percentOff(price, mrp)}% OFF',
                        style: context.text.labelSmall?.copyWith(color: Colors.white, fontWeight: FontWeight.w800)),
                  ),
                ],
              ]),
            ]),
          ),
          if (pull > 0) _Stamp(text: 'SAVE', colour: c.accent, opacity: pull, left: true),
          if (pull < 0) _Stamp(text: 'SKIP', colour: Colors.white, opacity: -pull, left: false),
        ]),
      ),
    );
  }
}

class _Stamp extends StatelessWidget {
  const _Stamp({required this.text, required this.colour, required this.opacity, required this.left});
  final String text;
  final Color colour;
  final double opacity;
  final bool left;

  @override
  Widget build(BuildContext context) => Positioned(
        top: 28,
        left: left ? 24 : null,
        right: left ? null : 24,
        child: Opacity(
          opacity: opacity,
          child: Transform.rotate(
            angle: (left ? -1 : 1) * math.pi / 14,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              decoration: BoxDecoration(border: Border.all(color: colour, width: 3), borderRadius: BorderRadius.circular(10)),
              child: Text(text, style: context.text.headlineSmall?.copyWith(color: colour, fontWeight: FontWeight.w900, letterSpacing: 2)),
            ),
          ),
        ),
      );
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({required this.icon, required this.label, required this.colour, required this.onTap, this.small = false});
  final IconData icon;
  final String label;
  final Color colour;
  final VoidCallback? onTap;
  final bool small;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final size = small ? 52.0 : 68.0;
    return Semantics(
      button: true,
      label: label,
      child: Material(
        color: c.surface,
        shape: const CircleBorder(),
        elevation: 4,
        shadowColor: Colors.black26,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: size,
            height: size,
            child: Icon(icon, color: onTap == null ? c.line : colour, size: small ? 24 : 32),
          ),
        ),
      ),
    );
  }
}
