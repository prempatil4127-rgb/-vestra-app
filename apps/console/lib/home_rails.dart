import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

/// Home rails: the "shop this brand" strips on the customer app's home. Every approved brand with four or more live
/// products gets one; here ops switch a strip off, rename it, or move it up. Changes show on the next home load.
class HomeRailsPage extends StatelessWidget {
  const HomeRailsPage({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('ops_home_rails')),
    builder: (context, rails, reload) {
      Future<void> set(Json r, {bool? active, String? title}) async {
        await attempt(context, () => api('ops_set_home_rail', {'p_brand': r['brand_id'], 'p_active': active, 'p_title': title}));
        await reload();
      }

      // Swap with the rail above, then number every rail in the new order (unnumbered rails sort alphabetically
      // after numbered ones, so a single number would jump a rail to the top).
      Future<void> moveUp(int i) async {
        final order = [...rails]..insert(i - 1, rails[i])..removeAt(i + 1);
        await attempt(context, () async {
          for (final (k, r) in order.indexed) {
            await api('ops_set_home_rail', {'p_brand': r['brand_id'], 'p_sort': (k + 1) * 10});
          }
        });
        await reload();
      }

      return PageFrame(
        title: 'Home rails',
        subtitle: 'The brand strips on the customer app\'s home, top to bottom. A brand gets one once it is approved '
            'and has four live products. Switch one off, rename it, or move it up.',
        children: [
          TableCard(
            empty: 'No brand has four live products yet.',
            columns: const ['Place', 'Brand', 'Shown as', 'Live products', 'On home', ''],
            rows: [
              for (final (i, r) in rails.indexed)
                DataRow(cells: [
                  monoCell(context, '${i + 1}'),
                  DataCell(Text('${r['brand']}')),
                  DataCell(Text('${r['title']}')),
                  monoCell(context, '${r['live_products']}'),
                  DataCell(Switch(value: r['is_active'] == true, onChanged: (v) => set(r, active: v))),
                  DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                      tooltip: 'Move up',
                      onPressed: i == 0 ? null : () => moveUp(i),
                      icon: const Icon(Icons.arrow_upward_rounded),
                    ),
                    IconButton(
                      tooltip: 'Rename',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () async {
                        final name = await askText(context, 'Rail title', initial: '${r['title']}',
                            hint: 'Leave empty to show the brand name');
                        if (name != null) await set(r, title: name);
                      },
                    ),
                  ])),
                ]),
            ],
          ),
        ],
      );
    },
  );
}
