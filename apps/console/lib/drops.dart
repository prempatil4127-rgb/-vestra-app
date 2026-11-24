import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:vestra_core/vestra_core.dart';

import 'ui.dart';

// Sale drops: flash sales with a queue. Ops set the pieces, drop prices, units per store, when it runs, how many shoppers
// get in every 10 seconds and how long each has to check out. Pausing stops entry and checkout until it's resumed.

class DropsPage extends StatelessWidget {
  const DropsPage({super.key});

  Future<void> _edit(BuildContext context, Json? drop, Future<void> Function() reload) async {
    final saved = await showDialog<bool>(context: context, builder: (_) => _DropDialog(drop: drop));
    if (saved == true) await reload();
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    every: const Duration(seconds: 15),
    load: () async => asList(await api('ops_drops')),
    builder: (context, drops, reload) => PageFrame(
      title: 'Sale drops',
      subtitle: 'Flash sales with a queue. Shoppers join the line and get a few minutes each to check out at the drop price.',
      actions: [
        FilledButton.icon(
          icon: const Icon(Icons.add_rounded),
          label: const Text('New drop'),
          onPressed: () => _edit(context, null, reload),
        ),
      ],
      children: [
        TableCard(
          empty: 'No drops yet. Make one with the button above.',
          columns: const ['Drop', 'Runs', 'State', 'In line', 'Checking out', 'Sold', ''],
          rows: [
            for (final d in drops)
              DataRow(
                cells: [
                  DataCell(Text('${d['name']}\n${asList(d['items']).length} sizes · ${d['per_customer_limit']} a shopper',
                      style: context.text.bodySmall)),
                  DataCell(Text('${dayAndTime(d['starts_at'])}\nto ${dayAndTime(d['ends_at'])}', style: context.text.bodySmall)),
                  DataCell(StatusPill(humanize(d['state'] as String), color: switch (d['state']) {
                    'live' => context.colors.ok,
                    'paused' => context.colors.warn,
                    _ => context.colors.muted,
                  })),
                  monoCell(context, '${d['waiting']}'),
                  monoCell(context, '${d['admitted']}'),
                  monoCell(context, '${asList(d['items']).fold<num>(0, (n, i) => n + (i['sold'] as num))}'),
                  DataCell(
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (d['state'] != 'ended')
                          TextButton(
                            onPressed: () async {
                              await attempt(context, () => api('ops_drop_pause', {'p_drop': d['id'], 'p_paused': d['paused'] != true}));
                              await reload();
                            },
                            child: Text(d['paused'] == true ? 'Resume' : 'Pause'),
                          ),
                        IconButton(tooltip: 'Edit', icon: const Icon(Icons.edit_outlined), onPressed: () => _edit(context, d, reload)),
                      ],
                    ),
                  ),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

class _DropDialog extends StatefulWidget {
  const _DropDialog({this.drop});
  final Json? drop;

  @override
  State<_DropDialog> createState() => _DropDialogState();
}

class _DropDialogState extends State<_DropDialog> {
  late final Json d = widget.drop ?? {};
  late final _name = TextEditingController(text: d['name'] as String?);
  late final _limit = TextEditingController(text: '${d['per_customer_limit'] ?? 2}');
  late final _batch = TextEditingController(text: '${d['batch_size'] ?? 50}');
  late final _window = TextEditingController(text: '${d['window_s'] ?? 120}');
  late DateTime _starts = parseTime(d['starts_at']) ?? DateTime.now();
  late DateTime _ends = parseTime(d['ends_at']) ?? DateTime.now().add(const Duration(hours: 2));
  late final Set<String> _stores = {for (final s in d['store_ids'] as List? ?? const []) '$s'}; // empty: every store
  // One row a size: what it is, and its drop price (₹) and units a store as typed.
  late final List<(Json, TextEditingController, TextEditingController)> _items = [
    for (final i in asList(d['items']))
      (i, TextEditingController(text: '${(i['drop_price'] as num) / 100}'), TextEditingController(text: '${i['units']}')),
  ];

  @override
  void dispose() {
    for (final c in [_name, _limit, _batch, _window, for (final (_, p, u) in _items) ...[p, u]]) {
      c.dispose();
    }
    super.dispose();
  }

  /// Adds every size of a product, at its own price and 10 units a store, to edit from there.
  Future<void> _addProduct(Json s) async {
    final p = asJson(await api('product_detail', {'p_product': s['ref']}));
    if (!mounted) return;
    setState(() {
      for (final k in asList(p['skus']).where((k) => !_items.any((i) => i.$1['sku_id'] == k['id']))) {
        _items.add((
          {'sku_id': k['id'], 'title': p['title'], 'size': k['size'], 'colour': k['colour'], 'price': k['price']},
          TextEditingController(text: '${(k['price'] as num) / 100}'),
          TextEditingController(text: '10'),
        ));
      }
    });
  }

  Future<DateTime?> _pick(DateTime at) async {
    final day = await showDatePicker(
      context: context,
      initialDate: at,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (day == null || !mounted) return null;
    final time = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(at));
    return time == null ? null : DateTime(day.year, day.month, day.day, time.hour, time.minute);
  }

  Future<void> _save() async {
    await api('ops_drop_save', {
      'p_drop': d['id'],
      'p_name': _name.text.trim(),
      'p_starts_at': _starts.toUtc().toIso8601String(),
      'p_ends_at': _ends.toUtc().toIso8601String(),
      'p_items': [
        for (final (i, price, units) in _items)
          {'sku_id': i['sku_id'], 'drop_price': paiseFrom(price.text), 'units': int.tryParse(units.text.trim())},
      ],
      'p_store_ids': _stores.isEmpty ? null : _stores.toList(),
      'p_limit': int.tryParse(_limit.text.trim()),
      'p_batch_size': int.tryParse(_batch.text.trim()),
      'p_window_s': int.tryParse(_window.text.trim()),
    });
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    Widget number(TextEditingController c, String label) => Expanded(
      child: TextField(controller: c, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: label)),
    );
    Widget when(String label, DateTime at, ValueChanged<DateTime> set) => Expanded(
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(label),
        subtitle: Text(DateFormat('EEE d MMM, h:mm a').format(at)),
        trailing: const Icon(Icons.calendar_month_outlined),
        onTap: () async {
          final t = await _pick(at);
          if (t != null) setState(() => set(t));
        },
      ),
    );
    return AlertDialog(
      title: Text(widget.drop == null ? 'New sale drop' : 'Edit ${d['name']}'),
      content: SizedBox(
        width: 640,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(controller: _name, maxLength: 80, decoration: const InputDecoration(labelText: 'Name, e.g. Diwali midnight drop')),
              Row(children: [when('Starts', _starts, (t) => _starts = t), const SizedBox(width: 12), when('Ends', _ends, (t) => _ends = t)]),
              Row(
                children: [
                  number(_limit, 'Per shopper (1-10)'),
                  const SizedBox(width: 12),
                  number(_batch, 'In per 10 s (1-1000)'),
                  const SizedBox(width: 12),
                  number(_window, 'Check-out s (30-900)'),
                ],
              ),
              const SizedBox(height: 14),
              Text('Stores (none picked: every store)', style: context.text.titleSmall),
              const SizedBox(height: 6),
              StoreChips(picked: _stores),
              const SizedBox(height: 14),
              Text('Pieces: drop price and units at each store', style: context.text.titleSmall),
              for (final (n, (i, price, units)) in _items.indexed)
                Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: Text('${i['title']} · ${i['size']} · ${i['colour']}\nPrice ${rupees(i['price'] as num)}',
                          style: context.text.bodySmall),
                    ),
                    number(price, 'Price ₹'),
                    const SizedBox(width: 8),
                    number(units, 'Units'),
                    IconButton(
                      tooltip: 'Remove',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () {
                        final (_, p, u) = _items[n];
                        setState(() => _items.removeAt(n));
                        // Freed after this frame, once the removed fields are gone from the tree.
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          p.dispose();
                          u.dispose();
                        });
                      },
                    ),
                  ],
                ),
              CatalogSearch(label: 'Add a product', onPick: _addProduct),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        SizedBox(width: 110, child: BusyButton(onPressed: _save, child: const Text('Save'))),
      ],
    );
  }
}

