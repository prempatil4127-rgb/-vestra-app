import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat;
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
            children: [
              RestockTable(items: items, showStore: _store == null),
              const SizedBox(height: 24),
              const _DemandEvents(),
            ],
          );
        },
      );
}

/// Sale and festival days: each multiplies the forecast for its dates (at one store, or every store).
class _DemandEvents extends StatelessWidget {
  const _DemandEvents();

  Future<void> _edit(BuildContext context, Json? e, Future<void> Function() reload) async {
    if (await showDialog<bool>(context: context, builder: (_) => _EventDialog(event: e)) == true) await reload();
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => asList(await api('ops_demand_events')),
        builder: (context, events, reload) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(child: Text('Sale and festival days', style: context.text.titleMedium)),
            OutlinedButton.icon(
                onPressed: () => _edit(context, null, reload), icon: const Icon(Icons.add_rounded), label: const Text('Add days')),
          ]),
          Text('Expected sales on these days are multiplied, e.g. 2 for twice the usual.', style: context.text.bodySmall),
          const SizedBox(height: 10),
          TableCard(
            empty: 'No sale or festival days coming up.',
            columns: const ['Name', 'Dates', 'Times usual', 'Store', ''],
            rows: [
              for (final e in events)
                DataRow(cells: [
                  DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                    Text('${e['name']}'),
                    if (e['active'] == true) ...[const SizedBox(width: 8), StatusPill('On now', color: context.colors.ok)],
                  ])),
                  DataCell(Text('${e['starts_on']} to ${e['ends_on']}')),
                  monoCell(context, '${e['multiplier']}×'),
                  DataCell(Text('${e['store_name'] ?? 'Every store'}')),
                  DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(tooltip: 'Edit', icon: const Icon(Icons.edit_outlined), onPressed: () => _edit(context, e, reload)),
                    IconButton(
                      tooltip: 'Delete',
                      icon: const Icon(Icons.delete_outline_rounded),
                      onPressed: () async {
                        if (!await confirm(context, 'Delete ${e['name']}?', 'The forecast stops counting these days.', yes: 'Delete')) return;
                        if (!context.mounted) return;
                        await attempt(context, () => api('ops_delete_demand_event', {'p_id': e['id']}));
                        await reload();
                      },
                    ),
                  ])),
                ]),
            ],
          ),
        ]),
      );
}

class _EventDialog extends StatefulWidget {
  const _EventDialog({this.event});
  final Json? event;

  @override
  State<_EventDialog> createState() => _EventDialogState();
}

class _EventDialogState extends State<_EventDialog> {
  late final Json e = widget.event ?? {};
  late final _name = TextEditingController(text: e['name'] as String?);
  late final _times = TextEditingController(text: '${e['multiplier'] ?? 2}');
  late DateTimeRange _days = DateTimeRange(
      start: DateTime.tryParse('${e['starts_on']}') ?? DateTime.now(), end: DateTime.tryParse('${e['ends_on']}') ?? DateTime.now());
  late String? _store = e['store_id'] as String?;
  late final Future<List<Json>> _stores = api('list_stores').then(asList);

  @override
  void dispose() {
    _name.dispose();
    _times.dispose();
    super.dispose();
  }

  String _day(DateTime d) => DateFormat('yyyy-MM-dd').format(d);

  Future<void> _save() async {
    await api('ops_save_demand_event', {
      'p_id': e['id'],
      'p_name': _name.text.trim(),
      'p_starts_on': _day(_days.start),
      'p_ends_on': _day(_days.end),
      'p_multiplier': double.tryParse(_times.text.trim()),
      'p_store': _store,
    });
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.event == null ? 'Sale or festival days' : 'Edit ${e['name']}'),
        content: SizedBox(
          width: 440,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            TextField(controller: _name, maxLength: 60, decoration: const InputDecoration(labelText: 'Name, e.g. Diwali')),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Dates'),
              subtitle: Text('${DateFormat('d MMM y').format(_days.start)} to ${DateFormat('d MMM y').format(_days.end)}'),
              trailing: const Icon(Icons.date_range_rounded),
              onTap: () async {
                final r = await showDateRangePicker(
                  context: context,
                  initialDateRange: _days,
                  firstDate: DateTime.now().subtract(const Duration(days: 30)),
                  lastDate: DateTime.now().add(const Duration(days: 365)),
                );
                if (r != null) setState(() => _days = r);
              },
            ),
            TextField(
              controller: _times,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Times usual sales (0.1 to 5)'),
            ),
            const SizedBox(height: 12),
            FutureBuilder(
              future: _stores,
              builder: (context, s) => DropdownButtonFormField<String?>(
                initialValue: _store,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Store'),
                items: [
                  const DropdownMenuItem(value: null, child: Text('Every store')),
                  for (final st in s.data ?? const <Json>[])
                    DropdownMenuItem(value: st['id'] as String, child: Text('${st['code']} · ${st['name']}', overflow: TextOverflow.ellipsis)),
                ],
                onChanged: (v) => setState(() => _store = v),
              ),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          SizedBox(width: 110, child: BusyButton(onPressed: _save, child: const Text('Save'))),
        ],
      );
}
