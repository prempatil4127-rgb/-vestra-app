import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

// The picker's side: clock in, the orders given to you, pick with a list in shelf order, scan, pack and label.

String mins(num? seconds) {
  if (seconds == null) return '—';
  final s = seconds.round();
  return s < 60 ? '${s}s' : s < 3600 ? '${s ~/ 60} min' : '${s ~/ 3600} h ${(s % 3600) ~/ 60} min';
}

String since(dynamic at) => parseTime(at) == null ? '—' : mins(DateTime.now().difference(parseTime(at)!).inSeconds);

class MyPicksPage extends StatelessWidget {
  const MyPicksPage({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
        // Refreshing also tells the server you're here: stop for 3 minutes and new orders go to someone else.
        every: const Duration(seconds: 5),
        load: () async => asJson(await api('picker_jobs')),
        builder: (context, j, reload) {
          final c = context.colors;
          final shift = j['shift'] == null ? null : asJson(j['shift']);
          final onBreak = shift?['on_break'] == true;
          final orders = [for (final o in asList(j['orders'])) asJson(o)];
          final today = asJson(j['today'] ?? {});
          Future<void> act(String action) async {
            await attempt(context, () => api('picker_clock', {'p_action': action}));
            await reload();
          }

          return PageFrame(
            title: 'My picks',
            subtitle: shift == null
                ? 'Clock in to start getting orders.'
                : onBreak
                    ? 'On a break since ${clock(shift['break_since'])}. No orders come to you.'
                    : 'On shift since ${clock(shift['started_at'])} · up to ${j['max_orders']} orders at a time.',
            children: [
              Wrap(spacing: 10, runSpacing: 10, children: [
                if (shift == null)
                  FilledButton.icon(
                    onPressed: () => act('in'),
                    icon: const Icon(Icons.login_rounded),
                    label: const Text('Clock in'),
                  )
                else if (onBreak)
                  FilledButton.icon(
                    onPressed: () => act('back'),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: const Text('Back to work'),
                  )
                else ...[
                  OutlinedButton.icon(
                    onPressed: () => act('break'),
                    icon: const Icon(Icons.free_breakfast_outlined),
                    label: const Text('Take a break'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () async {
                      if (await confirm(context, 'Clock out?', 'Orders you haven\'t started go to other pickers.',
                          yes: 'Clock out')) {
                        await act('out');
                      }
                    },
                    icon: const Icon(Icons.logout_rounded),
                    label: const Text('Clock out'),
                  ),
                ],
              ]),
              const SizedBox(height: 14),
              Wrap(spacing: 10, runSpacing: 10, children: [
                StatTile('Packed today', '${today['packed'] ?? 0}'),
                StatTile('Avg pick time', mins(today['avg_pick_s'] as num?)),
              ]),
              const SizedBox(height: 18),
              const SectionLabel('Your orders'),
              const SizedBox(height: 8),
              if (orders.isEmpty)
                MessagePanel(
                  icon: shift == null ? Icons.schedule_rounded : Icons.inbox_outlined,
                  title: shift == null ? 'You\'re clocked out' : onBreak ? 'Enjoy your break' : 'Waiting for orders',
                  body: shift == null
                      ? 'Clock in when you start your shift.'
                      : onBreak
                          ? 'Tap Back to work when you\'re ready.'
                          : 'New orders show up here by themselves.',
                ),
              for (final o in orders)
                Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                    leading: Icon(o['status'] == 'picking' ? Icons.qr_code_scanner_rounded : Icons.shopping_basket_outlined,
                        color: c.accent),
                    title: Text(o['order_no'] as String, style: mono(context, size: 16, weight: FontWeight.w700)),
                    subtitle: Text(
                      '${o['status'] == 'picking' ? 'Picking' : 'Not started'} · '
                      '${asList(o['items']).fold<num>(0, (s, i) => s + (i['qty'] as num))} pieces · '
                      'yours for ${since(o['assigned_at'])}'
                      '${o['try_at_door'] == true ? ' · try-on' : ''}${o['delivery_mode'] == 'drone' ? ' · drone' : ''}',
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () async {
                      await Navigator.push(context, MaterialPageRoute(builder: (_) => PickScreen(orderId: o['id'] as String)));
                      await reload();
                    },
                  ),
                ),
            ],
          );
        },
      );
}

/// One order: start, scan each piece (shelf order), pack, then the bag label.
class PickScreen extends StatefulWidget {
  const PickScreen({super.key, required this.orderId});
  final String orderId;

