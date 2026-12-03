import 'dart:async';

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../payment.dart';
import '../state.dart';
import 'address.dart';
import 'order.dart';
import 'pass.dart';
import 'shop.dart';

class BagScreen extends StatefulWidget {
  const BagScreen({super.key});

  @override
  State<BagScreen> createState() => _BagScreenState();
}

class _BagScreenState extends State<BagScreen> {
  String _mode = 'rider';
  bool _tryOn = false;
  bool _useWallet = true;
  bool _gift = false;
  final _giftNote = TextEditingController();
  // How they paid last time; the existing rules (drone, pay-at-door limit) still override it below.
  String _payment = app.me?['last_payment'] == 'online' ? 'online' : 'pay_at_door';
  final _couponText = TextEditingController();
  Json? _quote;
  Object? _error;
  Timer? _debounce;

  bool get _drone => _mode == 'drone';

  @override
  void initState() {
    super.initState();
    app.addListener(_requote);
    _requote();
  }

  @override
  void dispose() {
    app.removeListener(_requote);
    _debounce?.cancel();
    _couponText.dispose();
    _giftNote.dispose();
    super.dispose();
  }

  void _requote() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), _quoteNow);
  }

  Future<void> _quoteNow() async {
    if (app.bagCount == 0 || app.address == null) {
      if (mounted) setState(() => _quote = null);
      return;
    }
    final tryOn = !_drone && _tryOn;
    try {
      final q = asJson(await api('quote_order', {
        'p_address': app.address!['id'],
        'p_items': app.bagItems,
        'p_mode': _mode,
        'p_coupon': app.coupon,
        'p_drop': app.bagDrop,
        // The order sends the same choice: the quote's total (with try_fee in it) is the expected total.
        'p_try_at_door': tryOn,
      }));
      q['_try'] = tryOn; // which choice this quote was made for
      if (!mounted) return;
      if (_drone && q['drone_available'] != true) {
        setState(() => _mode = 'rider');
        await _quoteNow();
        return;
      }
      setState(() {
        _quote = q;
        _error = null;
        // Online payment is switched off for now: pay at the door instead, when this order allows it.
        if (q['online_pay_down'] == true && _payment == 'online' && !_drone && q['cod_allowed'] != false &&
            (q['total'] as num) <= (q['pay_at_door_max'] as num)) {
          _payment = 'pay_at_door';
        }
        // Some addresses take online payment only.
        if (q['cod_allowed'] == false && _payment == 'pay_at_door' && q['online_pay_down'] != true) _payment = 'online';
      });
      app.repriceBag(asList(q['lines']));
    } catch (e) {
      // Too many quotes in a minute: keep the last price on screen and quietly ask again a little later.
      if (e is ApiException && e.code == 'TOO_MANY_TRIES') {
        _debounce = Timer(const Duration(seconds: 15), _quoteNow);
        return;
      }
      if (mounted) setState(() => _error = e);
    }
  }

  void _set(VoidCallback change) {
    setState(() {
      change();
      if (_drone) _payment = 'online';
    });
    _requote();
  }

  Future<void> _place({bool whenOpen = false}) async {
    // The total checked by the server must be for this order's own try-at-door choice.
    if (_quote?['_try'] != (!_drone && _tryOn)) await _quoteNow();
    try {
      final order = asJson(await api('place_order', {
        'p_address': app.address!['id'],
        'p_items': app.bagItems,
        'p_mode': _mode,
        'p_try_at_door': !_drone && _tryOn,
        'p_payment': _payment,
        'p_coupon': app.coupon,
        'p_expected_total': _quote?['total'], // the server refuses if a surge started since this total was shown
        'p_use_wallet': _useWallet && app.walletBalance > 0,
        'p_when_open': whenOpen,
        'p_gift': _gift,
        'p_gift_note': _gift ? _giftNote.text.trim() : null,
        'p_drop': app.bagDrop,
      }));
      app.me?['last_payment'] = _payment; // preselected next time, as the server will also say
      if ((order['pay_now'] as num? ?? 0) > 0 && mounted) await payOnline(context, order);
      app.clearBag();
      if ((order['wallet_used'] as num? ?? 0) > 0) unawaited(app.loadWallet());
      if (!mounted) return;
      final nav = Navigator.of(context)..popUntil((r) => r.isFirst);
      nav.push(MaterialPageRoute(builder: (_) => OrderScreen(id: order['order_id'] as String, celebrate: true)));
    } on ApiException catch (e) {
      if (e.code == 'COUPON_INVALID') app.coupon = null;
      _requote();
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          if (app.bagCount == 0) {
            return Scaffold(
              appBar: AppBar(title: const Text('Your bag')),
              body: MessagePanel(
                icon: Icons.shopping_bag_outlined,
                title: 'Nothing in your bag yet',
                body: 'Find something for tonight. We\'ll bring it to your door.',
                action: 'Find something',
                onAction: () => Navigator.of(context).popUntil((r) => r.isFirst),
              ),
            );
          }
          final q = _quote;
          final surge = (q?['surge_fee'] as num?) ?? 0; // already inside delivery_fee
          final delivery = q == null ? 0 : (q['delivery_fee'] as num) - surge;
          final lines = {for (final l in asList(q?['lines'])) l['sku_id']: l};
          // Vestra Pass: rider delivery and try at the door are free (the quote already leaves the delivery fees out).
          final pass = q?['pass_active'] == true;
          final fee = (q?['try_fee'] as num?) ?? 0; // in the quote's total already; 0 with a Pass
          final gift = _gift ? giftFee() : 0;
          final total = ((q?['total'] as num?)?.toInt() ?? 0) + gift;
          final wallet = _useWallet && app.walletBalance > 0 ? (app.walletBalance < total ? app.walletBalance : total) : 0;
          final feeNow = _payment == 'pay_at_door' && fee > wallet ? fee - wallet : 0;
          return Scaffold(
            appBar: AppBar(title: const Text('Your bag')),
            body: ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), children: [
              for (final line in app.bag.values) _LineTile(line: line, quoted: lines[line.skuId]),
              if (q?['store_changed'] == true) _Note(Icons.storefront_rounded, 'Coming from ${q!['store_name']}: it has your whole bag'),
              if (((app.settings['bag_hold_min'] as num?) ?? 0) > 0)
                _Note(Icons.lock_clock_outlined, "We're holding these for you for ${app.settings['bag_hold_min']} min"),
              const SizedBox(height: 18),
              _Section(
                title: 'Delivering to',
                trailing: TextButton(onPressed: () => showAddressSheet(context), child: const Text('Change')),
                child: Text('${app.address!['label']} · ${addressLine(app.address!)}', style: context.text.bodyMedium),
              ),
              _Section(
                title: 'How it arrives',
                child: Column(children: [
                  _Option(
                    selected: !_drone,
                    icon: Icons.two_wheeler_rounded,
                    // The quote knows whether every piece is Express; before it arrives, the store's quick time.
                    title: switch (q != null && q['mode'] != 'drone' ? q : app.address!) {
                      final eta => 'Rider · ${busyEta(eta) ?? '${eta['eta_min']} min'}',
                    },
                    subtitle: q == null || _drone
                        ? 'Free above ${rupees(q?['free_delivery_above'] ?? 99900)}'
                        : '${delivery == 0 ? 'Free delivery' : '${rupees(delivery)} delivery'}'
                            '${surge > 0 ? ' + ${rupees(surge)} high demand fee' : ''}',
                    onTap: () => _set(() => _mode = 'rider'),
                  ),
                  if ((q ?? app.address!)['drone_reason'] == 'no_fly')
                    const _Option(
                      selected: false,
                      icon: Icons.flight_rounded,
                      title: 'Drone',
                      subtitle: "Drones can't fly here",
                      enabled: false,
                      onTap: _noop,
                    )
                  else if (app.address!['drone_available'] == true)
                    _Option(
                      selected: _drone,
                      icon: Icons.flight_rounded,
                      accent: context.colors.drone,
                      title: 'Drone · ${app.address!['drone_eta_min']} min',
                      subtitle: q?['drone_available'] == false
                          ? 'Too heavy for the drone. Take some items out to fly it.'
                          : '${rupees(app.settings['drone_fee'] ?? 4900)} · lands at ${app.address!['pad_society']}',
                      enabled: q?['drone_available'] != false,
                      onTap: () => _set(() => _mode = 'drone'),
                    ),
                ]),
              ),
              // Two plain choices with the trade-off spelled out, instead of a switch.
              if (!_drone)
                _Section(
                  title: 'Try it on first?',
                  child: Column(children: [
                    _Option(
                      selected: _tryOn,
                      icon: Icons.checkroom_rounded,
                      title: 'Try at the door · ${pass ? 'free with Pass' : rupees(tryFee())}',
                      subtitle: 'Your rider waits up to ${app.settings['try_at_door_wait_min'] ?? 10} minutes. '
                          'Pay only for what you keep.',
                      onTap: () async {
                        if (!_tryOn && !await showTryAtDoorRules(context, agree: true)) return;
                        _set(() => _tryOn = true);
                      },
                    ),
                    _Option(
                      selected: !_tryOn,
                      icon: Icons.local_shipping_outlined,
                      title: 'Just deliver it',
                      subtitle: 'No extra fee. Changed your mind? Most pieces can be returned within 24 hours.',
                      onTap: () => _set(() => _tryOn = false),
                    ),
                  ]),
                ),
              if (!_drone)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => showTryAtDoorRules(context),
                    icon: const Icon(Icons.rule_rounded, size: 18),
                    label: const Text('Try at the door rules'),
                  ),
                ),
              const SizedBox(height: 18),
              _Section(
                title: 'Sending it as a gift?',
                child: Card(
                  child: Column(children: [
                    SwitchListTile(
                      value: _gift,
                      onChanged: (v) => setState(() => _gift = v),
                      secondary: Icon(Icons.card_giftcard_rounded, color: context.colors.accent),
                      title: Text('This is a gift · ${rupees(giftFee())}', style: context.text.titleSmall),
                      subtitle: Text('We wrap it and add your note.', style: context.text.bodySmall),
                    ),
                    if (_gift)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                        child: TextField(
                          controller: _giftNote,
                          maxLength: 200,
                          maxLines: 2,
                          decoration: const InputDecoration(labelText: 'Note for the card (optional)', hintText: 'Happy birthday, Meera!'),
                        ),
                      ),
                  ]),
                ),
              ),
              _Section(title: 'Offers & coupons', child: _couponField(context)),
              if (app.walletBalance > 0)
                Card(
                  child: SwitchListTile(
                    value: _useWallet,
                    onChanged: (v) => setState(() => _useWallet = v),
                    secondary: Icon(Icons.account_balance_wallet_rounded, color: context.colors.accent),
                    title: Text('Use Vestra wallet', style: context.text.titleSmall),
                    subtitle: Text('${rupees(app.walletBalance)} available', style: context.text.bodySmall),
                  ),
                ),
              if (app.walletBalance > 0) const SizedBox(height: 18),
              _Section(
                title: 'Payment',
                child: Column(children: [
                  if (!_drone)
                    _Option(
                      selected: _payment == 'pay_at_door',
                      icon: Icons.qr_code_2_rounded,
                      title: 'Pay at the door',
                      subtitle: q?['cod_allowed'] == false
                          ? 'Pay online for this address'
                          : _tryOn && !pass
                              ? 'Pay the ${rupees(tryFee())} try-at-door fee online now, the rest by UPI or cash after you try on.'
                              : 'UPI or cash when your order arrives.',
                      enabled: q == null || (q['cod_allowed'] != false && (q['total'] as num) <= (q['pay_at_door_max'] as num)),
                      onTap: () => _set(() => _payment = 'pay_at_door'),
                    ),
                  _Option(
                    selected: _payment == 'online',
                    icon: Icons.account_balance_wallet_outlined,
                    title: 'Pay now',
                    subtitle: q?['online_pay_down'] == true
                        ? '${q!['online_pay_msg'] ?? 'Online payment is down for a few minutes.'}'
                        : _tryOn && !_drone
                            ? 'UPI, cards or wallets. Returns at the door are refunded in 2 hours.'
                            : 'UPI, cards or wallets.',
                    enabled: q?['online_pay_down'] != true,
                    onTap: () => _set(() => _payment = 'online'),
                  ),
                ]),
              ),
              if (q != null)
                _Bill(
                  quote: q,
                  wallet: wallet,
                  tryFee: fee,
                  gift: gift,
                  passSaved: pass ? (q['pass_saved'] as num?) ?? 0 : null,
                  tryWaived: pass && !_drone && _tryOn,
                ),
              // Not a Pass holder: what it would save on this order (delivery, high-demand and rain fees, try at the door).
              if (q != null && !pass && !_drone && app.pass?['enabled'] != false)
                if ((q['delivery_fee'] as num) - ((q['area_fee'] as num?) ?? 0) + fee case final save when save > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: PassStrip(
                      text: 'Save ${rupees(save)} on this order with Vestra Pass',
                      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PassScreen())),
                    ),
                  ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text((_error as ApiException?)?.message ?? 'Couldn\'t price your bag. Pull to retry.',
                      style: context.text.bodyMedium?.copyWith(color: context.colors.danger)),
                ),
              // Ideas come after the order is reviewed, never between the shopper and the total.
              const SizedBox(height: 18),
              Suggestions(
                products: {for (final l in app.bag.values) l.product['id'] as String}.toList(),
                similar: false,
                togetherTitle: 'Complete your look',
                edge: 0,
              ),
            ]),
            bottomNavigationBar: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: BusyButton(
                  // While the store is closed, rider orders can be booked for opening time.
                  // A busy store is open, just not taking orders for a few minutes: there's nothing to book for later.
                  onPressed: q == null || q['ok'] != true || (q['store_open'] != true && (_drone || app.storeBusy))
                      ? null
                      : () => _place(whenOpen: q['store_open'] != true),
                  child: Text(q == null
                      ? 'Pricing your bag…'
                      : q['ok'] != true
                          ? 'Fix the items marked above'
                          : q['store_open'] != true && app.storeBusy
                              ? 'The store is very busy. Try again in a few minutes'
                          : q['store_open'] != true
                              ? _drone
                                  ? 'Store is closed. Choose rider to book for later'
                                  : 'Book for when the store opens · ${rupees(total - wallet)}'
                              : feeNow > 0
                                  ? 'Pay ${rupees(feeNow)} and place order'
                                  : 'Place order · ${rupees(total - wallet)}'),
                ),
              ),
            ),
          );
        },
      );

  Widget _couponField(BuildContext context) {
    final q = _quote;
    if (app.coupon != null && q?['coupon_code'] != null) {
      return Row(children: [
        Icon(Icons.local_offer_rounded, color: context.colors.ok),
        const SizedBox(width: 8),
        Expanded(child: Text('${q!['coupon_code']} applied · you save ${rupees(q['discount'] as num)}', style: context.text.titleSmall)),
        TextButton(onPressed: () => _set(() => app.coupon = null), child: const Text('Remove')),
      ]);
    }
    final failed = app.coupon != null && q?['coupon_error'] != null;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 4),
      shape: const Border(),
      collapsedShape: const Border(),
      initiallyExpanded: failed,
      leading: Icon(Icons.local_offer_outlined, color: context.colors.accent),
      title: Text('Enter a code or pick an offer', style: context.text.titleSmall),
      subtitle: app.coupons.isEmpty
          ? null
          : Text('${app.coupons.length} offer${app.coupons.length == 1 ? '' : 's'} for you', style: context.text.bodySmall),
      children: [
      Row(children: [
        Expanded(
          child: TextField(
            controller: _couponText,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(hintText: 'WELCOME100'),
            onSubmitted: (v) => _set(() => app.coupon = v.trim().isEmpty ? null : v.trim()),
          ),
        ),
        const SizedBox(width: 8),
        OutlinedButton(
          onPressed: () => _set(() => app.coupon = _couponText.text.trim().isEmpty ? null : _couponText.text.trim()),
          child: const Text('Apply'),
        ),
      ]),
      if (failed) ...[
        const SizedBox(height: 6),
        Text(q!['coupon_error'] as String, style: context.text.bodySmall?.copyWith(color: context.colors.warn)),
      ],
      for (final cp in app.coupons) ...[
        const SizedBox(height: 8),
        Builder(builder: (context) {
          final short = (cp['min_order'] as num) - ((q?['subtotal'] as num?) ?? app.bagEstimate);
          return CouponTile(
            coupon: cp,
            action: 'Apply',
            note: short > 0 ? 'Add ${rupees(short)} more to use this' : null,
            onAction: short > 0 ? null : () => _set(() => app.coupon = cp['code'] as String),
          );
        }),
      ],
    ]);
  }
}

