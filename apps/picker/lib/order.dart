import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

import 'alarm.dart';

// An order in the picker's hands: the ringing offer, then picking it shelf by shelf against the timer. Times come from
// the server's clock ([skew] is server minus phone), so a phone with the wrong time still counts right. The server
// checks the scans again when packing.

String mmss(int seconds) {
  final s = seconds.abs();
  return '${seconds < 0 ? '+' : ''}${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

DateTime _at(dynamic v) => DateTime.parse('$v');

/// The order on offer: rings until Start picking, with the seconds left before it goes to someone else.
class NewOrderView extends StatefulWidget {
  const NewOrderView({super.key, required this.order, required this.skew, required this.onStart});
  final Json order;
  final Duration skew;
  final Future<void> Function() onStart;

  @override
  State<NewOrderView> createState() => _NewOrderViewState();
}

class _NewOrderViewState extends State<NewOrderView> with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))..repeat(reverse: true);
  bool _starting = false;

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final o = widget.order;
    final items = asList(o['items']);
    final left = (o['accept_s'] as num).toInt() - DateTime.now().add(widget.skew).difference(_at(o['offered_at'])).inSeconds;
    final first = items.isEmpty ? null : items.first;
    final total = (o['accept_s'] as num).toInt();
    final urgent = left <= 10;
    final ring = urgent ? c.danger : c.accent;
    return Container(
      color: c.bg,
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      child: Column(
        children: [
          Text(
            'NEW ORDER',
            style: context.text.labelLarge?.copyWith(color: ring, letterSpacing: 3, fontWeight: FontWeight.w800),
          ),
          Text('${o['order_no']}', style: mono(context, size: 28, weight: FontWeight.w800)),
          if (o['rider_at_store_at'] != null) RiderHere(since: o['rider_at_store_at']),
          const SizedBox(height: 18),
          // Countdown ring around a pulsing bell: how long is left, at a glance.
          AnimatedBuilder(
            animation: _pulse,
            builder: (context, child) => Container(
              width: 170,
              height: 170,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: ring.withValues(alpha: 0.45 * _pulse.value),
                    blurRadius: 34,
                    spreadRadius: 10 * _pulse.value,
                  ),
                ],
              ),
              child: child,
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                SizedBox.expand(
                  child: CircularProgressIndicator(
                    value: total > 0 ? (left / total).clamp(0.0, 1.0) : 0,
                    strokeWidth: 9,
                    strokeCap: StrokeCap.round,
                    backgroundColor: c.surface,
                    color: ring,
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.notifications_active_rounded, size: 46, color: ring),
                    Text(
                      left > 0 ? '${left}s' : '0s',
                      style: mono(context, size: 26, weight: FontWeight.w800, color: ring),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              StatusPill('${o['pieces']} piece${o['pieces'] == 1 ? '' : 's'}', color: c.ink),
              StatusPill('${items.length} item${items.length == 1 ? '' : 's'}', color: c.ink),
              if (first?['bin_code'] != null) StatusPill('Starts at ${first!['bin_code']}', color: c.accent),
              if (o['gift'] == true) StatusPill('Gift: wrap it', color: c.accent),
            ],
          ),
          const SizedBox(height: 16),
          // What's coming, so the walk to the first shelf starts with the picture in mind.
          Expanded(
            child: ListView(
              children: [
                for (final i in items)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 52,
                          height: 64,
                          child: ProductSwatch(
                            hex: i['colour_hex'] as String?,
                            image: i['image'] as String?,
                            radius: 12,
                            fit: BoxFit.contain,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('${i['title']}', style: context.text.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                              Text('${i['size']} · ${i['colour']}', style: context.text.bodySmall?.copyWith(color: c.muted)),
                              if (i['bin_code'] != null)
                                Text(
                                  '${i['bin_code']}',
                                  style: mono(context, size: 13, weight: FontWeight.w700, color: c.accent),
                                ),
                            ],
                          ),
                        ),
                        Text('×${i['qty']}', style: mono(context, size: 20, weight: FontWeight.w800)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            left > 0 ? 'Start within ${left}s or it goes to someone else' : 'Passing it to someone else…',
            style: context.text.bodyMedium?.copyWith(color: urgent ? c.danger : c.muted),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 68,
            child: FilledButton.icon(
              onPressed: _starting || left <= 0
                  ? null
                  : () async {
                      setState(() => _starting = true);
                      await widget.onStart();
                      if (mounted) setState(() => _starting = false);
                    },
              icon: const Icon(Icons.play_arrow_rounded, size: 30),
              label: const Text('Start picking'),
              style: FilledButton.styleFrom(
                backgroundColor: c.accent,
                foregroundColor: c.onAccent,
                textStyle: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

/// Picking: the shelf on top, the timer, the product big, scan each piece; Not on this shelf; Pack when done.
class PickingView extends StatefulWidget {
  const PickingView({super.key, required this.order, required this.skew, required this.onMe});
  final Json order;
  final Duration skew;
  final void Function(Json me) onMe;

  @override
  State<PickingView> createState() => _PickingViewState();
}

class _PickingViewState extends State<PickingView> {
  final Map<String, int> _got = {}; // pieces scanned per sku
  final List<String> _scans = [];
  bool _warned = false;
  bool _packing = false;
  String? _flash; // last scan message
  bool _flashOk = true;
  List<Json> _subs = const []; // substitutes offered on this order, newest first
  final Set<Object?> _told = {}; // answers already shown
  StreamSubscription<void>? _live;
  Timer? _subPoll;
  int _subTicks = 0;
  int _subLatest = 0; // the newest substitute check: an older one answering late is dropped

  List<Json> get _items => asList(widget.order['items']);
  int _need(Json i) => ((i['qty'] as num) - ((i['returned_qty'] as num?) ?? 0)).toInt();
  bool _done(Json i) => (_got[i['sku_id']] ?? 0) >= _need(i);

  /// The open substitute offer for an item, waiting for the customer.
  Json? _waitingFor(Json i) => _subs.where((x) => x['status'] == 'proposed' && asJson(x['from'])['sku_id'] == i['sku_id']).firstOrNull;
  bool get _anyWaiting => _subs.any((x) => x['status'] == 'proposed');
  Json? get _current => _items.where((i) => !_done(i) && _waitingFor(i) == null).firstOrNull;

  @override
  void initState() {
    super.initState();
    _subStatus(first: true);
    _live = onLive({'substitute'}, _subStatus);
    // Without instant updates (or if one is missed), check every few seconds while the customer is deciding.
    _subPoll = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_anyWaiting && !(liveConnected && (_subTicks++).isOdd)) _subStatus();
    });
  }

  @override
  void dispose() {
    _live?.cancel();
    _subPoll?.cancel();
    super.dispose();
  }

  /// The order's substitute offers. A new answer is shown once, and the order reloaded (the item is swapped or gone).
  Future<void> _subStatus({bool first = false}) async {
    final mine = ++_subLatest;
    final Json r;
    try {
      r = asJson(await api('floor_substitute_status', {'p_order': widget.order['id']}));
    } catch (_) {
      return; // a background check: the next one, or the floor's own poll, catches up
    }
    if (!mounted || mine != _subLatest) return;
    final subs = asList(r['substitutes']);
    final answered = [
      for (final x in subs)
        if (x['status'] != 'proposed' && _told.add(x['id'])) x,
    ];
    setState(() => _subs = subs);
    if (first || answered.isEmpty) return;
    for (final x in answered) {
      final from = asJson(x['from']), to = asJson(x['to']);
      HapticFeedback.heavyImpact();
      showNote(context, switch (x['status']) {
        'accepted' => 'Customer said yes: pick ${to['title']} (${to['size']}, ${to['colour']}).',
        'declined' => 'Customer said no: ${from['title']} is off the order.',
        'sold_out' => '${to['title']} sold out: ${from['title']} is off the order.',
        _ => 'No answer in time: ${from['title']} is off the order.',
      });
    }
    widget.onMe(asJson(r['me']));
  }

  /// Can't find it anywhere: offer the customer something close instead of dropping it.
  Future<void> _suggest(Json i) async {
    final r = await attempt(
      context,
      () async => asJson(await api('floor_substitutes', {'p_order': widget.order['id'], 'p_sku': i['sku_id']})),
    );
    if (r == null || !mounted) return;
    final options = asList(r['candidates']);
    if (options.isEmpty) {
      showNote(context, 'Nothing close enough is in stock. Mark it not available instead.');
      return;
    }
    final pick = await showModalBottomSheet<Json>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => _SubstituteSheet(item: i, options: options, prepaid: r['prepaid'] == true),
    );
    if (pick == null || !mounted) return;
    final p = await attempt(
      context,
      () async => asJson(
        await api('floor_propose_substitute', {
          'p_order': widget.order['id'],
          'p_sku': i['sku_id'],
          'p_shelf': i['bin_code'],
          'p_sub_sku': pick['sku_id'],
        }),
      ),
    );
    if (p == null || !mounted) return;
    if (p['result'] == 'moved') {
      showNote(context, 'Another shelf has it: try ${p['shelf']}.');
    } else {
      _subLatest++; // a check started before this offer would hide it
      setState(() => _subs = [asJson(p['substitute']), ..._subs]);
      showNote(
        context,
        _current == null ? 'Asked the customer. Waiting for their answer.' : 'Asked the customer. Pick the other items while you wait.',
      );
    }
    widget.onMe(asJson(p['me']));
  }

  int get _left {
    final o = widget.order;
    final elapsed = DateTime.now().add(widget.skew).difference(_at(o['pick_started_at'])).inSeconds;
    return (o['pick_allowed_s'] as num).toInt() - elapsed;
  }

  bool _matches(Json i, String code) {
    final c = code.trim().toUpperCase();
    return c == '${i['barcode'] ?? ''}'.toUpperCase() || c == '${i['sku_code']}'.toUpperCase();
  }

  void _scan(String code) {
    final hit = [?_current, ..._items].where((i) => !_done(i) && _matches(i, code)).firstOrNull;
    setState(() {
      if (hit == null) {
        final extra = _items.any((i) => _matches(i, code));
        _flashOk = false;
        _flash = extra ? 'You already have every piece of that item.' : 'That isn\'t in this order. Check the size and colour.';
        HapticFeedback.heavyImpact();
      } else {
        _got[hit['sku_id'] as String] = (_got[hit['sku_id']] ?? 0) + 1;
        _scans.add(code.trim());
        _flashOk = true;
        _flash = '${hit['title']} · ${_got[hit['sku_id']]} of ${_need(hit)}';
        HapticFeedback.mediumImpact();
      }
    });
  }

  // PNA: the item isn't where it should be. The server sends the picker to another shelf that has it, or cancels the
  // pieces still missing (the customer is told and a ticket goes to Vestra).
  Future<void> _pna(Json i) async {
    final missing = _need(i) - (_got[i['sku_id']] ?? 0);
    final canSwap = (_got[i['sku_id']] ?? 0) == 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(Icons.search_off_rounded, size: 40, color: context.colors.danger),
        title: const Text('Mark this item not available?'),
        content: Text(
          '${i['title']} (${i['size']}, ${i['colour']}) isn\'t on ${i['bin_code'] ?? 'its shelf'}. '
          'If another shelf has it you\'ll be sent there; if not, $missing piece${missing == 1 ? '' : 's'} '
          'will be cancelled for the customer.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('No')),
          if (canSwap) OutlinedButton(onPressed: () => Navigator.pop(context, false), child: const Text('Suggest a substitute')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Yes, PNA')),
        ],
      ),
    );
    if (ok == false && mounted) return _suggest(i);
    if (ok != true || !mounted) return;
    final r = await attempt(
      context,
      () async => asJson(
        await api('floor_pna', {'p_order': widget.order['id'], 'p_sku': i['sku_id'], 'p_shelf': i['bin_code'], 'p_missing': missing}),
      ),
    );
    if (r == null || !mounted) return;
    if (r['result'] == 'moved') {
      showNote(context, 'Try shelf ${r['shelf']}.');
    } else {
      HapticFeedback.heavyImpact();
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(r['result'] == 'order_cancelled' ? 'Order cancelled' : 'Item cancelled'),
          content: Text(
            r['result'] == 'order_cancelled'
                ? 'Nothing in ${widget.order['order_no']} is in stock, so the order is cancelled and the customer told. '
                      'Ticket ${r['ticket']} asks the store where the stock went.'
                : '$missing piece${missing == 1 ? '' : 's'} cancelled and the customer told. Pick the rest. '
                      'Ticket ${r['ticket']} asks the store where the stock went.',
          ),
          actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
        ),
      );
    }
    widget.onMe(asJson(r['me']));
  }

  /// Packing is the bag scan: the bag's ID goes on the order, and the rider can pick up by it.
  Future<void> _pack(String bag) async {
    if (_packing || bag.trim().isEmpty) return;
    setState(() => _packing = true);
    final r = await attempt(
      context,
      () async => asJson(await api('floor_pack', {'p_order': widget.order['id'], 'p_scanned': _scans, 'p_bag': bag})),
    );
    if (!mounted) return;
    setState(() => _packing = false);
    if (r == null) return;
    final c = context.colors;
    final onTime = r['on_time'] == true;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(onTime ? Icons.check_circle_rounded : Icons.timer_off_rounded, size: 48, color: onTime ? c.ok : c.warn),
        title: Text('${r['order_no']} packed'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // The label: what goes on the bag and what the rider scans.
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14)),
              child: Column(
                children: [
                  Text(
                    '${r['order_no']}',
                    style: mono(context, size: 28, weight: FontWeight.w800, color: Colors.black),
                  ),
                  if (r['bag'] != null)
                    Text(
                      'Bag ${r['bag']}',
                      style: mono(context, size: 15, weight: FontWeight.w700, color: Colors.black54),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '${onTime ? 'On time' : 'Late'}: ${mmss((r['taken_s'] as num).toInt())} of ${mmss((r['allowed_s'] as num).toInt())}.\n'
              '${r['delivery_mode'] == 'drone' ? 'Take it to the drone pad.' : 'Put it on the counter.'}'
              '${r['rider_told'] == true ? ' The rider has been told.' : ''}',
              textAlign: TextAlign.center,
            ),
          ],
        ),
        actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Next order'))],
      ),
    );
    widget.onMe(asJson(r['me']));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final left = _left;
    if (left <= 20 && !_warned) {
      _warned = true;
      alertOnce();
    }
    final late = left <= 20;
    final timerColour = late ? c.danger : c.ok;
    final cur = _current;
    final waiting = cur == null && _anyWaiting;
    final allDone = cur == null && !waiting;
    final total = _items.fold<int>(0, (n, i) => n + _need(i));
    final picked = _items.fold<int>(0, (n, i) => n + math.min(_got[i['sku_id']] ?? 0, _need(i)));
    final allowed = (widget.order['pick_allowed_s'] as num).toInt();
    // The shelf and the timer stay pinned at the top; the product and the rest scroll under them.
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Shelf banner and timer.
              Row(
                children: [
                  Expanded(
                    child: Container(
                      height: 78,
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(18),
                        gradient: LinearGradient(
                          colors: allDone ? [c.ok, c.ok] : (waiting ? [c.warn, c.warn] : [c.accent, Color.lerp(c.accent, c.drone, 0.45)!]),
                        ),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            allDone ? 'ALL PICKED' : (waiting ? 'WAITING' : 'GO TO SHELF'),
                            style: context.text.labelMedium?.copyWith(color: c.onAccent, letterSpacing: 2, fontWeight: FontWeight.w800),
                          ),
                          Text(
                            allDone ? 'Pack the order' : (waiting ? 'For the customer' : '${cur!['bin_code'] ?? 'No shelf set'}'),
                            style: allDone || waiting
                                ? context.text.headlineSmall?.copyWith(color: c.onAccent, fontWeight: FontWeight.w800)
                                : mono(context, size: 28, weight: FontWeight.w800, color: c.onAccent),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 78,
                    height: 78,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        SizedBox.expand(
                          child: CircularProgressIndicator(
                            value: left > 0 ? left / allowed : 1,
                            strokeWidth: 7,
                            backgroundColor: c.surface,
                            color: timerColour,
                          ),
                        ),
                        Text(
                          mmss(left),
                          style: mono(context, size: 15, weight: FontWeight.w800, color: timerColour),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                left < 0
                    ? 'Late by ${mmss(-left)}: keep going, every piece counts.'
                    : late
                    ? 'Hurry: ${left}s left.'
                    : '${widget.order['order_no']} · $picked of $total pieces',
                style: context.text.bodySmall?.copyWith(color: late ? c.danger : c.muted),
              ),
              // The rider is already at the store, waiting for this bag.
              if (widget.order['rider_at_store_at'] != null) ...[
                const SizedBox(height: 4),
                RiderHere(since: widget.order['rider_at_store_at']),
              ],
              if (widget.order['gift'] == true)
                Container(
                  margin: const EdgeInsets.only(top: 8),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(color: c.tint, borderRadius: BorderRadius.circular(14)),
                  child: Row(
                    children: [
                      Icon(Icons.card_giftcard_rounded, color: c.accent),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Gift: wrap it and add the note card.'
                          '${widget.order['gift_note'] is String ? ' Write: "${widget.order['gift_note']}"' : ' No note.'}',
                          style: context.text.titleSmall,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
            children: [
              if (waiting)
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(color: c.warn.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(20)),
                  child: Row(
                    children: [
                      Icon(Icons.hourglass_top_rounded, color: c.warn, size: 28),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'Everything else is picked. Waiting for the customer to answer about the substitute.',
                          style: context.text.titleSmall,
                        ),
                      ),
                    ],
                  ),
                )
              else if (cur != null) ...[
                // The product, big.
                Container(
                  decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(22)),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // The whole photo, inset in its own rounded box: a tall dress shouldn't lose its hem.
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                        child: SizedBox(
                          height: 300,
                          child: ProductSwatch(
                            hex: cur['colour_hex'] as String?,
                            category: cur['category'] as String?,
                            image: cur['image'] as String?,
                            radius: 18,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('${cur['title']}', style: context.text.titleLarge),
                                  const SizedBox(height: 2),
                                  Text('${cur['size']} · ${cur['colour']}', style: context.text.titleMedium?.copyWith(color: c.muted)),
                                  Text('${cur['brand'] ?? ''} · ${cur['sku_code']}', style: mono(context, size: 12, color: c.muted)),
                                  // The barcode number, to match by eye or type in when a label won't scan.
                                  if (cur['barcode'] != null)
                                    Container(
                                      margin: const EdgeInsets.only(top: 8),
                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                      decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(10)),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(Icons.barcode_reader, size: 18, color: c.muted),
                                          const SizedBox(width: 8),
                                          Text('EAN ', style: context.text.labelSmall),
                                          Text('${cur['barcode']}', style: mono(context, size: 16, weight: FontWeight.w800)),
                                        ],
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  '${_got[cur['sku_id']] ?? 0} / ${_need(cur)}',
                                  style: mono(context, size: 30, weight: FontWeight.w800),
                                ),
                                Text('pieces', style: context.text.labelSmall?.copyWith(color: c.muted)),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                ScanField(hint: 'Scan the barcode (EAN)', onScan: _scan),
                if (_flash != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Row(
                      children: [
                        Icon(_flashOk ? Icons.check_circle_rounded : Icons.error_rounded, color: _flashOk ? c.ok : c.danger, size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(_flash!, style: context.text.bodyMedium?.copyWith(color: _flashOk ? c.ok : c.danger)),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: () => _pna(cur),
                  style: OutlinedButton.styleFrom(foregroundColor: c.danger, minimumSize: const Size.fromHeight(48)),
                  icon: const Icon(Icons.search_off_rounded),
                  label: const Text('Not available (PNA)'),
                ),
              ] else
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: c.ok.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: c.ok.withValues(alpha: 0.5)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.shopping_bag_rounded, color: c.ok, size: 28),
                          const SizedBox(width: 10),
                          Text('Bag it and scan the bag', style: context.text.titleMedium),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text('Scanning the bag\'s ID packs the order. The rider picks up by this bag.', style: context.text.bodySmall),
                      const SizedBox(height: 12),
                      _packing ? const LinearProgressIndicator() : ScanField(hint: 'Scan the bag ID', onScan: _pack),
                    ],
                  ),
                ),
              const SizedBox(height: 22),
              const SectionLabel('This order'),
              const SizedBox(height: 8),
              for (final i in _items)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: i['sku_id'] == cur?['sku_id'] ? c.tint : c.surface,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 40,
                        height: 50,
                        child: ProductSwatch(
                          hex: i['colour_hex'] as String?,
                          image: i['image'] as String?,
                          radius: 10,
                          fit: BoxFit.contain,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${i['title']}', style: context.text.titleSmall, overflow: TextOverflow.ellipsis),
                            Text(
                              _waitingFor(i) != null
                                  ? 'Waiting for the customer: ${asJson(_waitingFor(i)!['to'])['title']}?'
                                  : '${i['bin_code'] ?? 'No shelf'} · ${i['size']} · ${i['colour']}',
                              style: context.text.bodySmall?.copyWith(color: _waitingFor(i) != null ? c.warn : c.muted),
                            ),
                          ],
                        ),
                      ),
                      if (_waitingFor(i) case final x?)
                        Countdown(
                          seconds: ((x['expires_in'] as num?) ?? 0).toInt(),
                          onEnd: _subStatus,
                          style: mono(context, weight: FontWeight.w800, color: c.warn),
                        )
                      else if (_done(i))
                        Icon(Icons.check_circle_rounded, color: c.ok)
                      else
                        Text('${_got[i['sku_id']] ?? 0}/${_need(i)}', style: mono(context, weight: FontWeight.w800)),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Substitutes for an item, best first: the same product in another size or colour, then the same brand, then the
/// same kind of piece. Tap one to ask the customer.
class _SubstituteSheet extends StatelessWidget {
  const _SubstituteSheet({required this.item, required this.options, required this.prepaid});
  final Json item;
  final List<Json> options;
  final bool prepaid;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.8,
      maxChildSize: 0.95,
      builder: (context, scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        children: [
          Text('Suggest a substitute', style: context.text.titleLarge),
          const SizedBox(height: 4),
          Text(
            'Instead of ${item['title']} (${item['size']}, ${item['colour']}). The customer has a few minutes to say yes or no.'
            '${prepaid ? ' This order is paid, so only the same price or less.' : ''}',
            style: context.text.bodyMedium?.copyWith(color: c.muted),
          ),
          const SizedBox(height: 12),
          for (final o in options)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () => Navigator.pop(context, o),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 56,
                        height: 70,
                        child: ProductSwatch(
                          hex: o['colour_hex'] as String?,
                          image: o['image'] as String?,
                          radius: 10,
                          fit: BoxFit.contain,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${o['title']}', style: context.text.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                            Text('${o['size']} · ${o['colour']}', style: context.text.bodySmall?.copyWith(color: c.muted)),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: [
                                StatusPill(switch (o['match']) {
                                  'same_product' => 'Same product',
                                  'same_brand' => 'Same brand',
                                  _ => 'Same category',
                                }, color: o['match'] == 'same_product' ? c.ok : c.accent),
                                StatusPill(_priceChange((o['price_change'] as num?) ?? 0), color: c.ink),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${o['shelf'] ?? 'No shelf'}',
                        style: mono(context, size: 15, weight: FontWeight.w800, color: c.accent),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

String _priceChange(num paise) => paise == 0 ? 'Same price' : (paise > 0 ? '+${rupees(paise)}' : '−${rupees(-paise)}');
