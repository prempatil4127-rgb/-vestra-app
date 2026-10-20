import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:vestra_core/vestra_core.dart';

import 'main.dart';
import 'package:vestra_scan/vestra_scan.dart';

class StoreHome extends StatefulWidget {
  const StoreHome({super.key, required this.me});
  final Json me;

  @override
  State<StoreHome> createState() => _StoreHomeState();
}

class _StoreHomeState extends State<StoreHome> {
  int _tab = 0;

  bool get _manager => widget.me['role'] == 'store_manager';

  @override
  Widget build(BuildContext context) {
    final store = asJson(widget.me['store'] ?? {});
    return Scaffold(
      appBar: AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(store['name'] as String? ?? 'Store', style: context.text.titleLarge),
          Text('${store['code'] ?? ''} · ${widget.me['full_name'] ?? ''}', style: context.text.bodySmall),
        ]),
        actions: [IconButton(tooltip: 'Sign out', icon: const Icon(Icons.logout_rounded), onPressed: () => confirmSignOut(context))],
      ),
      body: IndexedStack(index: _tab, children: [
        const _Queue(),
        const _Shipments(),
        const _Returns(),
        _Stock(manager: _manager),
        const _Cash(),
      ]),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.receipt_long_outlined), selectedIcon: Icon(Icons.receipt_long), label: 'Orders'),
          NavigationDestination(icon: Icon(Icons.local_shipping_outlined), selectedIcon: Icon(Icons.local_shipping), label: 'Receive'),
          NavigationDestination(icon: Icon(Icons.assignment_return_outlined), selectedIcon: Icon(Icons.assignment_return), label: 'Returns'),
          NavigationDestination(icon: Icon(Icons.inventory_2_outlined), selectedIcon: Icon(Icons.inventory_2), label: 'Stock'),
          NavigationDestination(icon: Icon(Icons.payments_outlined), selectedIcon: Icon(Icons.payments), label: 'Cash'),
        ],
      ),
    );
  }
}

// Orders ---------------------------------------------------------------------

Future<List<Json>> _queue() async => asList(await api('store_queue'));

class _Queue extends StatelessWidget {
  const _Queue();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 4),
        load: _queue,
        builder: (context, orders, reload) {
          if (orders.isEmpty) {
            return const MessagePanel(
              icon: Icons.check_circle_outline_rounded,
              title: 'All caught up',
              body: 'New orders appear here the moment they\'re confirmed. Target: packed within 2 minutes.',
            );
          }
          List<Json> by(String s) => orders.where((o) => o['status'] == s).toList();
          return RefreshIndicator(
            onRefresh: reload,
            child: ListView(padding: const EdgeInsets.all(16), children: [
              for (final (status, label) in [('confirmed', 'New'), ('picking', 'Picking'), ('packed', 'Packed · waiting for pickup')])
                if (by(status).isNotEmpty) ...[
                  SectionLabel('$label (${by(status).length})'),
                  const SizedBox(height: 8),
                  for (final o in by(status)) _OrderCard(order: o, reload: reload),
                  const SizedBox(height: 12),
                ],
            ]),
          );
        },
      );
}

class _OrderCard extends StatelessWidget {
  const _OrderCard({required this.order, required this.reload});
  final Json order;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final o = order;
    final c = context.colors;
    final items = asList(o['items']);
    final pieces = items.fold<num>(0, (s, i) => s + (i['qty'] as num));
    final rider = o['rider'] == null ? null : asJson(o['rider']);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () async {
          await Navigator.push(context, MaterialPageRoute(builder: (_) => PickScreen(orderId: o['id'] as String)));
          await reload();
        },
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(o['order_no'] as String, style: mono(context, size: 17, weight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text('$pieces piece${pieces == 1 ? '' : 's'}'
                    '${rider == null ? ' · finding rider' : ' · ${rider['name']} ${rider['status'] == 'offered' ? '(asked)' : ''}'}',
                    style: context.text.bodySmall),
                const SizedBox(height: 6),
                Wrap(spacing: 6, children: [
                  if (o['delivery_mode'] == 'drone') StatusPill('Drone', color: c.drone),
                  if (o['try_at_door'] == true) StatusPill('Try-on bag', color: c.accent),
                ]),
              ]),
            ),
            _Age(since: o['confirmed_at'] ?? o['placed_at']),
          ]),
        ),
      ),
    );
  }
}

