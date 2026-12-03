import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import '../payment.dart';
import '../state.dart';
import 'account.dart';
import 'address.dart' show labelIcon;
import 'effects.dart';
import 'invoice.dart';
import 'reviews.dart';

const _active = ['placed', 'confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on'];

/// Live tracking while the order is on its way, and the order's details afterwards.
class OrderScreen extends StatelessWidget {
  const OrderScreen({super.key, required this.id, this.celebrate = false});
  final String id;

  /// Rain confetti once, right after the order is placed.
  final bool celebrate;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Your order')),
        body: Stack(children: [
          Live<(Json, List<Json>)>(
            every: const Duration(seconds: 4),
            topics: const {'order', 'delivery', 'rider_location', 'substitute', 'rider_near'},
            load: () async {
              final o = asJson(await api('order_detail', {'p_order': id}));
              // Swaps are only asked while the order is being picked.
              final offers = o['status'] == 'picking' ? asList(await api('substitute_offers', {'p_order': id})) : <Json>[];
              return (o, offers);
            },
            builder: (context, data, reload) => OrderRoads(
              order: data.$1,
              builder: (road) => _OrderBody(order: data.$1, offers: data.$2, reload: reload, road: road),
            ),
          ),
          if (celebrate) const Positioned.fill(child: Confetti()),
        ]),
      );
}

/// Keeps the rider's road route for [order] up to date as the order refreshes, and hands it to [builder] (null while
/// there's none: no rider position yet, a drone order, or no answer from the map service). Home's live-order card
/// uses it too, so both show the same time.
class OrderRoads extends StatefulWidget {
  const OrderRoads({super.key, required this.order, required this.builder});
  final Json order;
  final Widget Function(RoadRoute? road) builder;

  @override
  State<OrderRoads> createState() => _OrderRoadsState();
}

class _OrderRoadsState extends State<OrderRoads> {
  final _planner = RoadPlanner();

  @override
  void initState() {
    super.initState();
    _planner.addListener(_changed);
    _planner.plan(_roadStops(widget.order));
  }

  @override
  void didUpdateWidget(OrderRoads old) {
    super.didUpdateWidget(old);
    _planner.plan(_roadStops(widget.order));
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _planner.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_planner.route);
}

LatLng _at(Json j) => LatLng((j['lat'] as num).toDouble(), (j['lng'] as num).toDouble());

/// Where the rider is, if they shared it in the last two minutes.
LatLng? _riderAt(Json o) {
  final loc = asJson(o['delivery'] ?? {})['rider_location'];
  return loc == null || DateTime.now().difference(parseTime(loc['at'])!).inMinutes > 2 ? null : _at(asJson(loc));
}

/// "12–20 min · busy now" while the order waits for a rider at a busy store; null otherwise (the usual single time).
String? _busyRange(Json o, dynamic eta) {
  final from = parseTime(eta), to = parseTime(o['eta_max_at']);
  if (o['busy'] != true || from == null || to == null) return null;
  final now = DateTime.now();
  int mins(DateTime t) => (t.difference(now).inSeconds / 60).ceil().clamp(1, 1 << 20);
  final lo = mins(from), hi = mins(to);
  return hi <= lo ? null : busyEta({'busy': true, 'eta_min': lo, 'eta_max': hi}); // late or no spread: the single time
}

/// The rider's way by road: to the store until they've picked up, then to you. None for drone orders (drones fly
/// straight), once the rider is at the door, or without a fresh rider position.
List<LatLng> _roadStops(Json o) {
  final status = o['status'];
  final rider = _riderAt(o);
  if (rider == null || o['delivery_mode'] == 'drone' || o['drone'] != null || !_active.contains(status) || ['arrived', 'trying_on'].contains(status)) {
    return const [];
  }
  final pickedUp = status == 'out_for_delivery' || ['picked_up', 'arrived'].contains(asJson(o['delivery'] ?? {})['status']);
  return [rider, if (!pickedUp) _at(asJson(o['store'])), _at(asJson(o['address']))];
}

class _OrderBody extends StatelessWidget {
  const _OrderBody({required this.order, required this.reload, this.offers = const [], this.road});
  final Json order;
  final List<Json> offers;
  final Future<void> Function() reload;
  final RoadRoute? road;

