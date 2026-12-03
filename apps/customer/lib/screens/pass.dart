import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../payment.dart';
import '../state.dart';
import 'wallet.dart';

/// The Pass's price in paise (my_pass, else the usual ₹149).
num _price() => (app.pass?['price'] as num?) ?? 14900;

/// "/ month" for the usual 30 days, else "/ 45 days".
String _per() => switch (app.pass?['days'] ?? 30) { 30 => '/ month', final d => '/ $d days' };

/// The Pass's colours, the same in light and dark mode: deep plum into Vestra pink, so white text always reads.
GlowPalette _palette(BuildContext context) => glowPalette(context.colors.accent);

LinearGradient _gradient(BuildContext context) {
  final p = _palette(context);
  return LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [p.top, Color.lerp(p.top, p.bottom, 0.75)!],
  );
}

/// "vestra. pass" in the wordmark's face, white with a pink full stop.
class _PassMark extends StatelessWidget {
  const _PassMark({this.size = 22});
  final double size;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
        fontFamily: 'Bricolage Grotesque', package: 'vestra_core', fontSize: size, fontWeight: FontWeight.w800, letterSpacing: -0.6,
        color: Colors.white, height: 1);
    return Text.rich(TextSpan(style: style, children: [
      const TextSpan(text: 'vestra'),
      TextSpan(text: '.', style: TextStyle(color: _palette(context).glow)),
      TextSpan(text: ' pass', style: style.copyWith(fontWeight: FontWeight.w600, color: Colors.white.withValues(alpha: 0.8))),
    ]));
  }
}

/// A slim Pass strip for the bag: the saving on this order, or what the Pass would save ([onTap] opens it).
class PassStrip extends StatelessWidget {
  const PassStrip({super.key, required this.text, this.onTap});
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(gradient: _gradient(context), borderRadius: BorderRadius.circular(12)),
        clipBehavior: Clip.antiAlias,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(children: [
                const Icon(Icons.workspace_premium_rounded, size: 18, color: Colors.white),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(text, style: context.text.bodyMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w700)),
                ),
                if (onTap != null) const Icon(Icons.chevron_right_rounded, color: Colors.white),
              ]),
            ),
          ),
        ),
      );
}

/// Account's Vestra Pass card: a small version of the Pass, with what it gives and its price, or, while it's on, till
/// when and what it saved.
class PassCard extends StatelessWidget {
  const PassCard({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final p = app.pass;
          // Not loaded, or off sale for someone who doesn't hold one: nothing to show.
          if (p == null || (!app.passActive && p['enabled'] == false)) return const SizedBox.shrink();
          return Container(
            decoration: BoxDecoration(
              gradient: _gradient(context),
              borderRadius: BorderRadius.circular(18),
              boxShadow: [BoxShadow(color: _palette(context).bottom.withValues(alpha: 0.35), blurRadius: 18, offset: const Offset(0, 6))],
            ),
            clipBehavior: Clip.antiAlias,
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PassScreen())),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 10, 14),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          const _PassMark(size: 18),
                          if (app.passActive) ...[const SizedBox(width: 8), const _MemberBadge(small: true)],
                        ]),
                        const SizedBox(height: 6),
                        Text(
                          app.passActive
                              ? 'Active till ${dayMonth(p['ends_at'])} · you saved ${rupees(p['saved_total'] as num? ?? 0)}'
                              : 'Free delivery on every order for ${rupees(_price())}${_per().replaceFirst('/ ', '/')}',
                          style: context.text.bodyMedium?.copyWith(color: Colors.white.withValues(alpha: 0.92), fontWeight: FontWeight.w600),
                        ),
                      ]),
                    ),
                    const Icon(Icons.chevron_right_rounded, color: Colors.white),
                  ]),
                ),
              ),
            ),
          );
        },
      );
}

class _MemberBadge extends StatelessWidget {
  const _MemberBadge({this.small = false});
  final bool small;

  @override
  Widget build(BuildContext context) => Container(
        padding: EdgeInsets.symmetric(horizontal: small ? 7 : 10, vertical: small ? 2 : 4),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(99)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.verified_rounded, size: small ? 12 : 15, color: _palette(context).top),
          const SizedBox(width: 4),
          Text('Member',
              style: TextStyle(
                  fontSize: small ? 11 : 13, fontWeight: FontWeight.w800, color: _palette(context).top, letterSpacing: 0.2)),
        ]),
      );
}

