import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';

import '../payment.dart';
import '../state.dart';
import 'effects.dart';

/// The Vestra wallet: balance, redeem a gift card, send one, invite friends, and what came in and went out.
class WalletScreen extends StatelessWidget {
  const WalletScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Vestra wallet')),
        body: Live<Json>(
          load: () async => asJson(await api('my_wallet')),
          builder: (context, w, reload) {
            final c = context.colors;
            final entries = asList(w['entries']);
            return RefreshIndicator(
              onRefresh: reload,
              child: ListView(padding: const EdgeInsets.all(16), children: [
                _BalanceCard(balance: w['balance'] as num),
                const SizedBox(height: 12),
                Row(children: [
                  Expanded(
                    child: _Action(
                      icon: Icons.confirmation_number_outlined,
                      label: 'Redeem a gift card',
                      onTap: () async {
                        final code = await askText(context, 'Gift card code', hint: 'VG-XXXX-XXXX');
                        if (code == null || code.trim().isEmpty || !context.mounted) return;
                        await attempt(context, () async {
                          await api('redeem_gift_card', {'p_code': code});
                          await app.loadWallet();
                          await reload();
                          if (context.mounted) showNote(context, 'Added to your wallet.');
                        });
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _Action(
                      icon: Icons.card_giftcard_rounded,
                      label: 'Send a gift card',
                      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const GiftCardScreen())),
                    ),
                  ),
                ]),
                const SizedBox(height: 12),
                Material(
                  color: c.accent.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    leading: Icon(Icons.people_alt_rounded, color: c.accent),
                    title: Text('Invite friends, earn ${rupees(10000)} each', style: context.text.titleSmall),
                    subtitle: const Text('When they keep their first order, you both get wallet money.'),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ReferScreen())),
                  ),
                ),
                const SizedBox(height: 20),
                const SectionLabel('History'),
                const SizedBox(height: 4),
                if (entries.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text('Gift cards, rewards and refunds to your wallet show up here.', style: context.text.bodySmall),
                  ),
                for (final e in entries)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: CircleAvatar(
                      backgroundColor: ((e['amount'] as num) > 0 ? c.ok : c.ink).withValues(alpha: 0.1),
                      child: Icon(_icons[e['kind']] ?? Icons.account_balance_wallet_outlined,
                          color: (e['amount'] as num) > 0 ? c.ok : c.ink, size: 20),
                    ),
                    title: Text(_titles[e['kind']] ?? 'Wallet', style: context.text.titleSmall),
                    subtitle: Text('${e['note']} · ${dayAndTime(e['created_at'])}', maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: Text('${(e['amount'] as num) > 0 ? '+' : '−'}${rupees((e['amount'] as num).abs())}',
                        style: mono(context, weight: FontWeight.w700, color: (e['amount'] as num) > 0 ? c.ok : c.ink)),
                  ),
              ]),
            );
          },
        ),
      );

  static const _icons = {
    'gift_card': Icons.card_giftcard_rounded,
    'referral': Icons.people_alt_rounded,
    'order': Icons.shopping_bag_outlined,
    'refund': Icons.replay_rounded,
  };
  static const _titles = {'gift_card': 'Gift card', 'referral': 'Friend reward', 'order': 'Paid for an order', 'refund': 'Refund'};
}

class _BalanceCard extends StatelessWidget {
  const _BalanceCard({required this.balance});
  final num balance;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(24),
        gradient: LinearGradient(colors: [c.accent, const Color(0xFF7C2BBF)], begin: Alignment.topLeft, end: Alignment.bottomRight),
        boxShadow: [BoxShadow(color: c.accent.withValues(alpha: 0.35), blurRadius: 24, offset: const Offset(0, 10))],
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Balance', style: context.text.titleSmall?.copyWith(color: Colors.white70)),
        const SizedBox(height: 4),
        TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: balance.toDouble()),
          duration: const Duration(milliseconds: 700),
          curve: Curves.easeOutCubic,
          builder: (context, v, _) => Text(rupees(v.round()), style: mono(context, size: 34, weight: FontWeight.w800, color: Colors.white)),
        ),
        const SizedBox(height: 6),
        Text('Used first at checkout. Never expires.', style: context.text.bodySmall?.copyWith(color: Colors.white70)),
      ]),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({required this.icon, required this.label, required this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: c.surface,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
          child: Column(children: [
            Icon(icon, color: c.accent, size: 28),
            const SizedBox(height: 6),
            Text(label, textAlign: TextAlign.center, style: context.text.titleSmall),
          ]),
        ),
      ),
    );
  }
}