  @override
  Widget build(BuildContext context) {
    final o = order;
    final c = context.colors;
    final status = o['status'] as String;
    final drone = o['delivery_mode'] == 'drone';
    final active = _active.contains(status);
    final delivery = asJson(o['delivery'] ?? {});
    final (title, subtitle) = _headline(o, status, drone, delivery);
    final changeable = status == 'placed' || status == 'confirmed';
    final eta = road?.arrives ?? o['eta_at']; // the rider's live road time when there is one
    final range = _busyRange(o, eta);
    return RefreshIndicator(
      onRefresh: reload,
      child: ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
        if ({'delivered', 'completed'}.contains(status) && o['delivered_at'] != null && o['placed_at'] != null)
          _Delivered(took: DateTime.parse('${o['delivered_at']}').difference(DateTime.parse('${o['placed_at']}'))),
        Text(title, style: context.text.headlineMedium),
        const SizedBox(height: 4),
        Text(subtitle, style: context.text.bodyLarge?.copyWith(color: c.muted)),
        for (final x in offers.where((x) => x['status'] == 'proposed')) ...[
          const SizedBox(height: 16),
          _SwapCard(order: o, offer: x, reload: reload),
        ],
        if (active && status != 'placed') ...[
          const SizedBox(height: 12),
          Row(children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(color: c.ink, borderRadius: BorderRadius.circular(99)),
              child: Text(
                ['arrived', 'trying_on'].contains(status)
                    ? 'Here now'
                    : range != null
                        ? 'Arriving in $range'
                        : (until(eta) == 'any moment' ? 'Arriving any moment' : 'Arriving in ${until(eta)}'),
                style: mono(context, color: c.bg, weight: FontWeight.w700),
              ),
            ),
            const SizedBox(width: 10),
            if (drone) StatusPill('By drone', color: c.drone) else if (o['try_at_door'] == true) StatusPill('Try at the door', color: c.accent),
          ]),
        ],
        // Until it's packed: the store's own pace for this many pieces.
        if (o['pick_eta_s'] case final num s) ...[
          const SizedBox(height: 8),
          Text(s < 60 ? 'Packing · almost packed' : 'Packing · about ${(s / 60).ceil()} min',
              style: context.text.bodyMedium?.copyWith(color: c.muted, fontWeight: FontWeight.w600)),
        ],
        if (status != 'cancelled') ...[
          const SizedBox(height: 18),
          _Steps(status: status, drone: drone),
        ],
        if (status == 'placed' && ((o['pay_now'] as num?) ?? 0) > 0) ...[
          const SizedBox(height: 16),
          BusyButton(
            onPressed: () async {
              await payOnline(context, {'order_id': o['id'], 'order_no': o['order_no'], 'pay_now': o['pay_now']});
              await reload();
            },
            child: Text(o['payment_method'] == 'online'
                ? 'Pay ${rupees(o['pay_now'] as num)} to confirm'
                : 'Pay the ${rupees(o['pay_now'] as num)} try-at-door fee to confirm'),
          ),
          const SizedBox(height: 6),
          Text('Unpaid orders are cancelled after 15 minutes.', style: context.text.bodySmall, textAlign: TextAlign.center),
        ],
        if (['out_for_delivery', 'arrived', 'trying_on'].contains(status) && delivery['otp'] != null) ...[
          const SizedBox(height: 16),
          _CodeCard(code: delivery['otp'] as String),
        ],
        if (status == 'trying_on' && o['final_total'] == null) ...[
          const SizedBox(height: 16),
          _DoorChoice(order: o, reload: reload),
        ],
        // The map only while the order is on its way: gone once it's delivered (or cancelled).
        if (active && status != 'placed' && o['delivered_at'] == null) ...[
          const SizedBox(height: 16),
          SizedBox(height: 230, child: _TrackMap(order: o, road: road)),
        ],
        // At the society's gate and not at the door yet.
        if (delivery['gate_at'] != null && status == 'out_for_delivery')
          _InfoRow(
            icon: Icons.door_front_door_outlined,
            title: 'Rider at ${delivery['gate_name'] ?? 'the gate'}',
            body: 'Almost at your door.',
          ),
        if (delivery['signal_lost'] == true && active)
          const _InfoRow(
            icon: Icons.signal_cellular_connected_no_internet_4_bar_rounded,
            title: 'Your rider\'s phone lost signal',
            body: 'We\'re on it, your order is safe.',
          ),
        if (o['together_with'] != null && active)
          _InfoRow(
            icon: Icons.layers_outlined,
            title: 'Coming together with ${o['together_with']}',
            body: "Same rider, one trip. You'll get both orders at once.",
          ),
        // While the shopper tries things on: the same clock the rider sees, ticking every second.
        if (o['status'] == 'trying_on')
          if (_trialEnds(o) case final ends?)
          StreamBuilder<void>(
            stream: Stream.periodic(const Duration(seconds: 1)),
            builder: (context, _) {
              final left = ends.difference(DateTime.now());
              return _InfoRow(
                icon: Icons.timer_outlined,
                title: left.isNegative
                    ? 'Try-on time is up'
                    : '${left.inMinutes}:${(left.inSeconds % 60).toString().padLeft(2, '0')} left to try things on',
                body: left.isNegative ? "Tell your rider what you're keeping." : 'Keep what fits, hand back the rest.',
              );
            },
          ),
        if (delivery['rider_name'] != null && active) ...[
          const SizedBox(height: 12),
          _InfoRow(
            icon: drone ? Icons.person_pin_circle_outlined : Icons.two_wheeler_rounded,
            title: drone ? '${delivery['rider_name']} will bring it up from the pad' : '${delivery['rider_name']} is your rider',
            body: o['try_at_door'] == true
                ? 'They\'ll wait up to ${app.settings['try_at_door_wait_min'] ?? 10} minutes while you try things on.'
                : 'Calls go through a masked number to keep both of you private.',
          ),
          if (['assigned', 'picked_up', 'arrived'].contains(delivery['status']))
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                icon: const Icon(Icons.call_outlined),
                label: Text('Call ${delivery['rider_name']}'),
                onPressed: () async {
                  final message = await attempt(context, () => connectCall(o['id'] as String));
                  if (message != null && context.mounted) showNote(context, message);
                },
              ),
            ),
        ],
        if ((o['amount_due'] as num) > 0)
          _InfoRow(
            icon: Icons.qr_code_2_rounded,
            title: 'Pay ${rupees(o['amount_due'] as num)} by UPI or cash at the door',
            body: o['try_at_door'] == true && o['final_total'] == null
                ? 'If you hand back anything, the rider\'s bill goes down before you pay.'
                : 'Your rider shows a QR code.',
          ),
        const SizedBox(height: 20),
        const SectionLabel('Items'),
        const SizedBox(height: 8),
        // Before packing starts, a piece can change to another size at the same price, and the address can change.
        for (final i in asList(o['items']))
          _ItemRow(item: i, onChangeSize: changeable ? () => _changeSize(context, o, i, reload) : null),
        const SizedBox(height: 14),
        _OrderBill(order: o),
        if (o['exchange_of'] != null)
          _InfoRow(
            icon: Icons.swap_horiz_rounded,
            title: 'Exchange for ${o['exchange_of']}',
            body: 'Nothing to pay. Keep the old piece ready: we\'ll collect it.',
          ),
        for (final r in asList(o['refunds']))
          _InfoRow(
            icon: Icons.currency_rupee_rounded,
            title: 'Refund of ${rupees(r['amount'] as num)} ${r['status'] == 'processed' ? 'sent' : 'on its way'}',
            body: r['to_wallet'] == true
                ? 'It\'s back in your Vestra wallet, ready for your next order.'
                : r['status'] == 'processed'
                ? 'It\'s back in your account.'
                : r['status'] == 'pending_approval'
                    ? 'We\'re checking it. Usually done within a few hours.'
                    : 'UPI refunds usually arrive within 2 hours.',
          ),
        if (status == 'delivered' || status == 'completed' || status == 'return_requested') ...[
          const SizedBox(height: 18),
          _Rating(order: o, reload: reload),
          if (o['can_rate_rider'] == true || o['rider_rating'] != null) ...[
            const SizedBox(height: 12),
            _RateRider(order: o, reload: reload),
          ],
          const SizedBox(height: 12),
          _RatePieces(order: o),
        ],
        const SizedBox(height: 20),
        const SectionLabel('Delivered to'),
        const SizedBox(height: 6),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: Text(_address(asJson(o['address'])), style: context.text.bodyMedium)),
          if (changeable && !drone && o['together_with'] == null)
            TextButton(onPressed: () => _changeAddress(context, o, reload), child: const Text('Change')),
        ]),
        const SizedBox(height: 20),
        if (o['can_cancel'] == true)
          BusyButton(
            outlined: true,
            onPressed: () async {
              if (!await confirm(context, 'Cancel this order?', ((o['try_fee'] as num?) ?? 0) > 0 && ((o['pay_now'] as num?) ?? 0) == 0
                      ? 'Anything you paid is refunded to the same account, except the ${rupees(o['try_fee'] as num)} try-at-door fee.'
                      : 'Anything you paid is refunded to the same account.',
                  yes: 'Cancel order', no: 'Keep it')) {
                return;
              }
              await api('cancel_order', {'p_order': o['id'], 'p_reason': 'Cancelled by customer'});
              await reload();
            },
            child: const Text('Cancel order'),
          ),
        const SizedBox(height: 20),
        Text('Need help with this order?', style: context.text.titleMedium),
        const SizedBox(height: 8),
        // Material, not a coloured Container: the rows' tap ripples paint on it.
        Material(
          color: c.surface,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: Column(children: [
            ListTile(
              leading: Icon(Icons.report_problem_outlined, color: c.accent),
              title: Text('Raise a complaint', style: context.text.titleSmall),
              subtitle: const Text('Wrong, damaged or missing item, late delivery, payment'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => showComplaint(context, orderId: o['id'] as String, orderNo: o['order_no'] as String),
            ),
            if (const {'delivered', 'return_requested', 'completed'}.contains(status))
              ListTile(
                leading: Icon(Icons.receipt_long_outlined, color: c.accent),
                title: Text('Invoice', style: context.text.titleSmall),
                subtitle: const Text('Tax invoice for this order, to view or share'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => InvoiceScreen(orderId: o['id'] as String))),
              ),
            if (o['can_return'] == true)
              ListTile(
                leading: Icon(Icons.assignment_return_outlined, color: c.accent),
                title: Text('Return items for a refund', style: context.text.titleSmall),
                subtitle: const Text('Free pickup. Refund to your original payment method.'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () async {
                  final done = await showModalBottomSheet<bool>(
                    context: context,
                    isScrollControlled: true,
                    showDragHandle: true,
                    builder: (_) => _ReturnSheet(order: o),
                  );
                  if (done == true) await reload();
                },
              ),
            if (o['can_return'] == true &&
                asList(o['items']).any((i) => i['size'] != 'Free' && (i['qty'] as num) > (i['returned_qty'] as num)))
              ListTile(
                leading: Icon(Icons.swap_horiz_rounded, color: c.accent),
                title: Text('Exchange for another size', style: context.text.titleSmall),
                subtitle: const Text('Same piece, new size. Free, and nothing to pay.'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () async {
                  final order = await showModalBottomSheet<String>(
                    context: context,
                    isScrollControlled: true,
                    showDragHandle: true,
                    builder: (_) => _ExchangeSheet(order: o),
                  );
                  await reload();
                  if (order != null && context.mounted) {
                    Navigator.push(context, MaterialPageRoute(builder: (_) => OrderScreen(id: order)));
                  }
                },
              ),
          ]),
        ),
        const SizedBox(height: 16),
        Text('${o['order_no']} · placed ${dayAndTime(o['placed_at'])}',
            textAlign: TextAlign.center, style: context.text.bodySmall),
      ]),
    );
  }

  static (String, String) _headline(Json o, String status, bool drone, Json delivery) => switch (status) {
        'placed' when o['scheduled_for'] != null && ((o['pay_now'] as num?) ?? 0) == 0 => (
            'Booked for ${dayAndTime(o['scheduled_for'])}',
            'The store is closed now. We start packing when it opens.'
          ),
        'placed' => ('Waiting for payment', 'Pay to confirm your order.'),
        'confirmed' => ('Order confirmed', 'Your store is starting on it.'),
        'picking' => ('Packing your order', 'Checking every piece, size and colour.'),
        'packed' => drone
            ? ('Ready for take-off', 'Your bag is being loaded into the drone.')
            : ('Packed', delivery['rider_name'] == null ? 'Finding a rider near the store.' : 'Your rider is picking it up.'),
        'out_for_delivery' => drone ? ('Flying to you', 'Your order is in the air.') : ('On the way', 'Your rider has left the store.'),
        'arrived' => drone ? ('Landed', 'It\'s on the pad. It\'ll be at your door in a minute.') : ('Your rider is at the door', 'Share your delivery code once you have your order.'),
        'trying_on' => ('Try it on', 'Take your time. Keep what fits.'),
        'delivered' => ('Delivered', 'Enjoy! You can return items for 24 hours.'),
        'return_requested' => ('Return booked', 'We\'ll pick it up within 24 hours. Refund starts when it reaches us.'),
        'completed' => ('Completed', 'Thanks for shopping with Vestra.'),
        'cancelled' => ('Cancelled', o['cancel_reason'] as String? ?? 'This order was cancelled.'),
        _ => (humanize(status), ''),
      };

  static String _address(Json a) => [
        a['name'],
        [if (a['tower'] != null) 'Tower ${a['tower']}', a['flat']].whereType<String>().join(', '),
        a['society'],
        a['landmark'],
      ].whereType<String>().where((s) => s.isNotEmpty).join('\n');
}