/// Store chips to pick stores from; none picked means every store. Changes [picked] in place.
class StoreChips extends StatefulWidget {
  const StoreChips({super.key, required this.picked});
  final Set<String> picked;

  @override
  State<StoreChips> createState() => _StoreChipsState();
}

class _StoreChipsState extends State<StoreChips> {
  late final Future<List<Json>> _stores = api('list_stores').then(asList);

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _stores,
    builder: (context, s) => Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final st in s.data ?? const <Json>[])
          FilterChip(
            label: Text('${st['code']}'),
            tooltip: '${st['name']}',
            selected: widget.picked.contains(st['id']),
            // The theme's selected chip is light: its label needs the dark colour to show.
            labelStyle: TextStyle(color: widget.picked.contains(st['id']) ? context.colors.bg : context.colors.ink),
            onSelected: (on) => setState(() => on ? widget.picked.add(st['id'] as String) : widget.picked.remove(st['id'])),
          ),
      ],
    ),
  );
}

/// A search box over the catalog (search_suggest): matching [kinds] ('product', 'brand') show under it, and tapping one
/// hands it to [onPick] (`ref` is its id, `label` its name) and clears the box.
class CatalogSearch extends StatefulWidget {
  const CatalogSearch({super.key, required this.label, required this.onPick, this.kinds = const {'product'}});
  final String label;
  final Future<void> Function(Json) onPick;
  final Set<String> kinds;

  @override
  State<CatalogSearch> createState() => _CatalogSearchState();
}

class _CatalogSearchState extends State<CatalogSearch> {
  final _find = TextEditingController();
  List<Json> _found = const [];

  @override
  void dispose() {
    _find.dispose();
    super.dispose();
  }

  Future<void> _search(String q) async {
    final found = q.trim().length < 2 ? const <Json>[] : asList(await api('search_suggest', {'p_query': q.trim()}));
    if (mounted) setState(() => _found = [for (final s in found) if (widget.kinds.contains(s['kind'])) s]);
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        controller: _find,
        decoration: InputDecoration(labelText: widget.label, prefixIcon: const Icon(Icons.search_rounded)),
        onChanged: _search,
      ),
      for (final s in _found)
        ListTile(
          dense: true,
          leading: const Icon(Icons.add_rounded),
          title: Text(widget.kinds.length > 1 ? '${s['label']} · ${humanize(s['kind'] as String)}' : '${s['label']}'),
          onTap: () async {
            await attempt(context, () => widget.onPick(s));
            if (!mounted) return;
            _find.clear();
            setState(() => _found = const []);
          },
        ),
    ],
  );
}
