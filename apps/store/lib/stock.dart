import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

// Receiving, shelves and returns. Received and returned pieces land in RECEIVING; putting them away moves them onto a
// shelf. The server keeps every location adding up to the store's stock.
// Receiving and returns are copied from the partner app's store mode, which goes when Store Console replaces it.

String _what(Json i) => '${i['title']} · ${i['size'] == 'Free' ? '' : '${i['size']} · '}${i['colour']}';

/// Asks for a shelf and how many pieces: for put-away and moves. With [target] (the bin the planogram picked) it shows
/// that bin and asks the person to scan its label there.
Future<(String, int)?> _askShelf(BuildContext context, String title, {String shelf = '', required int max, String? target}) {
  final code = TextEditingController(text: shelf);
  final qty = TextEditingController(text: '$max');
  return showDialog<(String, int)>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 360,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (target != null) ...[
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: context.colors.accent.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(12)),
              child: Column(children: [
                Text('Put it on', style: context.text.bodySmall),
                const SizedBox(height: 4),
                Text(target, style: mono(context, size: 26, weight: FontWeight.w800, color: context.colors.accent)),
                const SizedBox(height: 4),
                Text('The planogram picked this bin. Go there and scan its label.', textAlign: TextAlign.center,
                    style: context.text.bodySmall),
              ]),
            ),
            const SizedBox(height: 12),
          ],
          TextField(
            controller: code,
            autofocus: shelf.isEmpty,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(labelText: target == null ? 'Shelf' : 'Bin label', hintText: target == null ? 'Scan or type, like A-03-2' : 'Scan $target'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: qty,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: 'Pieces (up to $max)'),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: () {
            final n = int.tryParse(qty.text.trim());
            if (code.text.trim().isEmpty || n == null || n <= 0 || n > max) return;
            Navigator.pop(context, (code.text.trim().toUpperCase(), n));
          },
          child: const Text('Done'),
        ),
      ],
    ),
  );
}

int _at(Json item, String code) =>
    asList(item['locations']).map(asJson).where((l) => l['code'] == code).fold(0, (n, l) => n + (l['qty'] as num).toInt());

Future<void> _putAway(BuildContext context, Json item, Future<void> Function() reload) async {
  final target = item['putaway_to'] as String?;
  if (target == 'NONE') {
    showNote(context, 'The planogram has no free bin for ${item['category'] ?? 'this category'} yet. Ask your Vestra lead.');
    return;
  }
  final waiting = _at(item, 'RECEIVING');
  final room = (item['putaway_room'] as num?)?.toInt();
  final r = await _askShelf(context, 'Put away ${_what(item)}',
      shelf: target == null ? item['pick_face'] as String? ?? '' : '',
      max: target == null || room == null ? waiting : (room < waiting ? room : waiting),
      target: target);
  if (r == null || !context.mounted) return;
  await attempt(context, () => api('store_putaway', {'p_sku': item['sku_id'], 'p_shelf': r.$1, 'p_qty': r.$2}));
  await reload();
}

/// One item: where its pieces are, and what can be done with them.
class _ItemCard extends StatelessWidget {
  const _ItemCard({required this.item, required this.reload, required this.manager});
  final Json item;
  final Future<void> Function() reload;
  final bool manager;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final locations = asList(item['locations']).map(asJson).toList();
    final waiting = _at(item, 'RECEIVING');
    final shelves = locations.where((l) => l['kind'] == 'shelf' && (l['qty'] as num) > 0).toList();

    Future<void> move() async {
      final from = shelves.length == 1 && waiting == 0
          ? shelves.first['code'] as String
          : await showDialog<String>(
              context: context,
              builder: (context) => SimpleDialog(title: const Text('Move from'), children: [
                for (final l in locations.where((l) => l['kind'] != 'packed' && (l['qty'] as num) > 0))
                  SimpleDialogOption(onPressed: () => Navigator.pop(context, l['code']), child: Text('${l['code']} · ${l['qty']}')),
              ]),
            );
      if (from == null || !context.mounted) return;
      final to = await _askShelf(context, 'Move from $from to', max: _at(item, from));
      if (to == null || !context.mounted) return;
      await attempt(context, () => api('store_move_stock', {'p_sku': item['sku_id'], 'p_from': from, 'p_to': to.$1, 'p_qty': to.$2}));
      await reload();
    }