class _Steps extends StatelessWidget {
  const _Steps({required this.status, required this.drone});
  final String status;
  final bool drone;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final labels = ['Confirmed', 'Packed', drone ? 'Flying' : 'On the way', 'At door', 'Delivered'];
    final at = switch (status) {
      'placed' => -1,
      'confirmed' || 'picking' => 0,
      'packed' => 1,
      'out_for_delivery' => 2,
      'arrived' || 'trying_on' => 3,
      _ => 4,
    };
    final color = drone ? c.drone : c.accent;
    return Row(children: [
      for (var i = 0; i < labels.length; i++)
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 400),
              height: 5,
              margin: const EdgeInsets.only(right: 4),
              decoration: BoxDecoration(color: i <= at ? color : c.line, borderRadius: BorderRadius.circular(9)),
            ),
            const SizedBox(height: 6),
            Text(labels[i],
                maxLines: 2,
                style: context.text.bodySmall?.copyWith(fontSize: 11, height: 1.2,
                    color: i <= at ? c.ink : c.muted, fontWeight: i == at ? FontWeight.w700 : FontWeight.w400)),
          ]),
        ),
    ]);
  }
}

class _CodeCard extends StatelessWidget {
  const _CodeCard({required this.code});
  final String code;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: c.tint, borderRadius: BorderRadius.circular(16)),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Delivery code', style: context.text.titleSmall),
            Text('Share it only after you have your order.', style: context.text.bodySmall),
          ]),
        ),
        Text(code.split('').join(' '), style: mono(context, size: 28, weight: FontWeight.w700, color: c.accent)),
      ]),
    );
  }
}

