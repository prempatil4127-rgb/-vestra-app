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
    return Container(
      color: c.bg,
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          const Spacer(),
          AnimatedBuilder(
            animation: _pulse,
            builder: (context, child) => Container(
              width: 150,
              height: 150,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: c.accent.withValues(alpha: 0.16),
                boxShadow: [
                  BoxShadow(
                    color: c.accent.withValues(alpha: 0.55 * _pulse.value),
                    blurRadius: 30,
                    spreadRadius: 18 * _pulse.value,
                  ),
                ],
              ),
              child: child,
            ),
            child: Icon(Icons.notifications_active_rounded, size: 70, color: c.accent),
          ),
          const SizedBox(height: 28),
          Text(
            'NEW ORDER',
            style: context.text.labelLarge?.copyWith(color: c.accent, letterSpacing: 3, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 6),
          Text('${o['order_no']}', style: mono(context, size: 30, weight: FontWeight.w800)),
          const SizedBox(height: 8),
          Text(
            '${o['pieces']} piece${o['pieces'] == 1 ? '' : 's'} · ${items.length} item${items.length == 1 ? '' : 's'}'
            '${first?['bin_code'] != null ? ' · starts at ${first!['bin_code']}' : ''}',
            style: context.text.titleMedium?.copyWith(color: c.muted),
          ),
          const Spacer(),
          Text(
            left > 0 ? 'Start within ${left}s or it goes to someone else' : 'Passing it to someone else…',
            style: context.text.bodyMedium?.copyWith(color: left <= 10 ? c.danger : c.muted),
          ),
          const SizedBox(height: 14),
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

  List<Json> get _items => asList(widget.order['items']);
  int _need(Json i) => ((i['qty'] as num) - ((i['returned_qty'] as num?) ?? 0)).toInt();
  bool _done(Json i) => (_got[i['sku_id']] ?? 0) >= _need(i);
  Json? get _current => _items.where((i) => !_done(i)).firstOrNull;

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
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('No')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Yes, PNA')),
        ],
      ),
    );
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

  Future<void> _pack() async {
    setState(() => _packing = true);
    final r = await attempt(context, () async => asJson(await api('floor_pack', {'p_order': widget.order['id'], 'p_scanned': _scans})));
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
        content: Text(
          '${onTime ? 'On time' : 'Late'}: ${mmss((r['taken_s'] as num).toInt())} of ${mmss((r['allowed_s'] as num).toInt())}.\n'
          '${r['delivery_mode'] == 'drone' ? 'Take it to the drone pad.' : 'Put it on the counter for the rider.'}',
          textAlign: TextAlign.center,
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
    final allDone = cur == null;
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
                        gradient: LinearGradient(colors: allDone ? [c.ok, c.ok] : [c.accent, Color.lerp(c.accent, c.drone, 0.45)!]),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            allDone ? 'ALL PICKED' : 'GO TO SHELF',
                            style: context.text.labelMedium?.copyWith(color: c.onAccent, letterSpacing: 2, fontWeight: FontWeight.w800),
                          ),
                          Text(
                            allDone ? 'Pack the order' : '${cur['bin_code'] ?? 'No shelf set'}',
                            style: allDone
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
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
            children: [
              if (!allDone) ...[
                // The product, big.
                Container(
                  decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(22)),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        height: 250,
                        child: ProductSwatch(
                          hex: cur['colour_hex'] as String?,
                          category: cur['category'] as String?,
                          image: cur['image'] as String?,
                          radius: 0,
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
                SizedBox(
                  height: 64,
                  child: FilledButton.icon(
                    onPressed: _packing ? null : _pack,
                    icon: const Icon(Icons.inventory_2_rounded),
                    label: const Text('Pack and finish'),
                    style: FilledButton.styleFrom(
                      backgroundColor: c.ok,
                      foregroundColor: c.bg,
                      textStyle: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                    ),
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
                        child: ProductSwatch(hex: i['colour_hex'] as String?, image: i['image'] as String?, radius: 8),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${i['title']}', style: context.text.titleSmall, overflow: TextOverflow.ellipsis),
                            Text(
                              '${i['bin_code'] ?? 'No shelf'} · ${i['size']} · ${i['colour']}',
                              style: context.text.bodySmall?.copyWith(color: c.muted),
                            ),
                          ],
                        ),
                      ),
                      _done(i)
                          ? Icon(Icons.check_circle_rounded, color: c.ok)
                          : Text('${_got[i['sku_id']] ?? 0}/${_need(i)}', style: mono(context, weight: FontWeight.w800)),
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
