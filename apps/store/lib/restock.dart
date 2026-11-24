import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';

import 'save_file.dart';

/// What to reorder: this store's sales over the last 14 days against the stock left.
class RestockPage extends StatelessWidget {
  const RestockPage({super.key, required this.storeName});
  final String storeName;

  static String _csv(List<List<Object?>> rows) {
    String cell(Object? v) {
      final s = '${v ?? ''}';
      return s.contains(RegExp(r'[",\n]')) ? '"${s.replaceAll('"', '""')}"' : s;
    }

    return rows.map((r) => r.map(cell).join(',')).join('\r\n');
  }

  Future<void> _export(BuildContext context, List<Json> items) async {
    final text = _csv(restockCsv(items));
    final name = 'vestra-${storeName.toLowerCase().replaceAll(' ', '-')}-restock.csv';
    if (await saveTextFile(name, text, 'text/csv')) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) showNote(context, 'List copied. Paste it into a spreadsheet.');
  }

  @override
  Widget build(BuildContext context) => Live<Json>(
        load: () async => asJson(await api('store_restock_suggestions')),
        builder: (context, r, reload) {
          final items = asList(r['items']);
          final short = items.where((i) => i['suggested_qty'] != null).length;
          return PageFrame(
            title: 'Restock',
            subtitle: '$storeName · ${short == 0 ? 'nothing running low' : '$short item${short == 1 ? '' : 's'} running low'}. ${restockNote(r)}',
            actions: [
              OutlinedButton.icon(onPressed: reload, icon: const Icon(Icons.refresh_rounded), label: const Text('Refresh')),
              if (items.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () => _export(context, items),
                  icon: const Icon(Icons.download_rounded),
                  label: const Text('Download CSV'),
                ),
            ],
            children: [RestockTable(items: items)],
          );
        },
      );
}