class _TrackMap extends StatelessWidget {
  const _TrackMap({required this.order, this.road});
  final Json order;
  final RoadRoute? road;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final store = _at(asJson(order['store']));
    final home = _at(asJson(order['address']));
    final drone = order['drone'] == null ? null : asJson(order['drone']);
    final pad = drone == null ? null : _at(drone);
    final rider = _riderAt(order);
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      // 3D on phones, flat on the web. It keeps its map while the order screen rebuilds every few seconds.
      child: VestraMap(
        app: 'in.vestra.customer',
        pins: [
          MapPin(store, icon: Icons.storefront_rounded, color: const Color(0xFF24152B), label: 'Vestra store'),
          if (pad != null) MapPin(pad, icon: Icons.flight_land_rounded, color: c.drone, label: 'Drone pad'),
          MapPin(home, icon: Icons.home_rounded, color: c.accent, label: 'You'),
          if (rider != null) MapPin(rider, color: c.accent, label: 'Your rider', vehicle: true),
        ],
        route: [store, ?pad, home],
        road: road, // the rider's way by road, drawn instead of the straight line when there is one
        routeColor: (drone == null ? c.accent : c.drone).withValues(alpha: 0.6),
        dashed: true,
      ),
    );
  }
}

/// When this try-on ends: the minutes set in Console, from when the rider started it.
DateTime? _trialEnds(Json o) {
  final started = asList(o['timeline']).where((s) => s['status'] == 'trying_on').lastOrNull;
  return started == null
      ? null
      : parseTime(started['at'])?.add(Duration(minutes: ((app.settings['try_at_door_wait_min'] as num?) ?? 10).toInt()));
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.icon, required this.title, required this.body});
  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, color: context.colors.accent),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, style: context.text.titleSmall),
                const SizedBox(height: 2),
                Text(body, style: context.text.bodySmall),
              ]),
            ),
          ]),
        ),
      );
}

class _ItemRow extends StatelessWidget {
  const _ItemRow({required this.item, this.onChangeSize});
  final Json item;
  final VoidCallback? onChangeSize;

  @override
  Widget build(BuildContext context) {
    final i = item;
    final returned = (i['returned_qty'] as num).toInt();
    final qty = (i['qty'] as num).toInt();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(children: [
        SizedBox(
          width: 48,
          height: 58,
          child: ProductSwatch(
              hex: i['colour_hex'] as String?, image: i['image'] as String?, category: i['category'] as String?, radius: 10),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(i['title'] as String, style: context.text.titleSmall),
            Text('${i['size'] == 'Free' ? i['colour'] : 'Size ${i['size']} · ${i['colour']}'} · Qty $qty',
                style: context.text.bodySmall),
            if (returned > 0)
              Text(returned == qty ? 'Returned' : '$returned returned',
                  style: context.text.bodySmall?.copyWith(color: context.colors.warn, fontWeight: FontWeight.w700)),
            if (onChangeSize != null && i['size'] != 'Free')
              InkWell(
                onTap: onChangeSize,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text('Change size',
                      style: context.text.bodySmall?.copyWith(color: context.colors.accent, fontWeight: FontWeight.w700)),
                ),
              ),
          ]),
        ),
        Text(rupees((i['unit_price'] as num) * qty), style: mono(context)),
      ]),
    );
  }
}