    // Report pieces damaged on a shelf; a manager approves it in Store variance.
    Future<void> damaged() async {
      final on = shelves.length == 1
          ? shelves.first
          : await showDialog<Json>(
              context: context,
              builder: (context) => SimpleDialog(title: const Text('Damaged on which shelf?'), children: [
                for (final l in shelves) SimpleDialogOption(onPressed: () => Navigator.pop(context, l), child: Text('${l['code']} · ${l['qty']}')),
              ]),
            );
      if (on == null || !context.mounted) return;
      final got = await showDialog<(int, String)>(
          context: context, builder: (_) => _DamageDialog(item: item, shelf: on['code'] as String, max: (on['qty'] as num).toInt()));
      if (got == null || !context.mounted) return;
      final r = await attempt(context, () async => asJson(await api('store_damage_report',
          {'p_sku': item['sku_id'], 'p_shelf': on['code'], 'p_qty': got.$1, 'p_note': got.$2})));
      if (r != null && context.mounted) showNote(context, '${r['code']} raised. A manager approves it in Store variance.');
    }

    Future<void> pickFace() async {
      final code = await askText(context, 'Pick ${_what(item)} from', initial: item['pick_face'] as String? ?? '');
      if (code == null || code.trim().isEmpty || !context.mounted) return;
      await attempt(context, () => api('store_set_pick_face', {'p_sku': item['sku_id'], 'p_shelf': code}));
      await reload();
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          _Photo(item: item, width: 44, height: 56),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_what(item), style: context.text.titleSmall),
              Text('${item['brand']} · ${item['sku_code']} · ${item['on_hand']} in store, ${item['available']} free to sell',
                  style: context.text.bodySmall),
            ]),
          ),
        ]),
        const SizedBox(height: 8),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final l in locations)
            Chip(
              visualDensity: VisualDensity.compact,
              avatar: l['flagged'] == true
                  ? Icon(Icons.search_off_rounded, size: 16, color: c.warn)
                  : l['code'] == item['pick_face']
                      ? Icon(Icons.star_rounded, size: 16, color: c.accent)
                      : null,
              label: Text('${humanize(l['kind'] == 'shelf' ? l['code'] as String : (l['code'] as String).toLowerCase())} · ${l['qty']}',
                  style: mono(context, size: 12)),
            ),
        ]),
        Wrap(spacing: 4, children: [
          if (waiting > 0)
            TextButton.icon(
              onPressed: () => _putAway(context, item, reload),
              icon: const Icon(Icons.move_to_inbox_rounded),
              label: Text(switch (item['putaway_to']) {
                null => 'Put away $waiting',
                'NONE' => 'Put away $waiting · no bin yet',
                final to => 'Put away $waiting → $to',
              }),
            ),
          if (shelves.isNotEmpty || waiting > 0) TextButton.icon(onPressed: move, icon: const Icon(Icons.swap_horiz_rounded), label: const Text('Move')),
          if (manager) TextButton.icon(onPressed: pickFace, icon: const Icon(Icons.star_outline_rounded), label: const Text('Pick from')),
          if (shelves.isNotEmpty)
            TextButton.icon(onPressed: damaged, icon: Icon(Icons.broken_image_outlined, color: c.danger), label: const Text('Damaged')),
        ]),
      ]),
    );
  }
}

// Receiving --------------------------------------------------------------------------------------------------------

