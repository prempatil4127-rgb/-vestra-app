import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

/// Inbound trucks: dispatch a sealed truck of a brand's stock to a store, and see every truck on its way. The gate
/// code is shown only here, to give to the driver: the store checks it and scans the seal at the dock.
class TrucksPage extends StatefulWidget {
  const TrucksPage({super.key});

  @override
  State<TrucksPage> createState() => _TrucksPageState();
}

class _TrucksPageState extends State<TrucksPage> {
  String? _store, _brand;
  final _qty = <String, TextEditingController>{};
  final _plate = TextEditingController(), _driver = TextEditingController(), _phone = TextEditingController();
  final _seal = TextEditingController(), _eta = TextEditingController(text: '30');
  int _version = 0;

  @override
  void dispose() {
    for (final c in [..._qty.values, _plate, _driver, _phone, _seal, _eta]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _dispatch() async {
    final items = [
      for (final e in _qty.entries)
        if ((int.tryParse(e.value.text) ?? 0) > 0) {'sku_id': e.key, 'qty': int.parse(e.value.text)},
    ];
    if (_store == null || _brand == null) throw ApiException('PICK', 'Pick a store and a brand.');
    if (items.isEmpty) throw ApiException('NO_ITEMS', 'Enter how many pieces of each item are on the truck.');
    final t = asJson(await api('ops_dispatch_truck', {
      'p_store': _store,
      'p_brand': _brand,
      'p_items': items,
      'p_truck_plate': _plate.text,
      'p_driver_name': _driver.text,
      'p_driver_phone': _phone.text,
      'p_seal_barcode': _seal.text,
      'p_eta': int.tryParse(_eta.text),
    }));
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('${t['truck_plate']} is on its way'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Give the driver this gate code. The store needs it, and the unbroken seal, to let the truck in.'),
          const SizedBox(height: 14),
          Text('${t['gating_code']}', style: mono(context, size: 36, weight: FontWeight.w800, color: context.colors.accent)),
        ]),
        actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
      ),
    );
    setState(() {
      for (final c in [..._qty.values, _plate, _driver, _phone, _seal]) {
        c.clear();
      }
      _version++;
    });
  }

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>, List<Json>)>(
    key: ValueKey(_version),
    every: const Duration(seconds: 15),
    load: () async => (
      asList(await api('ops_inbound_trucks')),
      asList(await api('list_stores')),
      asList(await api('ops_brands')),
    ),
    builder: (context, data, reload) {
      final (trucks, stores, brands) = data;
      final c = context.colors;
      Widget field(TextEditingController t, String label, {double width = 200, bool number = false}) => SizedBox(
        width: width,
        child: TextField(
          controller: t,
          keyboardType: number ? TextInputType.number : null,
          textCapitalization: number ? TextCapitalization.none : TextCapitalization.characters,
          decoration: InputDecoration(labelText: label),
        ),
      );
      return PageFrame(
        title: 'Inbound trucks',
        subtitle: 'Send a sealed truck of a brand\'s stock to a store. Give the driver the gate code; the store checks it '
            'and scans the seal before it counts the pieces in.',
        children: [
          const SectionLabel('On the way and at the gate'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'No trucks on the way.',
            columns: const ['Truck', 'Brand', 'Store', 'Driver', 'Pieces', 'Status', 'Gate code'],
            rows: [
              for (final t in trucks)
                DataRow(cells: [
                  monoCell(context, '${t['truck_plate']}'),
                  DataCell(Text('${t['brand']}')),
                  DataCell(Text('${t['store_code']}')),
                  DataCell(Text('${t['driver_name']} · ${t['driver_phone']}')),
                  monoCell(context, '${asList(t['items']).fold<num>(0, (n, i) => n + (i['qty_expected'] as num))}'),
                  DataCell(StatusPill(
                    switch (t['gating_status']) {
                      'in_transit' => '${t['eta_minutes'] ?? '?'} min away',
                      'arrived' => 'At the gate',
                      'gated' => 'Gated in',
                      _ => '${t['gating_status']}',
                    },
                    color: t['gating_status'] == 'gated' ? c.ok : (t['gating_status'] == 'arrived' ? c.warn : c.accent),
                  )),
                  monoCell(context, t['gating_status'] == 'gated' ? '—' : '${t['gating_code'] ?? '—'}'),
                ]),
            ],
          ),
          const SizedBox(height: 28),
          const SectionLabel('Dispatch a truck'),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final s in stores.where((s) => s['is_active'] == true))
              ChoiceChip(
                label: Text('${s['code']} · ${s['name']}'),
                selected: _store == s['id'],
                onSelected: (_) => setState(() => _store = s['id'] as String),
              ),
          ]),
          const SizedBox(height: 12),
          SizedBox(
            width: 320,
            child: DropdownButtonFormField<String>(
              initialValue: _brand,
              decoration: const InputDecoration(labelText: 'Brand'),
              items: [for (final b in brands) DropdownMenuItem(value: b['id'] as String, child: Text('${b['name']}'))],
              onChanged: (v) => setState(() {
                _brand = v;
                _qty.clear();
              }),
            ),
          ),
          if (_brand != null) ...[
            const SizedBox(height: 12),
            Live<List<Json>>(
              key: ValueKey(_brand),
              load: () async => asList(await api('brand_products', {'p_brand': _brand})),
              builder: (context, products, _) => TableCard(
                empty: 'This brand has no products yet.',
                columns: const ['Product', 'Size', 'Colour', 'Code', 'On the truck'],
                rows: [
                  for (final p in products)
                    for (final s in asList(p['skus']))
                      DataRow(cells: [
                        DataCell(Text('${p['title']}')),
                        DataCell(Text('${s['size']}')),
                        DataCell(Text('${s['colour']}')),
                        monoCell(context, '${s['sku_code']}'),
                        DataCell(SizedBox(
                          width: 70,
                          child: TextField(
                            controller: _qty.putIfAbsent(s['id'] as String, TextEditingController.new),
                            keyboardType: TextInputType.number,
                            style: mono(context),
                          ),
                        )),
                      ]),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(spacing: 12, runSpacing: 8, children: [
            field(_plate, 'Truck number'),
            field(_driver, 'Driver\'s name'),
            field(_phone, 'Driver\'s phone', number: true),
            field(_seal, 'Seal number'),
            field(_eta, 'Minutes to the store', width: 160, number: true),
          ]),
          const SizedBox(height: 14),
          SizedBox(width: 220, child: BusyButton(onPressed: _dispatch, child: const Text('Dispatch truck'))),
        ],
      );
    },
  );
}