class _OrderBill extends StatelessWidget {
  const _OrderBill({required this.order});
  final Json order;

  @override
  Widget build(BuildContext context) {
    final o = order;
    final surge = (o['surge_fee'] as num?) ?? 0; // already inside delivery_fee
    final delivery = (o['delivery_fee'] as num) - surge;
    final wallet = (o['wallet_used'] as num?) ?? 0;
    final fee = ((o['prepaid'] as num?) ?? wallet) - wallet; // the try-at-door fee, paid online before the door
    final paid = wallet + fee;
    Widget row(String l, String v, {bool strong = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(children: [
            Text(l, style: strong ? context.text.titleSmall : context.text.bodyMedium),
            const Spacer(),
            Text(v, style: mono(context, weight: strong ? FontWeight.w700 : FontWeight.w500)),
          ]),
        );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(children: [
        row('Items', rupees(o['subtotal'] as num)),
        row('Delivery', delivery == 0 ? 'Free' : rupees(delivery)),
        if (surge > 0) row('High demand fee', rupees(surge)),
        if (((o['try_fee'] as num?) ?? 0) > 0) row('Try at the door', rupees(o['try_fee'] as num)),
        if (((o['gift_fee'] as num?) ?? 0) > 0)
          row(o['gift_note'] is String ? 'Gift wrap · "${o['gift_note']}"' : 'Gift wrap', rupees(o['gift_fee'] as num)),
        if ((o['discount'] as num) > 0)
          row(o['exchange_of'] != null ? 'Exchange' : 'Coupon ${o['coupon_code'] ?? ''}', '−${rupees(o['discount'] as num)}'),
        if (wallet > 0) row('Vestra wallet', '−${rupees(wallet)}'),
        if (fee > 0) row('Try-at-door fee paid online', '−${rupees(fee)}'),
        const Divider(height: 16),
        if (o['final_total'] != null && o['final_total'] != o['total']) ...[
          row('Order total', rupees(o['total'] as num)),
          row(o['payment_method'] == 'online' ? 'Kept after try-on' : 'Paid after try-on',
              rupees(((o['final_total'] as num) - paid).clamp(0, double.infinity)), strong: true),
        ] else
          row(
              (o['total'] as num) == 0
                  ? 'Nothing to pay'
                  : (o['total'] as num) - paid <= 0
                      ? 'Paid from your wallet'
                      : o['payment_method'] == 'online'
                      ? 'Paid online'
                      : (o['payment_status'] == 'paid' ? 'Paid at the door' : 'Pay at the door'),
              rupees((o['total'] as num) - paid),
              strong: true),
      ]),
    );
  }
}

class _Rating extends StatelessWidget {
  const _Rating({required this.order, required this.reload});
  final Json order;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final rating = (order['rating'] as num?)?.toInt() ?? 0;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
      child: Row(children: [
        Expanded(child: Text(rating == 0 ? 'How was this delivery?' : 'Thanks for rating', style: context.text.titleSmall)),
        for (var s = 1; s <= 5; s++)
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '$s star${s == 1 ? '' : 's'}',
            icon: Icon(s <= rating ? Icons.star_rounded : Icons.star_outline_rounded,
                color: s <= rating ? context.colors.drone : context.colors.muted),
            onPressed: () async {
              await attempt(context, () => api('rate_order', {'p_order': order['id'], 'p_rating': s}));
              await reload();
            },
          ),
      ]),
    );
  }
}

/// Stars for the rider once the order is delivered, with a short note if they like. Rated once; then it says how.
class _RateRider extends StatefulWidget {
  const _RateRider({required this.order, required this.reload});
  final Json order;
  final Future<void> Function() reload;

  @override
  State<_RateRider> createState() => _RateRiderState();
}

class _RateRiderState extends State<_RateRider> {
  final _note = TextEditingController();
  int _stars = 0;

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final note = _note.text.trim();
    await attempt(context, () => api('rate_rider', {'p_order': widget.order['id'], 'p_rating': _stars, 'p_note': note.isEmpty ? null : note}));
    await widget.reload();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rated = (widget.order['rider_rating'] as num?)?.toInt();
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: rated != null
          ? Text('You rated your rider $rated★', style: context.text.titleSmall)
          : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                Expanded(child: Text('Rate your rider', style: context.text.titleSmall)),
                for (var s = 1; s <= 5; s++)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '$s star${s == 1 ? '' : 's'}',
                    icon: Icon(s <= _stars ? Icons.star_rounded : Icons.star_outline_rounded, color: s <= _stars ? c.drone : c.muted),
                    onPressed: () => setState(() => _stars = s),
                  ),
              ]),
              if (_stars > 0) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: _note,
                  maxLength: 200,
                  maxLines: 2,
                  minLines: 1,
                  decoration: const InputDecoration(hintText: 'Anything to add? (optional)'),
                ),
                const SizedBox(height: 4),
                BusyButton(onPressed: _send, child: const Text('Send rating')),
              ],
            ]),
    );
  }
}

class _ReturnSheet extends StatefulWidget {
  const _ReturnSheet({required this.order});
  final Json order;