class _LineTile extends StatelessWidget {
  const _LineTile({required this.line, required this.quoted});
  final BagLine line;
  final Json? quoted;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = quoted?['status'] as String?;
    final available = (quoted?['available'] as num?)?.toInt() ?? 5;
    final sku = line.sku;
    final warning = switch (status) {
      'out_of_stock' => available == 0 ? 'Sold out at your store' : 'Only $available left. Lower the quantity.',
      'unavailable' => 'No longer available',
      _ => null,
    };
    final now = line.price;
    final was = line.was;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(
          width: 72,
          height: 88,
          child: ProductSwatch(
            hex: sku['colour_hex'] as String?,
            category: line.product['category'] as String?,
            image: line.product['image'] as String?,
            radius: 12,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(line.product['title'] as String, style: context.text.titleSmall, maxLines: 2, overflow: TextOverflow.ellipsis),
            Text(sku['size'] == 'Free' ? sku['colour'] as String : 'Size ${sku['size']} · ${sku['colour']}',
                style: context.text.bodySmall),
            const SizedBox(height: 4),
            Text(rupees(now * line.qty), style: mono(context, weight: FontWeight.w700)),
            if (quoted?['drop'] == true)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('Sale drop price', style: context.text.bodySmall?.copyWith(color: c.accent, fontWeight: FontWeight.w700)),
              )
            else if (was != null && was != now)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                    now < was ? 'Price dropped from ${rupees(was)} to ${rupees(now)}' : 'Price went up from ${rupees(was)} to ${rupees(now)}',
                    style: context.text.bodySmall?.copyWith(color: now < was ? c.ok : c.warn, fontWeight: FontWeight.w700)),
              ),
            if (warning != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(warning, style: context.text.bodySmall?.copyWith(color: c.danger, fontWeight: FontWeight.w700)),
              ),
          ]),
        ),
        _Stepper(
          qty: line.qty,
          max: status == 'out_of_stock' ? available : 5,
          onChanged: (q) => app.setQty(line.skuId, q),
        ),
      ]),
    );
  }
}