/// Time since the order was confirmed. Amber after 90 seconds, red after the 2-minute target.
class _Age extends StatefulWidget {
  const _Age({required this.since});
  final dynamic since;

  @override
  State<_Age> createState() => _AgeState();
}

class _AgeState extends State<_Age> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = DateTime.now().difference(parseTime(widget.since) ?? DateTime.now()).inSeconds.clamp(0, 5999);
    final color = s > 120 ? c.danger : (s > 90 ? c.warn : c.ok);
    return Text('${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}', style: mono(context, size: 20, weight: FontWeight.w700, color: color));
  }
}

class PickScreen extends StatefulWidget {
  const PickScreen({super.key, required this.orderId});
  final String orderId;

  @override
  State<PickScreen> createState() => _PickScreenState();
}

class _PickScreenState extends State<PickScreen> {
  final List<String> _scanned = [];
  String? _message;
  bool _messageIsError = false;

  void _say(String message, {required bool error}) {
    _message = message;
    _messageIsError = error;
  }

  int _count(Json item) => _scanned
      .where((c) => c.toUpperCase() == (item['barcode'] as String?)?.toUpperCase() || c.toUpperCase() == (item['sku_code'] as String).toUpperCase())
      .length;

  void _scan(List<Json> items, String code) {
    final item = items.where((i) =>
        code.toUpperCase() == (i['barcode'] as String?)?.toUpperCase() || code.toUpperCase() == (i['sku_code'] as String).toUpperCase());
    setState(() {
      if (item.isEmpty) {
        _say('$code isn\'t in this order. Put it back.', error: true);
        HapticFeedback.vibrate();
      } else if (_count(item.first) >= (item.first['qty'] as num)) {
        _say('Already have all ${item.first['qty']} of ${item.first['title']} (${item.first['size']}).', error: true);
        HapticFeedback.vibrate();
      } else {
        _scanned.add(code);
        _say('${item.first['title']} · ${item.first['size']} · ${item.first['colour']}', error: false);
        HapticFeedback.selectionClick();
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Pick and pack')),
        body: Live<List<Json>>(
          every: const Duration(seconds: 5),
          load: _queue,
          builder: (context, orders, reload) {
            final o = orders.where((x) => x['id'] == widget.orderId).firstOrNull;
            if (o == null) {
              return MessagePanel(
                icon: Icons.check_circle_outline_rounded,
                title: 'This order has left the store',
                action: 'Back to orders',
                onAction: () => Navigator.pop(context),
              );
            }
            final items = asList(o['items']);
            final status = o['status'] as String;
            final c = context.colors;
            final total = items.fold<num>(0, (s, i) => s + (i['qty'] as num));
            final done = _scanned.length == total;
            return ListView(padding: const EdgeInsets.all(16), children: [
              Row(children: [
                Text(o['order_no'] as String, style: mono(context, size: 22, weight: FontWeight.w700)),
                const Spacer(),
                _Age(since: o['confirmed_at'] ?? o['placed_at']),
              ]),
              const SizedBox(height: 12),
              if (status == 'confirmed')
                BusyButton(
                  onPressed: () async {
                    await api('store_start_picking', {'p_order': o['id']});
                    await reload();
                  },
                  child: const Text('Start picking'),
                ),
              if (status == 'picking') ...[
                ScanField(hint: 'Scan each piece', onScan: (code) => _scan(items, code)),
                if (_message != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_message!, style: context.text.bodyMedium?.copyWith(color: _messageIsError ? c.danger : c.ok, fontWeight: FontWeight.w700)),
                  ),
                const SizedBox(height: 8),
                LinearProgressIndicator(value: total == 0 ? 0 : _scanned.length / total, minHeight: 6, borderRadius: BorderRadius.circular(6)),
                const SizedBox(height: 4),
                Text('${_scanned.length} of $total scanned', style: context.text.bodySmall),
              ],
              if (status == 'packed') _Label(order: o, reload: reload),
              const SizedBox(height: 16),
              for (final i in items)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
                  child: Row(children: [
                    Container(
                      width: 62,
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      decoration: BoxDecoration(color: c.ink, borderRadius: BorderRadius.circular(8)),
                      child: Text(i['bin_code'] as String? ?? '—', textAlign: TextAlign.center, style: mono(context, color: c.bg, weight: FontWeight.w700)),
                    ),
                    const SizedBox(width: 12),
                    SizedBox(width: 36, height: 44, child: ProductSwatch(hex: i['colour_hex'] as String?, category: i['category'] as String?, image: i['image'] as String?, radius: 6)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(i['title'] as String, style: context.text.titleSmall),
                        Text('${i['size'] == 'Free' ? '' : 'Size ${i['size']} · '}${i['colour']} · ${i['sku_code']}', style: context.text.bodySmall),
                      ]),
                    ),
                    if (status == 'picking')
                      Text('${_count(i)}/${i['qty']}',
                          style: mono(context, size: 16, weight: FontWeight.w700, color: _count(i) == i['qty'] ? c.ok : c.ink))
                    else
                      Text('×${i['qty']}', style: mono(context, size: 16, weight: FontWeight.w700)),
                  ]),
                ),
              if (status == 'picking') ...[
                const SizedBox(height: 8),
                BusyButton(
                  onPressed: done
                      ? () async {
                          await api('store_mark_packed', {'p_order': o['id'], 'p_scanned': _scanned});
                          await reload();
                        }
                      : null,
                  child: Text(done ? 'Mark packed' : 'Scan every piece to pack'),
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
  const _Label({required this.order, required this.reload});
  final Json order;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final o = order;
    final drone = o['delivery_mode'] == 'drone';
    final rider = o['rider'] == null ? null : asJson(o['rider']);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
        child: Row(children: [
          QrImageView(data: o['order_no'] as String, size: 120, backgroundColor: Colors.white),
          const SizedBox(width: 16),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('VESTRA', style: TextStyle(color: Colors.black54, fontWeight: FontWeight.w800, letterSpacing: 2)),
              Text(o['order_no'] as String, style: mono(context, size: 22, weight: FontWeight.w700, color: Colors.black)),
              Text(drone ? 'DRONE' : (o['try_at_door'] == true ? 'TRY-ON · return bag inside' : 'RIDER'),
                  style: const TextStyle(color: Colors.black87, fontWeight: FontWeight.w700)),
            ]),
          ),
        ]),
      ),
      const SizedBox(height: 10),
      Text(
        drone
            ? 'Stick the label on the bag and load it into the drone pod.'
            : rider == null
                ? 'Stick the label on the bag. Finding a rider…'
                : 'Stick the label on the bag. ${rider['name']} scans it at the counter.',
        style: context.text.bodyMedium,
      ),
      if (drone) ...[
        const SizedBox(height: 12),
        BusyButton(
          onPressed: () async {
            await api('store_load_drone', {'p_order': o['id']});
            await reload();
          },
          child: const Text('Drone loaded · launch'),
        ),
      ],
    ]);
  }
}