  @override
  State<_ReturnSheet> createState() => _ReturnSheetState();
}

class _ReturnSheetState extends State<_ReturnSheet> {
  final Map<String, int> _picked = {};
  String? _reason;
  static const _reasons = ['Too big', 'Too small', 'Didn\'t like the colour', 'Not as pictured', 'Damaged or defective'];

  @override
  Widget build(BuildContext context) {
    final items = asList(widget.order['items'])
        .where((i) => (i['qty'] as num) > (i['returned_qty'] as num) && i['no_returns'] != true)
        .toList();
    final refund = items.where((i) => _picked.containsKey(i['id'])).fold<num>(0, (n, i) => n + (i['unit_price'] as num) * _picked[i['id']]!);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Return items', style: context.text.titleLarge),
            const SizedBox(height: 4),
            Text('We pick it up within 24 hours. Your refund starts when it reaches our store.', style: context.text.bodySmall),
            const SizedBox(height: 12),
            for (final i in items)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _picked.containsKey(i['id']),
                onChanged: (on) => setState(() => on == true
                    ? _picked[i['id'] as String] = (i['qty'] as num).toInt() - (i['returned_qty'] as num).toInt()
                    : _picked.remove(i['id'])),
                title: Text(i['title'] as String, style: context.text.titleSmall),
                subtitle: Text(i['size'] == 'Free' ? i['colour'] as String : 'Size ${i['size']} · ${i['colour']}'),
                secondary: Text(rupees(i['unit_price'] as num), style: mono(context)),
              ),
            const SizedBox(height: 8),
            const SectionLabel('Why are you returning it?'),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final r in _reasons) ChoiceChip(label: Text(r), selected: _reason == r, onSelected: (_) => setState(() => _reason = r)),
            ]),
            const SizedBox(height: 16),
            BusyButton(
              onPressed: _picked.isEmpty || _reason == null
                  ? null
                  : () async {
                      await api('request_return', {
                        'p_order': widget.order['id'],
                        'p_items': [for (final e in _picked.entries) {'order_item_id': e.key, 'qty': e.value}],
                        'p_reason': _reason,
                      });
                      if (context.mounted) Navigator.pop(context, true);
                    },
              child: Text(refund == 0 ? 'Book return pickup' : 'Book pickup · refund ${rupees(refund)}'),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The delivered moment: a tick that springs in and how fast it came, the number Vestra promises.
class _Delivered extends StatelessWidget {
  const _Delivered({required this.took});
  final Duration took;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final m = took.inMinutes, s = took.inSeconds % 60;
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        color: c.surface,
        border: Border.all(color: c.ok.withValues(alpha: 0.35)),
      ),
      child: Row(children: [
        TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: 1),
          duration: const Duration(milliseconds: 900),
          curve: Curves.elasticOut,
          builder: (context, t, child) => Transform.scale(scale: t, child: child),
          child: Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(shape: BoxShape.circle, color: c.ok),
            child: const Icon(Icons.check_rounded, color: Colors.white, size: 34),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Delivered in ${m > 0 ? '$m min ' : ''}$s sec', style: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
            Text(took.inMinutes < 15 ? 'Faster than our 15-minute promise.' : 'Thanks for waiting. Enjoy!',
                style: context.text.bodyMedium?.copyWith(color: c.muted)),
          ]),
        ),
      ]),
    );
  }
}

/// Stars for each piece once it's delivered; a tap opens the review sheet with photos.
class _RatePieces extends StatelessWidget {
  const _RatePieces({required this.order});
  final Json order;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => asList(await api('my_order_reviews', {'p_order': order['id']})),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, mine, reload) {
          final c = context.colors;
          final stars = {for (final r in mine) r['order_item_id']: (r['rating'] as num).toInt()};
          return Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 6),
            decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Rate your pieces', style: context.text.titleSmall),
              Text('Your stars and photos help others pick the right size.', style: context.text.bodySmall),
              for (final i in asList(order['items']))
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(i['title'] as String, style: context.text.bodyMedium),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    for (var s = 1; s <= 5; s++)
                      Icon(s <= (stars[i['id']] ?? 0) ? Icons.star_rounded : Icons.star_outline_rounded,
                          size: 20, color: s <= (stars[i['id']] ?? 0) ? c.drone : c.muted),
                    const SizedBox(width: 6),
                  ]),
                  onTap: () async {
                    final saved = await showModalBottomSheet<bool>(
                      context: context,
                      isScrollControlled: true,
                      showDragHandle: true,
                      builder: (_) => ReviewSheet(item: i, rating: stars[i['id']] ?? 0),
                    );
                    if (saved == true) {
                      await reload();
                      if (context.mounted) showNote(context, 'Thanks! Your review is live.');
                    }
                  },
                ),
            ]),
          );
        },
      );
}

/// Pick a delivered piece and another size of it at the same price. Pops the new order's id.
class _ExchangeSheet extends StatefulWidget {
  const _ExchangeSheet({required this.order});
  final Json order;

  @override
  State<_ExchangeSheet> createState() => _ExchangeSheetState();
}

class _ExchangeSheetState extends State<_ExchangeSheet> {
  Json? _item;
  String? _sku;
  String? _why;
  static const _reasons = ['Too tight', 'Too loose', 'Too short', 'Too long'];

