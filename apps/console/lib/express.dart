import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';


/// The Express shelf: which live products every store keeps for 10–15 minute delivery, and which Express sizes
/// are running low.
class ExpressPage extends StatefulWidget {
  const ExpressPage({super.key});

  @override
  State<ExpressPage> createState() => _ExpressPageState();
}

class _ExpressPageState extends State<ExpressPage> {
  String _query = '';
  bool _onlyExpress = false;
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Live<(List<Json>, Json)>(
    key: ValueKey('$_query|$_onlyExpress'),
    load: () async {
      final stores = asList(await api('list_stores'));
      final products = stores.isEmpty
          ? <Json>[]
          : asList(
              await api('browse', {
                'p_store': stores.first['id'],
                'p_query': _query.isEmpty ? null : _query,
                'p_express': _onlyExpress ? true : null,
                'p_limit': 100,
                'p_ads': false, // the shelf lists stock, not ads
              }),
            );
      return (products, asJson(await api('ops_express_stock')));
    },
    builder: (context, data, reload) {
      final (products, stock) = data;
      final low = asList(stock['low']);
      final c = context.colors;
      Future<void> set(List<String> ids, bool express) async {
        await attempt(context, () => api('ops_set_express', {'p_products': ids, 'p_express': express}));
        await reload();
      }

      return PageFrame(
        title: 'Express shelf',
        subtitle:
            'Fast movers every store keeps in stock. A bag made only of these arrives in the zone\'s Express time; '
            'anything else takes the full-catalog time.',
        actions: [
          SizedBox(
            width: 260,
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(hintText: 'Search products', prefixIcon: Icon(Icons.search_rounded)),
              onSubmitted: (v) => setState(() => _query = v.trim()),
            ),
          ),
        ],
        children: [
          Wrap(
            spacing: 8,
            children: [
              ChoiceChip(label: const Text('All live products'), selected: !_onlyExpress, onSelected: (_) => setState(() => _onlyExpress = false)),
              ChoiceChip(label: const Text('On the Express shelf'), selected: _onlyExpress, onSelected: (_) => setState(() => _onlyExpress = true)),
            ],
          ),
          const SizedBox(height: 12),
          TableCard(
            empty: 'No products match.',
            columns: const ['Product', 'Brand', 'Category', 'Price', 'Express'],
            rows: [
              for (final p in products)
                DataRow(
                  cells: [
                    DataCell(Text(p['title'] as String)),
                    DataCell(Text(p['brand'] as String)),
                    DataCell(Text(humanize(p['category'] as String))),
                    monoCell(context, rupees(p['price'] as num?)),
                    DataCell(
                      Switch(
                        value: p['is_express'] == true,
                        onChanged: (v) => set([p['id'] as String], v),
                      ),
                    ),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 28),
          SectionLabel('Express sizes running low (fewer than ${stock['target']} on the shelf)'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'Every store has enough of every Express size.',
            columns: const ['Store', 'Product', 'Size', 'Colour', 'On shelf', 'Short by'],
            rows: [
              for (final l in low)
                DataRow(
                  cells: [
                    DataCell(Text(l['store'] as String)),
                    DataCell(Text('${l['title']} · ${l['brand']}')),
                    DataCell(Text(l['size'] as String)),
                    DataCell(Text(l['colour'] as String)),
                    monoCell(context, '${l['available']}', color: (l['available'] as num) == 0 ? c.danger : c.warn),
                    monoCell(context, '${l['short_by']}'),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}