/// One quiet line under the bag's pieces.
class _Note extends StatelessWidget {
  const _Note(this.icon, this.text);
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Row(children: [
          Icon(icon, size: 16, color: context.colors.muted),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: context.text.bodySmall)),
        ]),
      );
}

void _noop() {}

class _Stepper extends StatelessWidget {
  const _Stepper({required this.qty, required this.max, required this.onChanged});
  final int qty;
  final int max;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          border: Border.all(color: context.colors.line),
          borderRadius: BorderRadius.circular(12),
          color: context.colors.surface,
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: qty == 1 ? 'Remove' : 'One less',
            icon: Icon(qty == 1 ? Icons.delete_outline_rounded : Icons.remove_rounded, size: 18),
            onPressed: () => onChanged(qty - 1),
          ),
          Text('$qty', style: mono(context, weight: FontWeight.w700)),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'One more',
            icon: const Icon(Icons.add_rounded, size: 18),
            onPressed: qty >= max ? null : () => onChanged(qty + 1),
          ),
        ]),
      );
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child, this.trailing});
  final String title;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            height: 32,
            child: Row(children: [SectionLabel(title), const Spacer(), ?trailing]),
          ),
          const SizedBox(height: 6),
          child,
        ]),
      );
}

class _Option extends StatelessWidget {
  const _Option({
    required this.selected,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.enabled = true,
    this.accent,
  });
  final bool selected;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool enabled;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final a = accent ?? c.accent;
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Material(
          color: selected ? a.withValues(alpha: 0.08) : c.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: selected ? a : c.line, width: selected ? 2 : 1),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: enabled ? onTap : null,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(children: [
                Icon(icon, color: selected ? a : c.muted),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(title, style: context.text.titleSmall),
                    Text(subtitle, style: context.text.bodySmall),
                  ]),
                ),
                Icon(selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                    color: selected ? a : c.line),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