  @override
  Widget build(BuildContext context) {
    final items = asList(widget.order['items'])
        .where((i) => i['size'] != 'Free' && (i['qty'] as num) > (i['returned_qty'] as num) && i['no_returns'] != true)
        .toList();
    final item = _item ?? (items.length == 1 ? items.first : null);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Exchange for another size', style: context.text.titleLarge),
          const SizedBox(height: 4),
          Text('We send the new size now, free. Keep the old piece ready and we collect it within 24 hours.',
              style: context.text.bodySmall),
          const SizedBox(height: 12),
          if (items.length > 1)
            for (final i in items)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(item?['id'] == i['id'] ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                    color: context.colors.accent),
                onTap: () => setState(() {
                  _item = i;
                  _sku = null;
                }),
                title: Text(i['title'] as String, style: context.text.titleSmall),
                subtitle: Text('Size ${i['size']} · ${i['colour']}'),
              ),
          if (item != null)
            Live<Json>(
              key: ValueKey(item['id']),
              load: () async => asJson(await api('product_detail', {'p_product': item['product_id'], 'p_store': app.storeId})),
              builder: (context, p, _) {
                final options = asList(p['skus'])
                    .where((s) => s['id'] != item['sku_id'] && s['price'] == item['unit_price'] && (s['available'] as num) > 0)
                    .toList();
                if (options.isEmpty) {
                  return const MessagePanel(
                    icon: Icons.inventory_2_outlined,
                    title: 'No other size in stock right now',
                    body: 'You can still return it for a refund.',
                  );
                }
                return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  const SectionLabel('New size'),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final s in options)
                      ChoiceChip(
                        label: Text(s['colour'] == item['colour'] ? '${s['size']}' : '${s['size']} · ${s['colour']}'),
                        selected: _sku == s['id'],
                        onSelected: (_) => setState(() => _sku = s['id'] as String),
                      ),
                  ]),
                  const SizedBox(height: 16),
                  const SectionLabel('Why? (optional)'),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final r in _reasons)
                      ChoiceChip(
                        label: Text(r),
                        selected: _why == r,
                        onSelected: (on) => setState(() => _why = on ? r : null),
                      ),
                  ]),
                  const SizedBox(height: 16),
                  BusyButton(
                    onPressed: _sku == null
                        ? null
                        : () async {
                            final r = asJson(await api('request_exchange',
                                {'p_order': widget.order['id'], 'p_order_item': item['id'], 'p_sku': _sku, 'p_reason': _why}));
                            if (context.mounted) Navigator.pop(context, r['order_id'] as String);
                          },
                    child: const Text('Send the new size'),
                  ),
                ]);
              },
            ),
        ]),
      ),
    );
  }
}

/// Keep all / keep a few: during try at the door the shopper marks what goes back. The rider sees it and settles.
class _DoorChoice extends StatefulWidget {
  const _DoorChoice({required this.order, required this.reload});
  final Json order;
  final Future<void> Function() reload;

  @override
  State<_DoorChoice> createState() => _DoorChoiceState();
}

class _DoorChoiceState extends State<_DoorChoice> {
  // Starts from what was already sent, so reopening the screen shows the same choice.
  late final Map<String, int> _back = {
    for (final r in asList(widget.order['door_choice'])) r['order_item_id'] as String: (r['qty'] as num).toInt(),
  };

  Future<void> _send(Map<String, int> back) async {
    await api('door_choose', {
      'p_order': widget.order['id'],
      'p_returned': [for (final e in back.entries) if (e.value > 0) {'order_item_id': e.key, 'qty': e.value}],
    });
    await widget.reload();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final items = asList(widget.order['items']);
    final sent = widget.order['door_choice'] != null;
    final count = _back.values.fold(0, (n, q) => n + q);
    final keep = items.fold<num>(0, (s, i) => s + (i['unit_price'] as num) * ((i['qty'] as num) - (_back[i['id']] ?? 0)));
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('What are you keeping?', style: context.text.titleMedium),
          const SizedBox(height: 4),
          Text('Tap anything you\'re sending back. Your rider checks the pieces and settles the bill.',
              style: context.text.bodySmall?.copyWith(color: c.muted)),
          const SizedBox(height: 10),
          for (final i in items)
            for (var n = 0; n < (i['qty'] as num).toInt(); n++)
              _PieceChoice(
                item: i,
                back: n < (_back[i['id']] ?? 0),
                onTap: i['no_returns'] == true ? null : () => setState(() {
                  final id = i['id'] as String;
                  final now = _back[id] ?? 0;
                  _back[id] = n < now ? now - 1 : now + 1;
                }),
              ),
          const SizedBox(height: 8),
          Text(count == 0 ? 'Keeping everything · ${rupees(keep)}' : 'Keeping ${rupees(keep)} · sending back $count',
              style: context.text.titleSmall),
          const SizedBox(height: 12),
          if (count == 0)
            BusyButton(onPressed: () => _send(const {}), child: const Text('Keep everything'))
          else
            BusyButton(onPressed: () => _send(_back), child: Text('Send back $count, keep the rest')),
          if (sent) ...[
            const SizedBox(height: 8),
            Row(children: [
              Icon(Icons.check_circle_rounded, size: 18, color: c.ok),
              const SizedBox(width: 6),
              Expanded(
                child: Text('Sent to your rider. You can still change it until they settle the bill.',
                    style: context.text.bodySmall?.copyWith(color: c.ok)),
              ),
            ]),
          ],
        ]),
      ),
    );
  }
}

class _PieceChoice extends StatelessWidget {
  const _PieceChoice({required this.item, required this.back, required this.onTap});
  final Json item;
  final bool back;