  @override
  State<PickScreen> createState() => _PickScreenState();
}

class _PickScreenState extends State<PickScreen> {
  final List<String> _scanned = [];
  String? _message;
  bool _error = false;
  Json? _packed; // after packing the order leaves "my orders": its label is shown from here

  bool _matches(Json i, String code) =>
      code.toUpperCase() == (i['barcode'] as String?)?.toUpperCase() || code.toUpperCase() == (i['sku_code'] as String).toUpperCase();

  int _count(Json i) => _scanned.where((code) => _matches(i, code)).length;

  void _scan(List<Json> items, String code) {
    final hit = items.where((i) => _matches(i, code)).firstOrNull;
    setState(() {
      if (hit == null) {
        _message = '$code isn\'t in this order. Put it back.';
        _error = true;
        HapticFeedback.vibrate();
      } else if (_count(hit) >= (hit['qty'] as num)) {
        _message = 'You already have all ${hit['qty']} of ${hit['title']}.';
        _error = true;
        HapticFeedback.vibrate();
      } else {
        _scanned.add(code);
        _message = '${hit['title']} · ${hit['size']} · ${hit['colour']}';
        _error = false;
        HapticFeedback.selectionClick();
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Pick and pack')),
        body: _packed != null
            ? _Label(packed: _packed!, onNext: () => Navigator.pop(context))
            : Live<Json>(
                every: const Duration(seconds: 5),
                load: () async => asJson(await api('picker_jobs')),
                builder: (context, j, reload) {
                  final c = context.colors;
                  final o = asList(j['orders']).map(asJson).where((x) => x['id'] == widget.orderId).firstOrNull;
                  if (o == null) {
                    return MessagePanel(
                      icon: Icons.swap_horiz_rounded,
                      title: 'This order isn\'t yours any more',
                      body: 'Your manager moved it, or it was cancelled.',
                      action: 'Back to my picks',
                      onAction: () => Navigator.pop(context),
                    );
                  }
                  final items = [for (final i in asList(o['items'])) asJson(i)];
                  final total = items.fold<num>(0, (s, i) => s + (i['qty'] as num));
                  final picking = o['status'] == 'picking';
                  final done = _scanned.length == total;
                  return ListView(padding: const EdgeInsets.all(16), children: [
                    Row(children: [
                      Text(o['order_no'] as String, style: mono(context, size: 22, weight: FontWeight.w800)),
                      const SizedBox(width: 10),
                      if (o['try_at_door'] == true) StatusPill('Try-on', color: c.accent),
                      if (o['delivery_mode'] == 'drone') StatusPill('Drone', color: c.drone),
                      const Spacer(),
                      Text('$total pieces', style: context.text.bodySmall),
                    ]),
                    const SizedBox(height: 12),
                    if (!picking)
                      BusyButton(
                        onPressed: () async {
                          await api('picker_start', {'p_order': o['id']});
                          await reload();
                        },
                        child: const Text('Start picking'),
                      )
                    else ...[
                      ScanField(hint: 'Scan each piece', onScan: (code) => _scan(items, code)),
                      if (_message != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(_message!,
                              style: context.text.bodyMedium?.copyWith(color: _error ? c.danger : c.ok, fontWeight: FontWeight.w700)),
                        ),
                      const SizedBox(height: 8),
                      LinearProgressIndicator(
                          value: total == 0 ? 0 : _scanned.length / total, minHeight: 6, borderRadius: BorderRadius.circular(6)),
                      const SizedBox(height: 4),
                      Text('${_scanned.length} of $total scanned', style: context.text.bodySmall),
                    ],
                    const SizedBox(height: 14),
                    const SectionLabel('Pick list, in shelf order'),
                    const SizedBox(height: 6),
                    for (final i in items)
                      Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: picking && _count(i) == i['qty'] ? c.ok : Colors.transparent),
                        ),
                        child: Row(children: [
                          Container(
                            width: 64,
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            decoration: BoxDecoration(color: c.ink, borderRadius: BorderRadius.circular(8)),
                            child: Text(i['bin_code'] as String? ?? 'No shelf',
                                textAlign: TextAlign.center, style: mono(context, size: 12, color: c.bg, weight: FontWeight.w700)),
                          ),
                          const SizedBox(width: 12),
                          SizedBox(width: 40, height: 50, child: ProductSwatch(hex: i['colour_hex'] as String?, category: i['category'] as String?, image: i['image'] as String?, radius: 6)),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(i['title'] as String, style: context.text.titleSmall),
                              Text('${i['size'] == 'Free' ? '' : 'Size ${i['size']} · '}${i['colour']} · ${i['sku_code']}',
                                  style: context.text.bodySmall),
                            ]),
                          ),
                          Text(picking ? '${_count(i)}/${i['qty']}' : '×${i['qty']}',
                              style: mono(context, size: 16, weight: FontWeight.w800,
                                  color: picking && _count(i) == i['qty'] ? c.ok : null)),
                          if (picking && i['bin_code'] != null && _count(i) < (i['qty'] as num))
                            IconButton(
                              tooltip: 'Not on this shelf',
                              icon: Icon(Icons.search_off_rounded, color: c.warn),
                              onPressed: () async {
                                await attempt(context, () => api('picker_not_on_shelf',
                                    {'p_order': o['id'], 'p_sku': i['sku_id'], 'p_shelf': i['bin_code']}));
                                await reload();
                              },
                            ),
                        ]),
                      ),
                    if (picking) ...[
                      const SizedBox(height: 8),
                      BusyButton(
                        onPressed: done
                            ? () async {
                                final r = asJson(await api('picker_pack', {'p_order': o['id'], 'p_scanned': _scanned}));
                                if (mounted) setState(() => _packed = r);
                              }
                            : null,
                        child: Text(done ? 'Packed · print the label' : 'Scan every piece to pack'),
                      ),
                      TextButton(
                        onPressed: () => setState(() {
                          _scanned.clear();
                          _message = null;
                        }),
                        child: const Text('Start scanning again'),
                      ),
                    ],
                  ]);
                },
              ),
      );
}