/// Brand shipments due at the store, and received pieces waiting to be put away.
class ReceivingPage extends StatelessWidget {
  const ReceivingPage({super.key, required this.manager});
  final bool manager;

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>, List<Json>)>(
        every: const Duration(seconds: 15),
        load: () async => (
          asList(await api('store_inbound_radar')).map(asJson).toList(),
          asList(await api('store_pending_shipments')).map(asJson).toList(),
          asList(await api('store_stock', {'p_view': 'put_away'})).map(asJson).toList(),
        ),
        builder: (context, data, reload) {
          final (radar, shipments, waiting) = data;
          return PageFrame(
            title: 'Receiving',
            subtitle: 'Receive brand shipments, then put each item away on a shelf',
            children: [
              if (radar.isNotEmpty) ...[
                const SectionLabel('Inbound trucks & live radar'),
                const SizedBox(height: 8),
                for (final t in radar)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: context.colors.accent.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(Icons.local_shipping_rounded, color: context.colors.accent),
                      ),
                      title: Text(
                        "${t['truck_plate'] ?? ''} · ${t['brand'] ?? ''}",
                        style: context.text.titleSmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        "Driver: ${t['driver_name'] ?? 'Driver'} · ${asList(t['items']).fold<num>(0, (n, i) => n + (i['qty_expected'] as num))} pieces",
                        style: context.text.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: StatusPill(
                        t['gating_status'] == 'arrived' ? 'At gate' : "${t['eta_minutes'] ?? 0}m away",
                        color: t['gating_status'] == 'arrived' ? context.colors.ok : context.colors.accent,
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
              ],
              const SectionLabel('Shipments due'),
              const SizedBox(height: 8),
              if (shipments.isEmpty) Text('No shipments due. Brands\' shipments show here when they\'re sent.', style: context.text.bodySmall),
              for (final s in shipments)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.local_shipping_outlined),
                    title: Text(s['brand'] as String, style: context.text.titleSmall),
                    subtitle: Text('${asList(s['items']).fold<num>(0, (n, i) => n + (i['qty_expected'] as num))} pieces · '
                        '${s['expected_at'] == null ? 'arriving soon' : 'expected ${s['expected_at']}'}'),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () async {
                      await Navigator.push(context, MaterialPageRoute(builder: (_) => _ReceiveScreen(shipment: s)));
                      await reload();
                    },
                  ),
                ),
              const SizedBox(height: 20),
              SectionLabel('To put away · ${waiting.fold<int>(0, (n, i) => n + _at(i, 'RECEIVING'))} pieces'),
              const SizedBox(height: 8),
              if (waiting.isEmpty) Text('Nothing waiting. Received and returned pieces show here.', style: context.text.bodySmall),
              for (final i in waiting) _ItemCard(item: i, reload: reload, manager: manager),
            ],
          );
        },
      );
}

class _ReceiveScreen extends StatefulWidget {
  const _ReceiveScreen({required this.shipment});
  final Json shipment;

  @override
  State<_ReceiveScreen> createState() => _ReceiveScreenState();
}

class _ReceiveScreenState extends State<_ReceiveScreen> {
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
        // A button that fills every count with what was expected, for a shipment checked in full.
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.done_all_rounded, size: 18),
            onPressed: () => setState(() {
              for (final i in _items) {
                _got[i['sku_id'] as String] = (i['qty_expected'] as num).toInt();
              }
            }),
            label: const Text('Fill in every expected count'),
          ),
        ),
        Builder(builder: (context) {
          final want = _items.fold<int>(0, (n, i) => n + (i['qty_expected'] as num).toInt());
          final got = _items.fold<int>(0, (n, i) => n + (_got[i['sku_id']] ?? 0));
          final (text, colour) = got == want
              ? ('All $want pieces counted.', c.ok)
              : got < want
                  ? ('${want - got} short of $want expected. Receive only what you counted.', c.warn)
                  : ('${got - want} more than the $want expected.', c.warn);
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(text, style: context.text.bodyMedium?.copyWith(color: colour, fontWeight: FontWeight.w600)),
          );
        }),
        BusyButton(
          // Nothing counted means nothing to receive: no one-tap way to close a shipment with no stock.
          onPressed: _items.every((i) => (_got[i['sku_id']] ?? 0) == 0) ? null : () async {
            final r = asJson(await api('store_receive_shipment', {
              'p_shipment': widget.shipment['id'],
              'p_items': [for (final i in _items) {'sku_id': i['sku_id'], 'received': _got[i['sku_id']], 'damaged': _damaged[i['sku_id']] ?? 0}],
            }));
            if (!context.mounted) return;
            showNote(context, '${r['received']} pieces received. Put them away next.');
            Navigator.pop(context);
          },
          child: Text('Receive ${_items.fold<int>(0, (n, i) => n + (_got[i['sku_id']] ?? 0))} pieces'),
        ),
      ]),
    );
  }
}