/// Buy a gift card for a friend's phone number. They get it in the app, or you share the code.
class GiftCardScreen extends StatefulWidget {
  const GiftCardScreen({super.key});

  @override
  State<GiftCardScreen> createState() => _GiftCardScreenState();
}

class _GiftCardScreenState extends State<GiftCardScreen> {
  static const _amounts = [50000, 100000, 200000, 500000];
  int _amount = 100000;
  final _phone = TextEditingController();
  final _name = TextEditingController();
  final _message = TextEditingController();

  @override
  void dispose() {
    _phone.dispose();
    _name.dispose();
    _message.dispose();
    super.dispose();
  }

  Future<void> _buy() async {
    final card = asJson(await api('buy_gift_card',
        {'p_amount': _amount, 'p_phone': _phone.text, 'p_name': _name.text, 'p_message': _message.text}));
    if (!mounted || !await payGiftCard(context, card) || !mounted) return;
    final mine = asList(await api('my_gift_cards'));
    final made = mine.where((g) => g['id'] == card['gift_card_id']).firstOrNull;
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => Stack(children: [
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text('Gift card sent!', style: context.text.headlineSmall),
              const SizedBox(height: 6),
              Text(made?['code'] == null
                  ? 'Your code arrives in a moment, once the payment is confirmed.'
                  : 'If they use Vestra, it\'s already in their notifications. You can also share the code.',
                  textAlign: TextAlign.center, style: context.text.bodyMedium),
              if (made?['code'] != null) ...[
                const SizedBox(height: 16),
                OutlinedButton.icon(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: '${made['code']}'));
                    showNote(context, 'Code copied.');
                  },
                  icon: const Icon(Icons.copy_rounded),
                  label: Text('${made!['code']}', style: mono(context, size: 18, weight: FontWeight.w800)),
                ),
              ],
            ]),
          ),
        ),
        const Positioned.fill(child: Confetti()),
      ]),
    );
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: const Text('Send a gift card')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        AspectRatio(
          aspectRatio: 1.6,
          child: Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(24),
              gradient: const LinearGradient(
                  colors: [Color(0xFF1B1035), Color(0xFFD6246E)], begin: Alignment.topLeft, end: Alignment.bottomRight),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Text('vestra.', style: context.text.titleLarge?.copyWith(color: Colors.white, fontWeight: FontWeight.w800)),
                const Spacer(),
                Icon(Icons.card_giftcard_rounded, color: Colors.white.withValues(alpha: 0.8)),
              ]),
              const Spacer(),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 250),
                transitionBuilder: (w, a) => ScaleTransition(scale: a, child: w),
                child: Text(rupees(_amount), key: ValueKey(_amount),
                    style: mono(context, size: 36, weight: FontWeight.w800, color: Colors.white)),
              ),
              Text(_name.text.trim().isEmpty ? 'Fashion, beauty and home in minutes' : 'For ${_name.text.trim()}',
                  style: context.text.bodyMedium?.copyWith(color: Colors.white70)),
            ]),
          ),
        ),
        const SizedBox(height: 20),
        const SectionLabel('Amount'),
        const SizedBox(height: 8),
        Wrap(spacing: 8, children: [
          for (final a in _amounts)
            ChoiceChip(label: Text(rupees(a)), selected: _amount == a, onSelected: (_) => setState(() => _amount = a)),
        ]),
        const SizedBox(height: 20),
        TextField(
          controller: _phone,
          keyboardType: TextInputType.phone,
          maxLength: 10,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: const InputDecoration(labelText: 'Their mobile number', prefixText: '+91 '),
        ),
        TextField(
          controller: _name,
          maxLength: 60,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(labelText: 'Their name (optional)'),
        ),
        TextField(
          controller: _message,
          maxLength: 200,
          maxLines: 2,
          decoration: const InputDecoration(labelText: 'A message (optional)', hintText: 'Happy birthday!'),
        ),
        const SizedBox(height: 8),
        Text('They redeem it into their Vestra wallet. It never expires.', style: context.text.bodySmall?.copyWith(color: c.muted)),
        const SizedBox(height: 16),
        BusyButton(onPressed: _buy, child: Text('Pay ${rupees(_amount)}')),
      ]),
    );
  }
}