  /// Null for a no-returns piece, which can't be handed back.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Material(
        color: back ? c.warn.withValues(alpha: 0.1) : c.ok.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Row(children: [
              SizedBox(
                width: 48,
                height: 58,
                child: ProductSwatch(hex: item['colour_hex'] as String?, image: item['image'] as String?, radius: 10),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(item['title'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
                  Text('${item['size'] == 'Free' ? item['colour'] : 'Size ${item['size']}'} · ${rupees(item['unit_price'] as num)}',
                      style: context.text.bodySmall),
                ]),
              ),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                child: onTap == null
                    ? StatusPill('No returns', key: const ValueKey('fixed'), color: c.muted)
                    : back
                    ? StatusPill('Send back', key: const ValueKey('back'), color: c.warn)
                    : StatusPill('Keep', key: const ValueKey('keep'), color: c.ok),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Sizes of the same piece at the same price that are in stock here; picking one changes the order.
Future<void> _changeSize(BuildContext context, Json order, Json item, Future<void> Function() reload) async {
  final product = asJson(await attempt(context, () => api('product_detail', {'p_product': item['product_id'], 'p_store': app.storeId})));
  if (!context.mounted || product.isEmpty) return;
  final sizes = [
    for (final s in asList(product['skus']))
      if (s['colour'] == item['colour'] && s['price'] == item['unit_price'] && s['id'] != item['sku_id']) s,
  ];
  final picked = await showModalBottomSheet<Json>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Change size', style: context.text.titleLarge),
          const SizedBox(height: 4),
          Text('${item['title']} · now ${item['size']}', style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
          const SizedBox(height: 16),
          if (sizes.isEmpty)
            const Text('No other size at this price is in stock right now.')
          else
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final s in sizes)
                ChoiceChip(
                  label: Text(s['size'] as String),
                  selected: false,
                  onSelected: (s['available'] as num) > 0 ? (_) => Navigator.pop(context, s) : null,
                ),
            ]),
        ]),
      ),
    ),
  );
  if (picked == null || !context.mounted) return;
  await attempt(context, () => api('order_change_size', {'p_order': order['id'], 'p_item': item['id'], 'p_sku': picked['id']}));
  await reload();
}

/// Another saved address in the same delivery area.
Future<void> _changeAddress(BuildContext context, Json order, Future<void> Function() reload) async {
  final picked = await showModalBottomSheet<Json>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 16), children: [
        Text('Deliver to', style: context.text.titleLarge),
        const SizedBox(height: 4),
        Text('Addresses nearby only, so your delivery fee and time stay the same.',
            style: context.text.bodySmall?.copyWith(color: context.colors.muted)),
        const SizedBox(height: 8),
        for (final a in app.addresses)
          ListTile(
            leading: Icon(labelIcon(a['label'])),
            title: Text(a['label'] as String? ?? 'Address'),
            subtitle: Text([a['flat'], a['society']].whereType<String>().where((x) => x.isNotEmpty).join(', ')),
            enabled: a['serviceable'] == true,
            onTap: () => Navigator.pop(context, a),
          ),
      ]),
    ),
  );
  if (picked == null || !context.mounted) return;
  await attempt(context, () => api('order_change_address', {'p_order': order['id'], 'p_address': picked['id']}));
  await reload();
}

/// The picker couldn't find an item and offers another: yes or no before the clock runs out.
class _SwapCard extends StatelessWidget {
  const _SwapCard({required this.order, required this.offer, required this.reload});
  final Json order, offer;
  final Future<void> Function() reload;

  Future<void> _answer(BuildContext context, bool yes) async {
    final r = await attempt(context, () async => asJson(await api('respond_substitute', {
          'p_order': order['id'],
          'p_item': offer['item_id'],
          'p_accept': yes,
        })));
    if (r == null || !context.mounted) {
      await reload();
      return;
    }
    final to = asJson(offer['to'])['title'];
    showNote(context, switch (r['result']) {
      'accepted' => "Done. We'll send $to instead.",
      'declined' => "Okay. We've taken it off your order.",
      'sold_out' => "Sorry, $to just sold out. We've taken the item off your order.",
      _ => "Too late to answer. We've taken the item off your order.",
    });
    await reload();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final from = asJson(offer['from']);
    final to = asJson(offer['to']);
    final change = (offer['price_change'] as num?) ?? 0;
    final prepaid = order['payment_status'] == 'paid';
    final money = change == 0
        ? 'Same price'
        : change > 0
            ? '+${rupees(change)} at the door'
            : (prepaid ? '−${rupees(-change)}, refunded to you' : '−${rupees(-change)} off your bill');
    final details = [to['size'], to['colour']].where((v) => v != null && '$v'.isNotEmpty).join(', ');
    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: c.accent, width: 1.5)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text('${from['title']} is out of stock', style: context.text.titleMedium)),
            Countdown(seconds: ((offer['expires_in'] as num?) ?? 0).toInt(), onEnd: reload),
          ]),
          const SizedBox(height: 10),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 72, height: 90, child: ProductSwatch(hex: to['colour_hex'] as String?, image: to['image'] as String?, radius: 10)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Take this instead?', style: context.text.bodySmall?.copyWith(color: c.muted)),
                Text('${to['title']}', style: context.text.titleSmall, maxLines: 2, overflow: TextOverflow.ellipsis),
                if (details.isNotEmpty) Text(details, style: context.text.bodySmall),
                const SizedBox(height: 4),
                Text('${rupees(to['price'] as num)} · $money', style: context.text.bodyMedium?.copyWith(fontWeight: FontWeight.w700)),
              ]),
            ),
          ]),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(child: BusyButton(outlined: true, onPressed: () => _answer(context, false), child: const Text('No, remove it'))),
            const SizedBox(width: 10),
            Expanded(child: BusyButton(onPressed: () => _answer(context, true), child: const Text('Yes, send it'))),
          ]),
          const SizedBox(height: 6),
          Text("If you don't answer in time, we'll take the item off your order.", style: context.text.bodySmall),
        ]),
      ),
    );
  }
}