// Shelves & stock --------------------------------------------------------------------------------------------------

const _views = {'put_away': 'To put away', 'flagged': 'Not on shelf', 'low': 'Running low'};

/// Find an item (or a shelf's items) and see where its pieces are; the store's shelves and their labels.
class ShelvesPage extends StatefulWidget {
  const ShelvesPage({super.key, required this.manager});
  final bool manager;

  @override
  State<ShelvesPage> createState() => _ShelvesPageState();
}

class _ShelvesPageState extends State<ShelvesPage> {
  String? _query;
  String? _view = 'flagged';

  void _show(String? query, String? view) => setState(() {
        _query = query;
        _view = view;
      });

  Future<void> _addShelves(Future<void> Function() reload) async {
    final text = await askText(context, 'Add shelves', hint: 'Shelf codes, one per line or comma separated: A-01-1, A-01-2', multiline: true);
    final codes = (text ?? '').split(RegExp(r'[\s,]+')).where((s) => s.isNotEmpty).toList();
    if (codes.isEmpty || !mounted) return;
    final r = await attempt(context, () async => asJson(await api('store_add_shelves', {'p_codes': codes})));
    if (r != null && mounted) showNote(context, '${r['added']} shelves added.');
    await reload();
  }

  // Move stock off a shelf: everything, or chosen items and pieces; onto another shelf or bin, or each item into its
  // planogram bins. Shows what would move first.
  Future<void> _moveShelf(String? from, Future<void> Function() reload) async {
    from ??= (await askText(context, 'Move stock off which shelf?', hint: 'Scan or type the shelf code'))?.trim().toUpperCase();
    if (from == null || from.isEmpty || !mounted) return;
    final what = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(title: Text('What to move off $from'), children: [
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context, 'all'),
          child: const ListTile(leading: Icon(Icons.select_all_rounded), title: Text('Everything'), subtitle: Text('Every item on the shelf')),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context, 'pick'),
          child: const ListTile(
            leading: Icon(Icons.checklist_rounded),
            title: Text('Choose items'),
            subtitle: Text('Pick the items and how many pieces of each'),
          ),
        ),
      ]),
    );
    if (what == null || !mounted) return;
    List<Json>? chosen;
    if (what == 'pick') {
      final here = await attempt(context, () async => asList(await api('store_stock', {'p_query': from})).map(asJson).toList());
      if (here == null || !mounted) return;
      final items = [
        for (final i in here)
          if (_at(i, from) > 0) (i, _at(i, from)),
      ];
      if (items.isEmpty) {
        showNote(context, 'Nothing on $from to move.');
        return;
      }
      chosen = await showDialog<List<Json>>(context: context, builder: (_) => _ChooseItems(shelf: from!, items: items));
      if (chosen == null || !mounted) return;
    }
    final where = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(title: Text('Move ${chosen == null ? 'everything on $from' : 'the chosen pieces'} to'), children: [
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context, ''),
          child: const ListTile(
            leading: Icon(Icons.view_module_outlined),
            title: Text('Each item\'s planogram bin'),
            subtitle: Text('The bin the planogram picks for each item, using more bins when one fills up'),
          ),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context, '?'),
          child: const ListTile(
            leading: Icon(Icons.shelves),
            title: Text('Another shelf or bin'),
            subtitle: Text('All of it onto one shelf or bin you choose'),
          ),
        ),
      ]),
    );
    if (where == null || !mounted) return;
    final to = where == '?' ? (await askText(context, chosen == null ? 'Move everything on $from to' : 'Move the chosen pieces to', hint: 'Scan or type the shelf code'))?.trim() : null;
    if (where == '?' && (to == null || to.isEmpty)) return;
    if (!mounted) return;
    Future<Json?> run(bool apply) => attempt(context,
        () async => asJson(await api('store_move_shelf', {'p_from': from, 'p_to': to, 'p_apply': apply, 'p_items': ?chosen})));
    final plan = await run(false);
    if (plan == null || !mounted) return;
    final moved = [for (final m in asList(plan['moved'])) asJson(m)];
    final stayed = [for (final m in asList(plan['stayed'])) asJson(m)];
    final pieces = moved.fold<num>(0, (n, m) => n + (m['qty'] as num));
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(moved.isEmpty ? 'Nothing can move off $from' : 'Move $pieces pieces off $from?'),
        content: SizedBox(
          width: 520,
          child: ListView(shrinkWrap: true, children: [
            for (final m in moved)
              ListTile(
                dense: true,
                leading: Icon(Icons.arrow_forward_rounded, color: context.colors.ok),
                title: Text('${m['item']}'),
                trailing: Text('${m['qty']} → ${m['to']}', style: mono(context, weight: FontWeight.w700)),
              ),
            if (stayed.isNotEmpty) ...[
              const Divider(),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text('Stays on $from', style: context.text.titleSmall),
              ),
              for (final m in stayed)
                ListTile(
                  dense: true,
                  leading: Icon(Icons.block_rounded, color: context.colors.warn),
                  title: Text('${m['item']} · ${m['qty']}'),
                  subtitle: Text('${m['why']}'),
                ),
            ],
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(moved.isEmpty ? 'Close' : 'Cancel')),
          if (moved.isNotEmpty) FilledButton(onPressed: () => Navigator.pop(context, true), child: Text('Move $pieces pieces')),
        ],
      ),
    );
    if (go != true || !mounted) return;
    final done = await run(true);
    if (done != null && mounted) showNote(context, 'Moved $pieces pieces off $from.');
    await reload();
  }

  void _label(Json shelf, Future<void> Function() reload) => showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              color: Colors.white,
              padding: const EdgeInsets.all(12),
              child: QrImageView(data: shelf['code'] as String, size: 180),
            ),
            const SizedBox(height: 8),
            Text(shelf['code'] as String, style: mono(context, size: 28, weight: FontWeight.w800)),
            Text('${shelf['items']} items · ${shelf['pieces']} pieces', style: context.text.bodySmall),
          ]),
          actions: [
            if (widget.manager && shelf['kind'] == 'shelf' && shelf['pieces'] == 0)
              TextButton(
                onPressed: () async {
                  Navigator.pop(context);
                  await attempt(context, () => api('store_retire_shelf', {'p_code': shelf['code']}));
                  await reload();
                },
                child: const Text('Retire shelf'),
              ),
            if (shelf['pieces'] != 0)
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  _moveShelf(shelf['code'] as String, reload);
                },
                child: const Text('Move stock'),
              ),
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                _show(shelf['code'] as String, null);
              },
              child: const Text('See items'),
            ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
        key: ValueKey('$_query|$_view'),
        every: const Duration(seconds: 30),
        load: () async => (
          asList(await api('store_shelves')).map(asJson).toList(),
          _query == null && _view == null ? <Json>[] : asList(await api('store_stock', {'p_query': _query, 'p_view': _view})).map(asJson).toList(),
        ),
        builder: (context, data, reload) {
          final (shelves, items) = data;
          final c = context.colors;
          return PageFrame(
            title: 'Shelves & stock',
            subtitle: '${shelves.where((s) => s['kind'] == 'shelf').length} shelves · '
                '${shelves.fold<num>(0, (n, s) => n + (s['pieces'] as num))} pieces in store',
            actions: [
              FilledButton.icon(onPressed: () => _moveShelf(null, reload), icon: const Icon(Icons.move_up_rounded), label: const Text('Move shelf')),
              if (widget.manager) OutlinedButton.icon(onPressed: () => _addShelves(reload), icon: const Icon(Icons.add_rounded), label: const Text('Add shelves')),
            ],
            children: [
              ScanField(hint: 'Scan or type an item, SKU or shelf code', onScan: (code) => _show(code, null)),
              const SizedBox(height: 10),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final v in _views.entries)
                  ChoiceChip(label: Text(v.value), selected: _view == v.key, onSelected: (_) => _show(null, v.key)),
                if (_query != null) InputChip(label: Text(_query!), onDeleted: () => setState(() => _query = null)),
              ]),
              const SizedBox(height: 12),
              if (_query == null && _view == null) Text('Scan an item or a shelf to see where things are.', style: context.text.bodySmall),
              if ((_query != null || _view != null) && items.isEmpty) Text('Nothing here.', style: context.text.bodySmall),
              for (final i in items) _ItemCard(item: i, reload: reload, manager: widget.manager),
              const SizedBox(height: 20),
              const SectionLabel('Shelves · tap one for its label'),
              const SizedBox(height: 8),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final s in shelves)
                  ActionChip(
                    avatar: (s['flagged'] as num) > 0 ? Icon(Icons.search_off_rounded, size: 16, color: c.warn) : null,
                    label: Text('${s['code']} · ${s['pieces']}', style: mono(context, size: 12)),
                    onPressed: () => _label(s, reload),
                  ),
              ]),
            ],
          );
        },
      );
}

