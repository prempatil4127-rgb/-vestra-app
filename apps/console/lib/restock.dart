import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'store_scope.dart';

/// What each store should reorder: sales over the last 14 days against the stock left, most urgent first.
class RestockPage extends StatefulWidget {
  const RestockPage({super.key});

  @override
  State<RestockPage> createState() => _RestockPageState();
}

class _RestockPageState extends State<RestockPage> {
  String? _store; // null: every store

  @override
  Widget build(BuildContext context) => Live<Json>(
        load: () async => asJson(await api('ops_restock_suggestions')),
        builder: (context, r, reload) {
          final all = asList(r['items']);
          final stores = {for (final i in all) asJson(i['store'])['id']: asJson(i['store'])};
          final items = [for (final i in all) if (_store == null || asJson(i['store'])['id'] == _store) i];
          final short = items.where((i) => i['suggested_qty'] != null).length;
          return PageFrame(
            title: 'Restock',
            subtitle: '${_store == null ? 'Every store' : stores[_store]?['name'] ?? ''} · '
                '${short == 0 ? 'nothing running low' : '$short item${short == 1 ? '' : 's'} running low'}. ${restockNote(r)}',
            actions: [
              SizedBox(
                width: 300,
                child: DropdownButtonFormField<String?>(
                  initialValue: stores.containsKey(_store) ? _store : null,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Store'),
                  items: [
                    const DropdownMenuItem(value: null, child: Text('Every store')),
                    for (final s in stores.values)
                      DropdownMenuItem(value: s['id'] as String, child: Text('${s['code']} · ${s['name']}', overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: (v) => setState(() => _store = v),
                ),
              ),
              OutlinedButton.icon(onPressed: reload, icon: const Icon(Icons.refresh_rounded), label: const Text('Refresh')),
              if (items.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () => saveCsv('vestra-restock.csv', restockCsv(items, showStore: true)),
                  icon: const Icon(Icons.download_rounded),
                  label: const Text('Download CSV'),
                ),
            ],
            children: [RestockTable(items: items, showStore: _store == null)],
          );
        },
      );
}
