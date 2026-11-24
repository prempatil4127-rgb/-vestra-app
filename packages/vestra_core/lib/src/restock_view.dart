import 'package:flutter/material.dart';

import 'api.dart';
import 'shell.dart';
import 'theme.dart';

// Restock suggestions as Store Console (one store) and Vestra Console (every store) show them: what sold in the last
// 14 days, the forecast for the next day and 3 days (sale and festival days included), how many days the stock left
// will last, and how many to order when that is too few. Least cover first.

String _days(dynamic v) => v is! num ? '—' : (v == v.roundToDouble() ? '${v.toInt()}' : '$v');
String _shade(Json i) => [i['size'], i['colour']].where((v) => v != null && '$v'.isNotEmpty).join(' · ');

/// The table. Rows with an order quantity are running out and stand out.
class RestockTable extends StatelessWidget {
  const RestockTable({super.key, required this.items, this.showStore = false});
  final List<Json> items;
  final bool showStore;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final events = items.any((i) => i['event'] != null);
    return TableCard(
      empty: 'Nothing sold in the last 14 days, so nothing to suggest.',
      columns: [
        if (showStore) 'Store', 'Product', 'Size / colour', 'Sold in 14 days', 'A day', 'Next 24 h', 'Next 3 days',
        if (events) 'Sale or festival', 'In stock', 'Days left', 'Order',
      ],
      rows: [
        for (final i in items)
          DataRow(
            color: i['suggested_qty'] == null ? null : WidgetStatePropertyAll(c.warn.withValues(alpha: 0.12)),
            cells: [
              if (showStore) DataCell(Text('${asJson(i['store'])['code']}', style: mono(context, weight: FontWeight.w700))),
              DataCell(ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 260),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${i['title']}', maxLines: 1, overflow: TextOverflow.ellipsis),
                  Text('${i['brand']} · ${i['sku_code']}', style: context.text.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                ]),
              )),
              DataCell(Text(_shade(i))),
              monoCell(context, '${i['units_14d']}'),
              monoCell(context, _days(i['daily_avg'])),
              monoCell(context, _days(i['predicted_24h'])),
              monoCell(context, _days(i['predicted_72h'])),
              if (events) DataCell(Text('${i['event'] ?? '—'}')),
              monoCell(context, '${i['available']}'),
              monoCell(context, _days(i['days_cover']), color: i['suggested_qty'] == null ? null : c.danger),
              DataCell(i['suggested_qty'] == null
                  ? const Text('—')
                  : Text('${i['suggested_qty']}', style: mono(context, weight: FontWeight.w800))),
            ],
          ),
      ],
    );
  }
}

/// The same rows for a CSV download.
List<List<Object?>> restockCsv(List<Json> items, {bool showStore = false}) => [
      [
        if (showStore) 'Store', 'Product', 'Brand', 'SKU', 'Size', 'Colour', 'Sold in 14 days', 'A day', 'Next 24 h',
        'Next 3 days', 'Sale or festival', 'In stock', 'Days left', 'Order',
      ],
      for (final i in items)
        [
          if (showStore) asJson(i['store'])['code'],
          i['title'], i['brand'], i['sku_code'], i['size'], i['colour'],
          i['units_14d'], i['daily_avg'], i['predicted_24h'], i['predicted_72h'], i['event'], i['available'], i['days_cover'],
          i['suggested_qty'],
        ],
    ];

/// The line under the title: how the order quantity is worked out.
String restockNote(Json r) =>
    'Most urgent first. The forecast uses the last 4 weeks of sales and any sale or festival days. If stock won\'t '
    'cover tomorrow or will last under ${_days(r['cover_days'])} days, Order says how many to get.';