// Returns ----------------------------------------------------------------------------------------------------------

const _grades = {'resell': 'Resell', 'refresh': 'Steam & resell', 'back_to_brand': 'Back to brand', 'write_off': 'Write off'};

/// Pieces back from try-on or after delivery: grade each; resellable ones go to RECEIVING to put away.
class ReturnsPage extends StatelessWidget {
  const ReturnsPage({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 15),
        load: () async => asList(await api('store_pending_returns')).map(asJson).toList(),
        builder: (context, returns, reload) => PageFrame(
          title: 'Returns',
          subtitle: 'Check and grade each piece; good ones go to Receiving to put away',
          children: [
            if (returns.isEmpty) Text('No returns waiting. Pieces back from riders show here.', style: context.text.bodySmall),
            for (final r in returns) _ReturnCard(ret: r, reload: reload),
          ],
        ),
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
                    if (context.mounted) {
                      showNote(context, r['kind'] == 'after_delivery'
                          ? 'Refund of ${rupees(res['refund'] as num)} started. Put good pieces away from Receiving.'
                          : 'Done. Put good pieces away from Receiving.');
                    }
                    await widget.reload();
                  },
            child: Text(_grade.length < items.length ? 'Grade every piece' : 'Done'),
          ),
        ]),
      ),
    );
  }
}