// Receiving ------------------------------------------------------------------

class _Shipments extends StatelessWidget {
  const _Shipments();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 30),
        load: () async => asList(await api('store_pending_shipments')),
        builder: (context, shipments, reload) => shipments.isEmpty
            ? const MessagePanel(icon: Icons.local_shipping_outlined, title: 'No shipments due', body: 'Brands\' shipments show here when they\'re sent.')
            : ListView(padding: const EdgeInsets.all(16), children: [
                for (final s in shipments)
                  Card(
                    margin: const EdgeInsets.only(bottom: 10),
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                      title: Text(s['brand'] as String, style: context.text.titleSmall),
                      subtitle: Text('${asList(s['items']).fold<num>(0, (n, i) => n + (i['qty_expected'] as num))} pieces · '
                          '${s['expected_at'] == null ? 'arriving soon' : 'expected ${s['expected_at']}'}'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () async {
                        await Navigator.push(context, MaterialPageRoute(builder: (_) => ReceiveScreen(shipment: s)));
                        await reload();
                      },
                    ),
                  ),
              ]),
      );
}

class ReceiveScreen extends StatefulWidget {
  const ReceiveScreen({super.key, required this.shipment});
  final Json shipment;

  @override
  State<ReceiveScreen> createState() => _ReceiveScreenState();
}

