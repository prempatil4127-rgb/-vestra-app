import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

// Inventory and store performance: stock and its value, sales and contribution, losses, returns, unsellable stock and
// customer demand, for all of India, a city, a cluster or one store, with what needs doing at each store. The server
// gives per-store figures; this page adds them up for the scope picked.

const _scopes = {'india': 'All of India', 'city': 'City', 'cluster': 'Cluster', 'store': 'Store'};

num _n(Json j, String group, String key) => (asJson(j[group] ?? {})[key] as num?) ?? 0;

class InventoryPage extends StatefulWidget {
  const InventoryPage({super.key});

  @override
  State<InventoryPage> createState() => _InventoryPageState();
}

class _InventoryPageState extends State<InventoryPage> {
  String _scope = 'india';
  String? _pick; // the city, cluster or store id within the scope
  int _days = 30;
  final _map = MapController();

  void _show(String scope, [String? pick]) => setState(() {
        _scope = scope;
        _pick = pick;
      });

  String _key(Json s) => switch (_scope) {
        'city' => '${s['city']}',
        'cluster' => '${s['cluster'] ?? 'No cluster'}',
        'store' => '${s['id']}',
        _ => 'india',
      };

  @override
  Widget build(BuildContext context) => Live<Json>(
        key: ValueKey(_days),
        every: const Duration(minutes: 2),
        load: () async => asJson(await api('ops_inventory_report', {'p_days': _days})),
        builder: (context, r, reload) {
          final c = context.colors;
          final all = [for (final s in asList(r['stores'])) asJson(s)];
          final options = <String, String>{
            for (final s in all)
              _key(s): switch (_scope) { 'store' => '${s['code']} · ${s['name']}', _ => _key(s) },
          };
          final pick = _scope == 'india' ? 'india' : (options.containsKey(_pick) ? _pick! : options.keys.firstOrNull);
          final stores = all.where((s) => _scope == 'india' || _key(s) == pick).toList();
          num sum(String g, String k) => stores.fold<num>(0, (t, s) => t + _n(s, g, k));
          final contribution = sum('money', 'contribution');
          final losses = sum('money', 'adjustments') + sum('money', 'written_off');
          final scopeName = _scope == 'india' ? 'All of India' : (options[pick] ?? '');

          // Demand across the scope: each item's asks added up over its stores.
          final demand = <String, Json>{};
          for (final s in stores) {
            for (final d in asList(s['demand']).map(asJson)) {
              final k = d['sku_id'] as String;
              final had = demand[k];
              demand[k] = had == null
                  ? {...d, 'stores': 1}
                  : {...had, 'units': (had['units'] as num) + (d['units'] as num), 'orders': (had['orders'] as num) + (d['orders'] as num),
                     'available': (had['available'] as num) + (d['available'] as num), 'stores': (had['stores'] as num) + 1};
            }
          }
          final asked = demand.values.toList()..sort((a, b) => (b['units'] as num).compareTo(a['units'] as num));

          // What to do, store by store, worst first.
          final actions = <(int, Color, IconData, String, String)>[
            for (final s in stores) ...[
              if (_n(s, 'money', 'contribution') < 0)
                (0, c.danger, Icons.trending_down_rounded, '${s['code']} is losing money',
                    '${rupees(-_n(s, 'money', 'contribution'))} below zero in $_days days: check rider pay, discounts and losses.'),
              for (final d in asList(s['demand']).map(asJson).where((d) => (d['available'] as num) == 0).take(3))
                (1, c.danger, Icons.production_quantity_limits_rounded, 'Restock at ${s['code']}: ${d['title']} · ${d['size']}',
                    '${d['units']} asked for in $_days days, none left.'),
              if (_n(s, 'unsellable', 'adjusted_units') > 0)
                (2, c.warn, Icons.fact_check_outlined, 'Stock missing at ${s['code']}',
                    '${_n(s, 'unsellable', 'adjusted_units')} pieces short in counts (${rupees(_n(s, 'money', 'adjustments'))} at cost). Recount the shelves.'),
              if (_n(s, 'returns', 'waiting_units') > 0)
                (3, c.warn, Icons.assignment_return_outlined, 'Returns waiting at ${s['code']}',
                    '${_n(s, 'returns', 'waiting_units')} pieces (${rupees(_n(s, 'returns', 'waiting_value'))}) to check and grade.'),
              if (_n(s, 'unsellable', 'off_sale_units') > 0)
                (4, c.accent, Icons.inventory_outlined, 'Off-sale stock at ${s['code']}',
                    '${_n(s, 'unsellable', 'off_sale_units')} pieces of items no longer on sale (${rupees(_n(s, 'unsellable', 'off_sale_value'))}). Send back to brands.'),
              if (_n(s, 'stock', 'out_of_stock') > 0)
                (5, c.muted, Icons.remove_shopping_cart_outlined, '${_n(s, 'stock', 'out_of_stock')} item${_n(s, 'stock', 'out_of_stock') == 1 ? '' : 's'} sold out at ${s['code']}',
                    '${_n(s, 'stock', 'low_stock')} more are down to 1 or 2.'),
            ],
          ]..sort((a, b) => a.$1.compareTo(b.$1));

          // Every store's city and cluster in one list; saves only the rows that changed.
          Future<void> clusters() async {
            final rows = [
              for (final s in all)
                (s, TextEditingController(text: '${s['city'] ?? ''}'), TextEditingController(text: '${s['cluster'] ?? ''}')),
            ];
            final known = {for (final s in all) if (s['cluster'] != null) s['cluster'] as String}.toList()..sort();
            final ok = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Cities and clusters'),
                content: SizedBox(
                  width: 640,
                  child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Text(
                      'A cluster is a group of nearby stores you look at together, like "Pune West". Type the same name for '
                      'every store in it; leave it empty for none.${known.isEmpty ? '' : ' In use: ${known.join(', ')}.'}',
                      style: context.text.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    Flexible(
                      child: ListView(shrinkWrap: true, children: [
                        for (final (st, city, cluster) in rows)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(children: [
                              Expanded(
                                flex: 3,
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Text('${st['code']}', style: mono(context, weight: FontWeight.w700)),
                                  Text('${st['name']}', style: context.text.bodySmall, overflow: TextOverflow.ellipsis),
                                ]),
                              ),
                              const SizedBox(width: 10),
                              Expanded(flex: 2, child: TextField(controller: city, decoration: const InputDecoration(labelText: 'City'))),
                              const SizedBox(width: 10),
                              Expanded(flex: 3, child: TextField(controller: cluster, decoration: const InputDecoration(labelText: 'Cluster'))),
                            ]),
                          ),
                      ]),
                    ),
                  ]),
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Save')),
                ],
              ),
            );
            if (ok != true || !context.mounted) return;
            for (final (st, city, cluster) in rows) {
              if (city.text.trim() == '${st['city'] ?? ''}' && cluster.text.trim() == '${st['cluster'] ?? ''}') continue;
              final saved = await attempt(context,
                  () => api('ops_set_store_area', {'p_store': st['id'], 'p_city': city.text, 'p_cluster': cluster.text}));
              if (saved == null || !context.mounted) break; // stop at the first refusal; the message says which
            }
            await reload();
          }

          Future<void> area(Json s) async {
            final city = TextEditingController(text: '${s['city'] ?? ''}');
            final cluster = TextEditingController(text: '${s['cluster'] ?? ''}');
            final ok = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: Text('${s['code']} area'),
                content: SizedBox(
                  width: 360,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    TextField(controller: city, decoration: const InputDecoration(labelText: 'City')),
                    const SizedBox(height: 12),
                    TextField(controller: cluster, decoration: const InputDecoration(labelText: 'Cluster', hintText: 'A group of nearby stores, like Pune West')),
                  ]),
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Save')),
                ],
              ),
            );
            if (ok != true || !context.mounted) return;
            await attempt(context, () => api('ops_set_store_area', {'p_store': s['id'], 'p_city': city.text, 'p_cluster': cluster.text}));
            await reload();
          }

          final points = [for (final s in stores) if (s['lat'] != null) LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble())];

          return PageFrame(
            title: 'Inventory & performance',
            subtitle: '$scopeName · last $_days days · stock as of now · money in rupees',
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
                child: Wrap(spacing: 12, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  SizedBox(
                    width: 190,
                    child: DropdownButtonFormField<String>(
                      initialValue: _scope,
                      decoration: const InputDecoration(labelText: 'Show'),
                      items: [for (final e in _scopes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                      onChanged: (v) => _show(v ?? 'india'),
                    ),
                  ),
                  if (_scope != 'india')
                    SizedBox(
                      width: 300,
                      child: DropdownButtonFormField<String>(
                        key: ValueKey('$_scope-$pick'),
                        initialValue: pick,
                        isExpanded: true,
                        decoration: InputDecoration(labelText: _scopes[_scope]),
                        items: [for (final e in options.entries) DropdownMenuItem(value: e.key, child: Text(e.value, overflow: TextOverflow.ellipsis))],
                        onChanged: (v) => setState(() => _pick = v),
                      ),
                    ),
                  for (final d in [7, 30, 90])
                    ChoiceChip(label: Text('$d days'), selected: _days == d, onSelected: (_) => setState(() => _days = d)),
                  OutlinedButton.icon(
                    onPressed: clusters,
                    icon: const Icon(Icons.hub_outlined, size: 18),
                    label: const Text('Clusters'),
                  ),
                ]),
              ),
              const SizedBox(height: 16),
              Wrap(spacing: 10, runSpacing: 10, children: [
                StatTile('Stores', '${stores.length}'),
                StatTile('Stock · pieces', '${sum('stock', 'units')}'),
                StatTile('Stock value (selling price)', rupees(sum('stock', 'value'))),
                StatTile('Stock cost (owed to brands)', rupees(sum('stock', 'cost'))),
                StatTile('Sales delivered', rupees(sum('sales', 'value')), tone: c.accent),
                StatTile('Contribution', rupees(contribution), tone: contribution < 0 ? c.danger : c.ok),
                StatTile('Losses', rupees(losses), tone: losses > 0 ? c.danger : null),
                StatTile('Returns waiting', '${sum('returns', 'waiting_units')} pcs', tone: sum('returns', 'waiting_units') > 0 ? c.warn : null),
                StatTile('Unsellable', '${sum('unsellable', 'off_sale_units') + sum('unsellable', 'damaged_units') + sum('unsellable', 'written_off_units')} pcs',
                    tone: c.warn),
                StatTile('Sold out items', '${sum('stock', 'out_of_stock')}', tone: sum('stock', 'out_of_stock') > 0 ? c.danger : null),
              ]),
              const SizedBox(height: 16),
              LayoutBuilder(builder: (context, box) {
                Widget card(String title, List<(String, num, bool)> lines, String total, num totalValue, {String? note}) => Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Text(title, style: context.text.titleSmall),
                        const SizedBox(height: 10),
                        for (final (label, v, minus) in lines)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 3),
                            child: Row(children: [
                              Expanded(child: Text(label, style: context.text.bodyMedium)),
                              Text('${minus && v != 0 ? '− ' : ''}${rupees(v)}', style: mono(context, color: minus && v != 0 ? c.danger : null)),
                            ]),
                          ),
                        const Divider(),
                        Row(children: [
                          Expanded(child: Text(total, style: context.text.titleSmall)),
                          Text(rupees(totalValue), style: mono(context, weight: FontWeight.w800, color: totalValue < 0 ? c.danger : c.ok)),
                        ]),
                        if (note != null) ...[const SizedBox(height: 8), Text(note, style: context.text.bodySmall)],
                      ]),
                    );
                final money = card('Contribution', [
                  ('Commission on goods kept', sum('money', 'commission'), false),
                  ('Delivery fees', sum('money', 'fees'), false),
                  ('Discounts', sum('money', 'discounts'), true),
                  ('Rider pay', sum('money', 'rider_pay'), true),
                  ('Stock missing in counts (at cost)', sum('money', 'adjustments'), true),
                  ('Returns written off (at cost)', sum('money', 'written_off'), true),
                ], 'Contribution', contribution,
                    note: 'What the stores earned Vestra minus the direct costs Vestra records. Not profit: rent, staff and packaging aren\'t in the system.');
                final stock = card('Stock and unsellable', [
                  ('Stock at selling price', sum('stock', 'value'), false),
                  ('Of which owed to brands', sum('stock', 'cost'), false),
                  ('Off-sale items still on shelves', sum('unsellable', 'off_sale_value'), true),
                  ('Damaged in receiving', sum('unsellable', 'damaged_value'), true),
                  ('Returns waiting to be graded', sum('returns', 'waiting_value'), false),
                ], 'Vestra\'s margin in stock', sum('stock', 'value') - sum('stock', 'cost'),
                    note: '${sum('unsellable', 'written_off_units')} returned pieces written off and ${sum('unsellable', 'to_brand_units')} sent back to brands in $_days days.');
                return box.maxWidth >= 900
                    ? IntrinsicHeight(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Expanded(child: money), const SizedBox(width: 14), Expanded(child: stock)]))
                    : Column(children: [money, const SizedBox(height: 14), stock]);
              }),
              const SizedBox(height: 16),
              if (points.isNotEmpty)
                SizedBox(
                  height: 300,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: FlutterMap(
                      key: ValueKey('$_scope-$pick-${points.length}'),
                      mapController: _map,
                      options: MapOptions(
                        initialCameraFit: points.length > 1
                            ? CameraFit.bounds(bounds: LatLngBounds.fromPoints(points), padding: const EdgeInsets.all(60), maxZoom: 14)
                            : null,
                        initialCenter: points.first,
                        initialZoom: 13,
                        interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
                      ),
                      children: [
                        TileLayer(urlTemplate: mapTiles, userAgentPackageName: 'in.vestra.console'),
                        SimpleAttributionWidget(source: Text(mapCredit)),
                        MarkerLayer(markers: [
                          for (final s in stores)
                            if (s['lat'] != null)
                              Marker(
                                point: LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble()),
                                width: 170,
                                height: 60,
                                alignment: Alignment.topCenter,
                                child: GestureDetector(
                                  onTap: () => _show('store', '${s['id']}'),
                                  child: Column(children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                      decoration: BoxDecoration(color: const Color(0xFF2B2233), borderRadius: BorderRadius.circular(8)),
                                      child: Text('${s['code']} · ${rupees(_n(s, 'money', 'contribution'))}',
                                          style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700)),
                                    ),
                                    const SizedBox(height: 2),
                                    Icon(Icons.store_rounded, size: 26, color: _n(s, 'money', 'contribution') < 0 ? c.danger : c.ok),
                                  ]),
                                ),
                              ),
                        ]),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 22),
              SectionLabel('Needs action · ${actions.length}'),
              const SizedBox(height: 8),
              if (actions.isEmpty) Text('Nothing needs doing here.', style: context.text.bodySmall),
              for (final (_, color, icon, title, body) in actions.take(20))
                Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border(left: BorderSide(color: color, width: 3)),
                  ),
                  child: Row(children: [
                    Icon(icon, color: color, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(title, style: context.text.titleSmall),
                        Text(body, style: context.text.bodySmall),
                      ]),
                    ),
                  ]),
                ),
              const SizedBox(height: 22),
              const SectionLabel('What customers are asking for'),
              const SizedBox(height: 8),
              TableCard(columns: const ['Item', 'Size · colour', 'Pieces asked', 'Orders', 'Left in stock', 'Stores'], empty: 'No orders in these days.', rows: [
                for (final d in asked.take(15))
                  DataRow(cells: [
                    DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                      SizedBox(width: 30, height: 38, child: ProductSwatch(image: d['image'] as String?, radius: 6)),
                      const SizedBox(width: 10),
                      Text('${d['title']}'),
                    ])),
                    DataCell(Text('${d['size']} · ${d['colour']}')),
                    monoCell(context, '${d['units']}'),
                    monoCell(context, '${d['orders']}'),
                    monoCell(context, '${d['available']}', color: (d['available'] as num) == 0 ? c.danger : ((d['available'] as num) <= 2 ? c.warn : null)),
                    monoCell(context, '${d['stores']}'),
                  ]),
              ]),
              const SizedBox(height: 22),
              const SectionLabel('Stores · tap a row to see just that store'),
              const SizedBox(height: 8),
              TableCard(
                columns: const ['Store', 'City', 'Cluster', 'Pieces', 'Stock value', 'Cost', 'Sales', 'Contribution', 'Returns waiting', 'Unsellable', 'Sold out', ''],
                empty: 'No stores.',
                rows: [
                  for (final s in stores)
                    DataRow(
                      onSelectChanged: (_) => _show('store', '${s['id']}'),
                      cells: [
                        DataCell(Text('${s['code']} · ${s['name']}')),
                        DataCell(Text('${s['city']}')),
                        DataCell(Text('${s['cluster'] ?? '—'}')),
                        monoCell(context, '${_n(s, 'stock', 'units')}'),
                        monoCell(context, rupees(_n(s, 'stock', 'value'))),
                        monoCell(context, rupees(_n(s, 'stock', 'cost'))),
                        monoCell(context, rupees(_n(s, 'sales', 'value'))),
                        monoCell(context, rupees(_n(s, 'money', 'contribution')), color: _n(s, 'money', 'contribution') < 0 ? c.danger : c.ok),
                        monoCell(context, '${_n(s, 'returns', 'waiting_units')}'),
                        monoCell(context, '${_n(s, 'unsellable', 'off_sale_units') + _n(s, 'unsellable', 'damaged_units') + _n(s, 'unsellable', 'written_off_units')}'),
                        monoCell(context, '${_n(s, 'stock', 'out_of_stock')}', color: _n(s, 'stock', 'out_of_stock') > 0 ? c.danger : null),
                        DataCell(IconButton(tooltip: 'City and cluster', icon: const Icon(Icons.edit_location_alt_outlined, size: 18), onPressed: () => area(s))),
                      ],
                    ),
                ],
              ),
            ],
          );
        },
      );
}