/// Refer and earn: the shopper's code, how it works, what they earned, and a place to enter a friend's code.
class ReferScreen extends StatelessWidget {
  const ReferScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Invite friends')),
        body: Live<Json>(
          load: () async => asJson(await api('my_referral')),
          builder: (context, r, reload) {
            final c = context.colors;
            final reward = rupees(r['reward'] as num);
            return ListView(padding: const EdgeInsets.all(16), children: [
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(color: c.ink, borderRadius: BorderRadius.circular(24)),
                child: Column(children: [
                  Icon(Icons.people_alt_rounded, color: c.accent, size: 40),
                  const SizedBox(height: 8),
                  Text('Give $reward, get $reward', style: context.text.headlineSmall?.copyWith(color: c.bg)),
                  const SizedBox(height: 4),
                  Text('Your friend gets $reward and so do you, once they keep their first order.',
                      textAlign: TextAlign.center, style: context.text.bodyMedium?.copyWith(color: c.bg.withValues(alpha: 0.75))),
                  const SizedBox(height: 16),
                  Material(
                    color: c.bg,
                    borderRadius: BorderRadius.circular(14),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: 'Shop on Vestra and get $reward with my code ${r['code']}'));
                        showNote(context, 'Copied. Paste it in WhatsApp or anywhere.');
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Text('${r['code']}', style: mono(context, size: 22, weight: FontWeight.w800, color: c.ink)),
                          const SizedBox(width: 12),
                          Icon(Icons.copy_rounded, color: c.accent),
                        ]),
                      ),
                    ),
                  ),
                ]),
              ),
              const SizedBox(height: 16),
              Row(children: [
                Expanded(child: _Stat(value: '${r['joined']}', label: 'Friends joined')),
                const SizedBox(width: 12),
                Expanded(child: _Stat(value: rupees(r['earned'] as num), label: 'You earned')),
              ]),
              const SizedBox(height: 20),
              const SectionLabel('How it works'),
              for (final (n, t) in [
                (1, 'Share your code with a friend.'),
                (2, 'They enter it before their first order.'),
                (3, 'Once they keep it (24 hours after delivery), you both get $reward in your wallets.'),
              ])
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: CircleAvatar(
                      radius: 14, backgroundColor: c.accent.withValues(alpha: 0.12), child: Text('$n', style: TextStyle(color: c.accent))),
                  title: Text(t, style: context.text.bodyMedium),
                ),
              if (r['can_use_code'] == true) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  icon: const Icon(Icons.redeem_rounded),
                  label: const Text('I have a friend\'s code'),
                  onPressed: () async {
                    final code = await askText(context, 'Friend\'s code', hint: 'Six letters and numbers');
                    if (code == null || code.trim().isEmpty || !context.mounted) return;
                    await attempt(context, () async {
                      await api('use_referral_code', {'p_code': code});
                      await reload();
                      if (context.mounted) showNote(context, 'Done! You both get $reward once you keep your first order.');
                    });
                  },
                ),
              ] else if (r['used_code'] == true)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text('You joined with a friend\'s code.', style: context.text.bodySmall),
                ),
            ]);
          },
        ),
      );
}

class _Stat extends StatelessWidget {
  const _Stat({required this.value, required this.label});
  final String value;
  final String label;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
        child: Column(children: [
          Text(value, style: mono(context, size: 22, weight: FontWeight.w800)),
          Text(label, style: context.text.bodySmall),
        ]),
      );
}