/// A soft light band that sweeps across the Pass now and then. Off when the phone asks for less motion.
class _Shine extends StatefulWidget {
  const _Shine();

  @override
  State<_Shine> createState() => _ShineState();
}

class _ShineState extends State<_Shine> with SingleTickerProviderStateMixin {
  late final _run = AnimationController(vsync: this, duration: const Duration(milliseconds: 4200))..repeat();

  @override
  void dispose() {
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return const SizedBox.shrink();
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: _run,
        builder: (_, _) {
          // The first third of each run is the sweep; the rest is a pause.
          final t = Curves.easeInOut.transform((_run.value * 3).clamp(0.0, 1.0));
          return FractionalTranslation(
            translation: Offset(-1.2 + 2.4 * t, 0),
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  stops: const [0.35, 0.5, 0.65],
                  colors: [Colors.white.withValues(alpha: 0), Colors.white.withValues(alpha: 0.16), Colors.white.withValues(alpha: 0)],
                  transform: const GradientRotation(0.35),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// One benefit row: icon, what you get, and a line on what it means.
typedef _Benefit = (IconData, String, String);

/// The benefits from my_pass, each with its icon and a short explainer (by what it's about).
List<_Benefit> _benefits() {
  final texts = [for (final b in app.pass?['benefits'] as List? ?? const []) '$b']; // plain strings, so not asList
  return [
    for (final t in texts.isEmpty
        ? const ['Free delivery on every order', 'No high-demand or rain fee', 'Free try at the door', 'Join sale drops early']
        : texts)
      switch (t.toLowerCase()) {
        final s when s.contains('rain') || s.contains('demand') => (Icons.umbrella_rounded, t, 'Even when riders are busy or it\'s pouring.'),
        final s when s.contains('try') => (Icons.checkroom_rounded, t, 'Try pieces on at your door. Keep only what you love.'),
        final s when s.contains('drop') || s.contains('sale') => (Icons.bolt_rounded, t, 'Get in line before everyone else.'),
        final s when s.contains('deliver') => (Icons.delivery_dining_rounded, t, 'Any bag size, on every rider order.'),
        _ => (Icons.check_circle_rounded, t, ''),
      },
  ];
}

/// Vestra Pass: what it gives, the price, and buying it: from the wallet when it covers the price, or online.
class PassScreen extends StatefulWidget {
  const PassScreen({super.key});

  @override
  State<PassScreen> createState() => _PassScreenState();
}

class _PassScreenState extends State<PassScreen> {
  bool _onlineOff = false; // online payment failed to start here (not set up yet): only the wallet is offered

  @override
  void initState() {
    super.initState();
    app.loadPass();
  }

  Future<void> _buy({required bool wallet}) async {
    final r = asJson(await api('pass_buy', {'p_use_wallet': wallet}));
    if (r['paid'] != true) {
      final bool paid;
      if (!mounted) return;
      try {
        paid = await payPass(context, r);
      } catch (e) {
        if (e is ApiException) rethrow; // our own answer (e.g. PASS_OFF): shown as it is
        // The payment service didn't start (no online payments here yet): say so, and keep the wallet way open.
        if (!mounted) return;
        setState(() => _onlineOff = true);
        showNote(context, 'Online payment is coming soon.${app.walletBalance >= _price() ? ' Pay from your wallet instead.' : ''}');
        return;
      }
      if (!paid) return;
    }
    await Future.wait([app.loadPass(), app.loadWallet()]);
    if (!mounted) return;
    showNote(context, app.passActive ? 'Your Vestra Pass is on.' : 'Paid. Your Pass turns on as soon as the payment is confirmed.');
  }

  Widget _hero(BuildContext context, Json p) {
    final still = MediaQuery.disableAnimationsOf(context);
    final saved = (p['saved_total'] as num?) ?? 0;
    final white70 = Colors.white.withValues(alpha: 0.78);
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        boxShadow: [BoxShadow(color: _palette(context).bottom.withValues(alpha: 0.45), blurRadius: 32, offset: const Offset(0, 12))],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(26),
        child: GlowBackdrop(
          palette: _palette(context),
          child: Stack(children: [
            const Positioned.fill(child: _Shine()),
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 22, 22, 24),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  const Expanded(child: _PassMark(size: 26)),
                  if (app.passActive) const _MemberBadge(),
                ]),
                const SizedBox(height: 26),
                if (app.passActive) ...[
                  Text('You saved', style: context.text.titleSmall?.copyWith(color: white70)),
                  // Counts up to the total once; straight to it when the phone asks for less motion.
                  TweenAnimationBuilder<double>(
                    tween: Tween(begin: 0, end: saved.toDouble()),
                    duration: still ? Duration.zero : const Duration(milliseconds: 1100),
                    curve: Curves.easeOutCubic,
                    builder: (_, v, _) => Text(rupees(v.round()),
                        style: const TextStyle(
                            fontFamily: 'Bricolage Grotesque', package: 'vestra_core', fontSize: 46, fontWeight: FontWeight.w800,
                            color: Colors.white, height: 1.05, letterSpacing: -1)),
                  ),
                  const SizedBox(height: 6),
                  Text('Active till ${dayMonth(p['ends_at'])}',
                      style: context.text.titleMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w700)),
                ] else ...[
                  Text.rich(
                    TextSpan(children: [
                      TextSpan(text: rupees(_price())),
                      TextSpan(text: ' ${_per()}', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: white70, letterSpacing: 0)),
                    ]),
                    style: const TextStyle(
                        fontFamily: 'Bricolage Grotesque', package: 'vestra_core', fontSize: 46, fontWeight: FontWeight.w800,
                        color: Colors.white, height: 1.05, letterSpacing: -1),
                  ),
                  const SizedBox(height: 8),
                  Text('Free delivery on every order, and more.',
                      style: context.text.titleMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w700)),
                ],
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final c = context.colors;
          final p = app.pass ?? const <String, dynamic>{};
          final price = _price();
          final days = p['days'] ?? 30;
          final walletCovers = app.walletBalance >= price;
          final onSale = p['enabled'] != false;
          final verb = app.passActive ? 'Add $days days' : 'Get the Pass';
          return Scaffold(
            appBar: AppBar(title: const Text('Vestra Pass')),
            body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
              _hero(context, p),
              const SizedBox(height: 26),
              Text(app.passActive ? 'Your benefits' : 'What you get', style: context.text.titleLarge),
              const SizedBox(height: 10),
              for (final (icon, title, line) in _benefits())
                Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: c.line),
                  ),
                  child: Row(children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(gradient: _gradient(context), borderRadius: BorderRadius.circular(12)),
                      child: Icon(icon, color: Colors.white, size: 24),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(title, style: context.text.titleSmall),
                        if (line.isNotEmpty) Text(line, style: context.text.bodySmall?.copyWith(color: c.muted)),
                      ]),
                    ),
                  ]),
                ),
            ]),
            // The buy buttons stay at the bottom while the benefits scroll.
            bottomNavigationBar: Container(
              decoration: BoxDecoration(color: c.surface, border: Border(top: BorderSide(color: c.line))),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                  child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (!onSale)
                      Text('Vestra Pass isn\'t on sale right now.', textAlign: TextAlign.center, style: context.text.bodyMedium)
                    else ...[
                      if (walletCovers) ...[
                        BusyButton(onPressed: () => _buy(wallet: true), child: Text('Pay ${rupees(price)} from your wallet')),
                        const SizedBox(height: 8),
                      ] else
                        // Online payment isn't live everywhere yet: the wallet is the sure way, filled with a gift card.
                        TextButton(
                          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WalletScreen())),
                          child: Text(
                            'Your wallet has ${rupees(app.walletBalance)}. Top it up with a gift card to pay from it.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      if (_onlineOff)
                        const OutlinedButton(onPressed: null, child: Text('Online payment coming soon'))
                      else
                        BusyButton(
                          outlined: walletCovers,
                          onPressed: () => _buy(wallet: false),
                          child: Text('$verb · pay ${rupees(price)} online'),
                        ),
                    ],
                    const SizedBox(height: 8),
                    // v1 has no auto-renew, so there is nothing to cancel; it simply ends.
                    Text('No auto-renew · it simply ends after $days days',
                        textAlign: TextAlign.center, style: context.text.bodySmall?.copyWith(color: c.muted)),
                  ]),
                ),
              ),
            ),
          );
        },
      );
}