class _ReceiveScreenState extends State<ReceiveScreen> {
  late final _items = asList(widget.shipment['items']);
  late final Map<String, int> _got = {for (final i in _items) i['sku_id'] as String: 0};
  final Map<String, int> _damaged = {};
  String? _message;

  void _scan(String code) {
    final hit = _items.where((i) => code.toUpperCase() == (i['barcode'] as String?)?.toUpperCase() || code.toUpperCase() == (i['sku_code'] as String).toUpperCase());
    setState(() {
      if (hit.isEmpty) {
        _message = '$code isn\'t on this shipment. Keep it aside and tell the brand.';
      } else {
        final id = hit.first['sku_id'] as String;
        _got[id] = _got[id]! + 1;
        _message = '${hit.first['title']} · ${hit.first['size']} (${_got[id]}/${hit.first['qty_expected']})';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: Text('Receive · ${widget.shipment['brand']}')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        ScanField(hint: 'Scan each piece as you unpack', onScan: _scan),
        if (_message != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_message!, style: context.text.bodyMedium)),
        const SizedBox(height: 12),
        for (final i in _items)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${i['title']} · ${i['size']} · ${i['colour']}', style: context.text.titleSmall),
              Text('${i['sku_code']} · expected ${i['qty_expected']}', style: context.text.bodySmall),
              Row(children: [
                Text('Received', style: context.text.bodySmall),
                IconButton(icon: const Icon(Icons.remove_rounded), onPressed: () => setState(() => _got[i['sku_id'] as String] = (_got[i['sku_id']]! - 1).clamp(0, 999))),
                Text('${_got[i['sku_id']]}', style: mono(context, weight: FontWeight.w700, color: _got[i['sku_id']] == i['qty_expected'] ? c.ok : c.ink)),
                IconButton(icon: const Icon(Icons.add_rounded), onPressed: () => setState(() => _got[i['sku_id'] as String] = _got[i['sku_id']]! + 1)),
                const Spacer(),
                Text('Damaged', style: context.text.bodySmall),
                IconButton(icon: const Icon(Icons.remove_rounded), onPressed: () => setState(() => _damaged[i['sku_id'] as String] = ((_damaged[i['sku_id']] ?? 0) - 1).clamp(0, 999))),
                Text('${_damaged[i['sku_id']] ?? 0}', style: mono(context, weight: FontWeight.w700, color: (_damaged[i['sku_id']] ?? 0) > 0 ? c.danger : c.ink)),
                IconButton(icon: const Icon(Icons.add_rounded), onPressed: () => setState(() => _damaged[i['sku_id'] as String] = (_damaged[i['sku_id']] ?? 0) + 1)),
              ]),
            ]),
          ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => setState(() {
            for (final i in _items) {
              _got[i['sku_id'] as String] = (i['qty_expected'] as num).toInt();
            }
          }),
          child: const Text('Everything arrived as expected'),
        ),
        BusyButton(
          onPressed: () async {
            final r = asJson(await api('store_receive_shipment', {
              'p_shipment': widget.shipment['id'],
              'p_items': [for (final i in _items) {'sku_id': i['sku_id'], 'received': _got[i['sku_id']], 'damaged': _damaged[i['sku_id']] ?? 0}],
            }));
            if (!context.mounted) return;
            showNote(context, '${r['received']} pieces added to stock.');
            Navigator.pop(context);
          },
          child: const Text('Add to stock'),
        ),
      ]),
    );
  }
}

// Returns --------------------------------------------------------------------

const _grades = {'resell': 'Resell', 'refresh': 'Steam & resell', 'back_to_brand': 'Back to brand', 'write_off': 'Write off'};

class _Returns extends StatelessWidget {
  const _Returns();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 15),
        load: () async => asList(await api('store_pending_returns')),
        builder: (context, returns, reload) => returns.isEmpty
            ? const MessagePanel(icon: Icons.assignment_return_outlined, title: 'No returns waiting', body: 'Returned pieces from riders show here to check and restock.')
            : ListView(padding: const EdgeInsets.all(16), children: [
                for (final r in returns) _ReturnCard(ret: r, reload: reload),
              ]),
      );
}