class _Bill extends StatelessWidget {
  const _Bill({required this.quote, this.wallet = 0, this.tryFee = 0, this.gift = 0, this.passSaved, this.tryWaived = false});
  final Json quote;
  final num tryFee;
  final num gift;

  /// With a Vestra Pass: what it saved on this order (its fees then show as ₹0). Null without one.
  final num? passSaved;

  /// Try at the door is on and the Pass made it free: shown as ₹0.
  final bool tryWaived;

  /// Paid from the Vestra wallet.
  final num wallet;

  @override
  Widget build(BuildContext context) {
    final q = quote;
    // The high demand, rain and distance fees are already inside delivery_fee: shown on their own lines instead.
    final surge = (q['surge_fee'] as num?) ?? 0, rain = (q['rain_fee'] as num?) ?? 0, area = (q['area_fee'] as num?) ?? 0;
    final delivery = (q['delivery_fee'] as num) - surge - rain - area;
    Widget row(String label, String value, {bool strong = false, Color? color}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            Text(label, style: strong ? context.text.titleMedium : context.text.bodyMedium),
            const Spacer(),
            Text(value, style: mono(context, size: strong ? 16 : 14, weight: strong ? FontWeight.w700 : FontWeight.w500, color: color)),
          ]),
        );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(children: [
        row('Items', rupees(q['subtotal'] as num)),
        row('Delivery', passSaved != null ? rupees(0) : delivery == 0 ? 'Free' : rupees(delivery)),
        if (surge > 0) ...[
          row('High demand fee', rupees(surge), color: context.colors.warn),
          Align(
            alignment: Alignment.centerLeft,
            child: Text('Riders are busy near you right now.', style: context.text.bodySmall),
          ),
        ],
        if (rain > 0) row('Rain fee', rupees(rain)),
        if (area > 0) row('Distance fee', rupees(area)),
        if (tryFee > 0 || tryWaived) row('Try at the door', rupees(tryFee)),
        if (gift > 0) row('Gift wrap', rupees(gift)),
        if ((q['discount'] as num) > 0) row('Coupon', '−${rupees(q['discount'] as num)}', color: context.colors.ok),
        if (wallet > 0) row('Vestra wallet', '−${rupees(wallet)}', color: context.colors.ok),
        if (passSaved case final saved? when saved > 0)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: PassStrip(text: 'Vestra Pass: ${rupees(saved)} saved on this order'),
          ),
        const Divider(height: 18),
        row('To pay', rupees((q['total'] as num) + gift - wallet), strong: true), // total includes try_fee
      ]),
    );
  }
}