/// Choose items on a shelf and how many pieces of each to move. Returns [{sku_id, qty}].
class _ChooseItems extends StatefulWidget {
  const _ChooseItems({required this.shelf, required this.items});
  final String shelf;
  final List<(Json, int)> items;

  @override
  State<_ChooseItems> createState() => _ChooseItemsState();
}

class _ChooseItemsState extends State<_ChooseItems> {
  final Map<String, int> _qty = {}; // chosen items only

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final pieces = _qty.values.fold<int>(0, (n, q) => n + q);
    return AlertDialog(
      title: Text('Choose what to move off ${widget.shelf}'),
      content: SizedBox(
        width: 560,
        child: ListView(shrinkWrap: true, children: [
          for (final (item, here) in widget.items)
            Builder(builder: (context) {
              final id = item['sku_id'] as String;
              final on = _qty.containsKey(id);
              final q = _qty[id] ?? here;
              return Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
                decoration: BoxDecoration(
                  color: on ? c.accent.withValues(alpha: 0.08) : c.bg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: on ? c.accent.withValues(alpha: 0.6) : Colors.transparent),
                ),
                child: Row(children: [
                  Checkbox(
                    value: on,
                    onChanged: (v) => setState(() => v == true ? _qty[id] = here : _qty.remove(id)),
                  ),
                  _Photo(item: item, width: 34, height: 44),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(_what(item), style: context.text.titleSmall, overflow: TextOverflow.ellipsis),
                      Text('${item['sku_code']} · $here here', style: context.text.bodySmall),
                    ]),
                  ),
                  IconButton(
                    tooltip: 'One less',
                    onPressed: on && q > 1 ? () => setState(() => _qty[id] = q - 1) : null,
                    icon: const Icon(Icons.remove_rounded),
                  ),
                  SizedBox(
                    width: 34,
                    child: Text('${on ? q : 0}', textAlign: TextAlign.center, style: mono(context, size: 16, weight: FontWeight.w800)),
                  ),
                  IconButton(
                    tooltip: 'One more',
                    onPressed: q < here || !on ? () => setState(() => _qty[id] = on ? q + 1 : 1) : null,
                    icon: const Icon(Icons.add_rounded),
                  ),
                ]),
              );
            }),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: _qty.isEmpty
              ? null
              : () => Navigator.pop(context, [for (final e in _qty.entries) <String, dynamic>{'sku_id': e.key, 'qty': e.value}]),
          child: Text(_qty.isEmpty ? 'Choose items' : 'Next · $pieces piece${pieces == 1 ? '' : 's'}'),
        ),
      ],
    );
  }
}