class _ReturnCard extends StatefulWidget {
  const _ReturnCard({required this.ret, required this.reload});
  final Json ret;
  final Future<void> Function() reload;

  @override
  State<_ReturnCard> createState() => _ReturnCardState();
}

class _ReturnCardState extends State<_ReturnCard> {
  final Map<String, String> _grade = {};

  @override
  Widget build(BuildContext context) {
    final r = widget.ret;
    final items = asList(r['items']);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Text(r['order_no'] as String, style: mono(context, size: 16, weight: FontWeight.w700)),
            const SizedBox(width: 8),
            StatusPill(r['kind'] == 'at_door' ? 'From try-on' : 'Customer return', color: context.colors.accent),
          ]),
          Text(r['reason'] as String, style: context.text.bodySmall),
          for (final i in items) ...[
            const SizedBox(height: 10),
            Text('${i['title']} · ${i['size']} · ${i['colour']} × ${i['qty']}', style: context.text.titleSmall),
            const SizedBox(height: 6),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final g in _grades.entries)
                ChoiceChip(label: Text(g.value), selected: _grade[i['id']] == g.key, onSelected: (_) => setState(() => _grade[i['id'] as String] = g.key)),
            ]),
          ],
          const SizedBox(height: 12),
          BusyButton(
            onPressed: _grade.length < items.length
                ? null
                : () async {
                    final res = asJson(await api('store_receive_return', {
                      'p_return': r['id'],
                      'p_grades': [for (final e in _grade.entries) {'return_item_id': e.key, 'grade': e.value}],
                    }));
                    if (context.mounted && r['kind'] == 'after_delivery') showNote(context, 'Refund of ${rupees(res['refund'] as num)} started.');
                    await widget.reload();
                  },
            child: Text(_grade.length < items.length ? 'Grade every piece' : 'Done'),
          ),
        ]),
      ),
    );
  }
}

// Stock ----------------------------------------------------------------------

class _Stock extends StatefulWidget {
  const _Stock({required this.manager});
  final bool manager;

  @override
  State<_Stock> createState() => _StockState();
}

class _StockState extends State<_Stock> {
  Json? _sku;

  Future<void> _lookup(String code) async {
    final sku = await attempt(context, () async => asJson(await api('store_lookup', {'p_code': code})));
    if (mounted) setState(() => _sku = sku);
  }

  Future<String?> _ask(String title, String hint, {bool number = false}) {
    final text = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: text,
          autofocus: true,
          keyboardType: number ? TextInputType.number : TextInputType.text,
          decoration: InputDecoration(hintText: hint),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(64, 44)), onPressed: () => Navigator.pop(context, text.text), child: const Text('Save')),
        ],
      ),
    ).whenComplete(text.dispose);
  }

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 20),
        load: () async => asJson(await api('store_dashboard')),
        builder: (context, d, reload) {
          final c = context.colors;
          final q = asJson(d['queue']);
          final today = asJson(d['today']);
          final sku = _sku;
          return ListView(padding: const EdgeInsets.all(16), children: [
            Wrap(spacing: 10, runSpacing: 10, children: [
              StatTile('Orders today', '${today['orders']}'),
              StatTile('Delivered', '${today['delivered']}'),
              StatTile('In queue', '${(q['confirmed'] as num) + (q['picking'] as num)}'),
              StatTile('Avg pack time', d['avg_pack_seconds'] == null ? '—' : '${((d['avg_pack_seconds'] as num) / 60).toStringAsFixed(1)} min'),
              StatTile('Riders online', '${d['riders_online']}'),
            ]),
            const SizedBox(height: 20),
            const SectionLabel('Look up a product'),
            const SizedBox(height: 8),
            ScanField(hint: 'Scan a barcode or type a SKU code', onScan: _lookup),
            if (sku != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${sku['title']} · ${sku['size']} · ${sku['colour']}', style: context.text.titleSmall),
                  Text('${sku['brand']} · ${sku['sku_code']}', style: context.text.bodySmall),
                  const SizedBox(height: 8),
                  Text('On shelf ${sku['on_hand']} · held for orders ${sku['reserved']} · shelf ${sku['bin_code'] ?? 'not set'}', style: mono(context)),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, children: [
                    OutlinedButton(
                      onPressed: () async {
                        final bin = await _ask('Shelf code', 'A-01-3');
                        if (bin == null || bin.trim().isEmpty || !context.mounted) return;
                        await attempt(context, () => api('store_set_bin', {'p_sku': sku['sku_id'], 'p_bin': bin}));
                        await _lookup(sku['sku_code'] as String);
                      },
                      child: const Text('Set shelf'),
                    ),
                    if (widget.manager)
                      OutlinedButton(
                        onPressed: () async {
                          final n = int.tryParse(await _ask('How many did you count?', '0', number: true) ?? '');
                          if (n == null || !context.mounted) return;
                          await attempt(context, () => api('store_count', {'p_sku': sku['sku_id'], 'p_counted': n}));
                          await _lookup(sku['sku_code'] as String);
                        },
                        child: const Text('Record count'),
                      ),
                  ]),
                ]),
              ),
            ],
            const SizedBox(height: 20),
            SectionLabel('Running low (${asList(d['low_stock']).length})'),
            const SizedBox(height: 6),
            for (final l in asList(d['low_stock']))
              ListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text('${l['title']} · ${l['size']} · ${l['colour']}'),
                trailing: Text('${l['available']} left', style: mono(context, color: (l['available'] as num) <= 0 ? c.danger : c.warn)),
              ),
          ]);
        },
      );
}