/// The gift wrap fee in paise, as set in Console > Settings.
int giftFee() => ((app.settings['gift_wrap_fee'] as num?) ?? 4900).toInt();

/// The try-at-door fee in paise, as set in Console > Settings.
int tryFee() => ((app.settings['try_at_door_fee'] as num?) ?? 5000).toInt();

/// The try-at-door rules. With [agree], the sheet asks the shopper to agree and returns whether they did.
Future<bool> showTryAtDoorRules(BuildContext context, {bool agree = false}) async {
  final fee = rupees(tryFee());
  final free = app.passActive; // the Vestra Pass makes try at the door free
  final wait = app.settings['try_at_door_wait_min'] ?? 10;
  final rules = [
    free
        ? (Icons.workspace_premium_rounded, 'Try at the door is free with your Vestra Pass.')
        : (Icons.payments_outlined, 'Try at the door costs $fee on top of delivery. It\'s paid online when you order, even if you pay the rest at the door.'),
    (Icons.timer_outlined, 'Your rider waits up to $wait minutes while you try things on.'),
    (Icons.checkroom_rounded, 'Try pieces on over your clothes and keep the tags on.'),
    (Icons.assignment_return_outlined, 'Hand back what doesn\'t fit. You pay only for what you keep.'),
    (Icons.do_not_disturb_on_outlined, 'Pieces that are worn, stained, damaged or missing tags can\'t be handed back.'),
    if (!free) (Icons.money_off_rounded, 'The $fee isn\'t refunded if you cancel or hand everything back. If we cancel, you get it back.'),
    (Icons.swap_horiz_rounded, 'Need another size later? Ask for an exchange within 24 hours. The same price is free; a pricier size costs only the difference.'),
  ];
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Try at the door', style: context.text.headlineSmall),
          const SizedBox(height: 4),
          Text('Please read these before you order.', style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
          const SizedBox(height: 16),
          for (final (icon, rule) in rules)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(icon, size: 20, color: context.colors.accent),
                const SizedBox(width: 12),
                Expanded(child: Text(rule, style: context.text.bodyMedium)),
              ]),
            ),
          const SizedBox(height: 8),
          if (agree) ...[
            FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(free ? 'I agree' : 'I agree · add for $fee')),
            const SizedBox(height: 8),
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Not now')),
          ] else
            FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Got it')),
        ]),
      ),
    ),
  );
  return ok ?? false;
}