/// An item's catalog photo (its colour swatch when it has none). Tap a photo to see it full size.
class _Photo extends StatelessWidget {
  const _Photo({required this.item, required this.width, required this.height});
  final Json item;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    final image = item['image'] as String?;
    final swatch = SizedBox(
      width: width,
      height: height,
      child: ProductSwatch(hex: item['colour_hex'] as String?, category: item['category_slug'] as String?, image: image, radius: 8),
    );
    if (image == null) return swatch;
    return Tooltip(
      message: 'See the photo',
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => showPhoto(context, Image.network(imageUrl(image), fit: BoxFit.contain)),
        child: swatch,
      ),
    );
  }
}

/// How many pieces of an item on a shelf are damaged, and what happened. Returns (pieces, note).
class _DamageDialog extends StatefulWidget {
  const _DamageDialog({required this.item, required this.shelf, required this.max});
  final Json item;
  final String shelf;
  final int max;

  @override
  State<_DamageDialog> createState() => _DamageDialogState();
}

class _DamageDialogState extends State<_DamageDialog> {
  int _qty = 1;
  final _note = TextEditingController();

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text('Damaged on ${widget.shelf}'),
        content: SizedBox(
          width: 420,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              _Photo(item: widget.item, width: 44, height: 56),
              const SizedBox(width: 12),
              Expanded(child: Text(_what(widget.item), style: context.text.titleSmall)),
              IconButton(tooltip: 'One less', onPressed: _qty > 1 ? () => setState(() => _qty--) : null, icon: const Icon(Icons.remove_rounded)),
              Text('$_qty', style: mono(context, size: 16, weight: FontWeight.w800)),
              IconButton(
                  tooltip: 'One more', onPressed: _qty < widget.max ? () => setState(() => _qty++) : null, icon: const Icon(Icons.add_rounded)),
            ]),
            const SizedBox(height: 12),
            TextField(controller: _note, decoration: const InputDecoration(labelText: 'What happened?', hintText: 'e.g. torn seam, stained')),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, (_qty, _note.text.trim())), child: Text('Report $_qty damaged')),
        ],
      );
}