// Rider cash -------------------------------------------------------------------

/// Riders of this store holding cash from pay-at-door orders. Count what they hand in, then record it here.
class _Cash extends StatelessWidget {
  const _Cash();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 10),
        load: () async => asList(await api('store_rider_cash')),
        builder: (context, riders, reload) => riders.isEmpty
            ? const MessagePanel(
                icon: Icons.payments_outlined,
                title: 'No rider cash to collect',
                body: 'Riders holding cash from pay-at-door orders show here. Count what they hand in, then record it.',
              )
            : ListView(padding: const EdgeInsets.all(16), children: [
                for (final r in riders)
                  Card(
                    margin: const EdgeInsets.only(bottom: 10),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Row(children: [
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Flexible(child: Text(r['name'] as String, style: context.text.titleMedium)),
                              if (r['blocked'] == true) ...[
                                const SizedBox(width: 8),
                                StatusPill('Over limit', color: context.colors.danger),
                              ],
                            ]),
                            Text('Phone ending ${r['phone_last4']} · limit ${rupees(r['limit'] as num)}', style: context.text.bodySmall),
                            const SizedBox(height: 4),
                            Text(rupees(r['held'] as num), style: mono(context, size: 22, weight: FontWeight.w800)),
                          ]),
                        ),
                        FilledButton(
                          style: FilledButton.styleFrom(minimumSize: const Size(110, 48)),
                          onPressed: () => _take(context, r, reload),
                          child: const Text('Take cash'),
                        ),
                      ]),
                    ),
                  ),
              ]),
      );

  static Future<void> _take(BuildContext context, Json r, Future<void> Function() reload) async {
    final held = r['held'] as num;
    final text = TextEditingController(text: (held / 100).toStringAsFixed(held % 100 == 0 ? 0 : 2));
    final rupeesIn = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Cash from ${r['name']}'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('They hold ${rupees(held)}. Count the notes, then enter what you received.'),
          const SizedBox(height: 12),
          TextField(
            controller: text,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(prefixText: '₹ ', labelText: 'Amount received'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, text.text), child: const Text('Record')),
        ],
      ),
    ).whenComplete(text.dispose);
    final amount = double.tryParse(rupeesIn?.trim() ?? '');
    if (amount == null || !context.mounted) return;
    final left = await attempt(context, () async => asJson(await api('store_take_cash', {
          'p_rider': r['user_id'],
          'p_amount': (amount * 100).round(),
        })));
    if (left != null && context.mounted) showNote(context, 'Recorded. ${r['name']} now holds ${rupees(left['held'] as num)}.');
    await reload();
  }
}