class _Label extends StatelessWidget {
  const _Label({required this.packed, required this.onNext});
  final Json packed;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final drone = packed['delivery_mode'] == 'drone';
    return ListView(padding: const EdgeInsets.all(16), children: [
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
        child: Row(children: [
          QrImageView(data: packed['order_no'] as String, size: 120, backgroundColor: Colors.white),
          const SizedBox(width: 16),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('VESTRA', style: TextStyle(color: Colors.black54, fontWeight: FontWeight.w800, letterSpacing: 2)),
              Text(packed['order_no'] as String, style: mono(context, size: 22, weight: FontWeight.w800, color: Colors.black)),
              Text(drone ? 'DRONE' : (packed['try_at_door'] == true ? 'TRY-ON · return bag inside' : 'RIDER'),
                  style: const TextStyle(color: Colors.black87, fontWeight: FontWeight.w700)),
            ]),
          ),
        ]),
      ),
      const SizedBox(height: 12),
      Text(
        drone
            ? 'Stick the label on the bag and hand it to the drone desk.'
            : 'Stick the label on the bag and put it on the handover rack. The rider scans it there.',
        style: context.text.bodyMedium,
      ),
      const SizedBox(height: 16),
      FilledButton.icon(onPressed: onNext, icon: const Icon(Icons.arrow_forward_rounded), label: const Text('Next order')),
    ]);
  }
}
