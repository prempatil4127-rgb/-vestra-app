import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';

import 'picks.dart';
import 'save_file.dart';

// Store reports for a date range: orders and sales by day, SLA by step, pickers, stock accuracy, and riders. Fleet
// coordinators get the riders part (the server decides). Everything shown can be exported as one CSV file.

String _d(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
String _rs(dynamic paise) => ((paise as num?) ?? 0) == 0 ? '₹0' : rupees(paise as num);
String _min(dynamic m) => m == null ? '—' : '$m min';

class ReportsPage extends StatefulWidget {
  const ReportsPage({super.key, required this.storeName});
  final String storeName;

  @override
  State<ReportsPage> createState() => _ReportsPageState();
}

class _ReportsPageState extends State<ReportsPage> {
  late DateTimeRange _range = _preset('Today');
  String _label = 'Today';

  void _show(DateTimeRange r, String label) => setState(() {
        _range = r;
        _label = label;
      });

  static DateTimeRange _preset(String p) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return switch (p) {
      'Yesterday' => DateTimeRange(start: today.subtract(const Duration(days: 1)), end: today.subtract(const Duration(days: 1))),
      'Last 7 days' => DateTimeRange(start: today.subtract(const Duration(days: 6)), end: today),
      'Last 30 days' => DateTimeRange(start: today.subtract(const Duration(days: 29)), end: today),
      'This month' => DateTimeRange(start: DateTime(now.year, now.month), end: today),
      _ => DateTimeRange(start: today, end: today),
    };
  }

  Future<void> _pickRange() async {
    final now = DateTime.now();
    final r = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 1),
      lastDate: now,
      initialDateRange: _range,
      helpText: 'Up to three months',
    );
    if (r == null) return;
    if (r.end.difference(r.start).inDays > 92) {
      if (mounted) showNote(context, 'Pick up to three months.');
      return;
    }
    _show(r, '${_d(r.start)} to ${_d(r.end)}');
  }

  String _csv(Json r) {
    String cell(Object? v) {
      final s = '${v ?? ''}';
      return s.contains(RegExp(r'[",\n]')) ? '"${s.replaceAll('"', '""')}"' : s;
    }

    final rows = <List<Object?>>[
      ['Vestra store report', widget.storeName, '${r['from']} to ${r['to']}'],
      [],
    ];
    String rs(dynamic p) => (((p as num?) ?? 0) / 100).toStringAsFixed(2);
    if (r['summary'] != null) {
      final s = asJson(r['summary']);
      rows.addAll([
        ['Summary'],
        ['Orders', s['orders']], ['Delivered', s['delivered']], ['Cancelled', s['cancelled']],
        ['Sales (Rs)', rs(s['sales'])], ['Average order (Rs)', rs(s['avg_order'])],
        ['On time %', s['on_time_pct']], ['Delivered late', s['late']],
        [],
        ['Day', 'Orders', 'Delivered', 'Cancelled', 'Sales (Rs)', 'Delivered late'],
        for (final d in asList(r['days'])) [d['day'], d['orders'], d['delivered'], d['cancelled'], rs(d['sales']), d['late']],
        [],
        ['SLA step', 'Orders', 'Median (s)', '90th percentile (s)', 'Limit (s)', 'Within limit %'],
        for (final x in asList(asJson(r['sla'])['steps'])) [x['step'], x['count'], x['p50_s'], x['p90_s'], x['budget_s'], x['within_budget_pct']],
        [],
        ['Picker', 'Orders packed', 'Average pick (s)'],
        for (final p in asList(r['pickers'])) [p['name'], p['packed'], p['avg_pick_s']],
        [],
        ['Stock', 'Shelves counted', 'Items counted', 'Matched first time', 'Pieces adjusted'],
        (() {
          final st = asJson(r['stock']);
          return ['', st['shelves_counted'], st['lines'], st['matched'], st['pieces_adjusted']];
        })(),
        [],
      ]);
    }
    rows.addAll([
      ['Rider', 'Phone', 'Deliveries', 'Avg order to door (min)', 'Avg ride (min)', 'Late', 'Skips', 'Cash collected (Rs)', 'Cash deposited (Rs)'],
      for (final x in asList(r['riders']))
        [x['name'], x['phone'], x['deliveries'], x['avg_total_min'], x['avg_ride_min'], x['late'], x['skips'], rs(x['cash_collected']), rs(x['cash_deposited'])],
    ]);
    return rows.map((r) => r.map(cell).join(',')).join('\r\n');
  }

  Future<void> _export(Json r) async {
    final text = _csv(r);
    final name = 'vestra-${widget.storeName.toLowerCase().replaceAll(' ', '-')}-${r['from']}-to-${r['to']}.csv';
    if (await saveTextFile(name, text, 'text/csv')) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) showNote(context, 'Report copied. Paste it into a spreadsheet.');
  }

  @override
  Widget build(BuildContext context) => Live<Json>(
        key: ValueKey(_range),
        load: () async => asJson(await api('store_report', {'p_from': _d(_range.start), 'p_to': _d(_range.end)})),
        builder: (context, r, _) {
          final c = context.colors;
          final s = r['summary'] == null ? null : asJson(r['summary']);
          final riders = [for (final x in asList(r['riders'])) asJson(x)];
          return PageFrame(
            title: 'Reports',
            subtitle: '${widget.storeName} · $_label',
            actions: [
              for (final p in ['Today', 'Yesterday', 'Last 7 days', 'Last 30 days', 'This month'])
                ChoiceChip(label: Text(p), selected: _label == p, onSelected: (_) => _show(_preset(p), p)),
              OutlinedButton.icon(onPressed: _pickRange, icon: const Icon(Icons.date_range_rounded, size: 18), label: const Text('Dates')),
              FilledButton.icon(onPressed: () => _export(r), icon: const Icon(Icons.download_rounded, size: 18), label: const Text('Export CSV')),
            ],
            children: [
              if (s != null) ...[
                Wrap(spacing: 10, runSpacing: 10, children: [
                  StatTile('Orders', '${s['orders']}'),
                  StatTile('Delivered', '${s['delivered']}', tone: c.ok),
                  StatTile('Cancelled', '${s['cancelled']}', tone: ((s['cancelled'] as num?) ?? 0) > 0 ? c.warn : null),
                  StatTile('Sales', _rs(s['sales']), tone: c.accent),
                  StatTile('Average order', _rs(s['avg_order'])),
                  StatTile('On time', s['on_time_pct'] == null ? '—' : '${s['on_time_pct']}%',
                      tone: ((s['on_time_pct'] as num?) ?? 100) >= 90 ? c.ok : c.danger),
                  StatTile('Delivered late', '${s['late']}', tone: ((s['late'] as num?) ?? 0) > 0 ? c.danger : null),
                ]),
                const SizedBox(height: 22),
                const SectionLabel('By day'),
                const SizedBox(height: 8),
                TableCard(columns: const ['Day', 'Orders', 'Delivered', 'Cancelled', 'Sales', 'Late'], empty: 'No orders in these dates.', rows: [
                  for (final d in asList(r['days']))
                    DataRow(cells: [
                      monoCell(context, '${d['day']}'),
                      DataCell(Text('${d['orders']}')),
                      DataCell(Text('${d['delivered']}')),
                      DataCell(Text('${d['cancelled']}')),
                      DataCell(Text(_rs(d['sales']))),
                      DataCell(Text('${d['late']}', style: TextStyle(color: ((d['late'] as num?) ?? 0) > 0 ? c.danger : null))),
                    ]),
                ]),
                const SizedBox(height: 22),
                const SectionLabel('Time per step (SLA)'),
                const SizedBox(height: 8),
                TableCard(columns: const ['Step', 'Orders', 'Median', '90% within', 'Limit', 'Within limit'], empty: 'No steps timed yet.', rows: [
                  for (final x in asList(asJson(r['sla'])['steps']))
                    DataRow(cells: [
                      DataCell(Text(humanize(x['step'] as String? ?? ''))),
                      DataCell(Text('${x['count']}')),
                      DataCell(Text(mins(x['p50_s'] as num?))),
                      DataCell(Text(mins(x['p90_s'] as num?))),
                      DataCell(Text(x['budget_s'] == null ? '—' : mins(x['budget_s'] as num))),
                      DataCell(Text(x['within_budget_pct'] == null ? '—' : '${x['within_budget_pct']}%',
                          style: TextStyle(color: ((x['within_budget_pct'] as num?) ?? 100) < 90 ? c.danger : c.ok))),
                    ]),
                ]),
                const SizedBox(height: 22),
                LayoutBuilder(builder: (context, box) {
                  final pickers = TableCard(columns: const ['Picker', 'Packed', 'Avg pick'], empty: 'No orders packed.', rows: [
                    for (final p in asList(r['pickers']))
                      DataRow(cells: [
                        DataCell(Text('${p['name']}')),
                        DataCell(Text('${p['packed']}')),
                        DataCell(Text(mins(p['avg_pick_s'] as num?))),
                      ]),
                  ]);
                  final st = asJson(r['stock']);
                  final lines = (st['lines'] as num?) ?? 0;
                  final stock = Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
                    child: Wrap(spacing: 10, runSpacing: 10, children: [
                      StatTile('Shelves counted', '${st['shelves_counted']}'),
                      StatTile('Counts matched', lines == 0 ? '—' : '${(((st['matched'] as num?) ?? 0) * 100 / lines).round()}%'),
                      StatTile('Pieces adjusted', '${st['pieces_adjusted']}', tone: ((st['pieces_adjusted'] as num?) ?? 0) > 0 ? c.warn : null),
                    ]),
                  );
                  final left = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    const SectionLabel('Pickers'), const SizedBox(height: 8), pickers]);
                  final right = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    const SectionLabel('Stock accuracy'), const SizedBox(height: 8), stock]);
                  return box.maxWidth >= 900
                      ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Expanded(child: left), const SizedBox(width: 16), Expanded(child: right)])
                      : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [left, const SizedBox(height: 22), right]);
                }),
                const SizedBox(height: 22),
              ],
              SectionLabel('Riders · ${riders.length}'),
              const SizedBox(height: 8),
              TableCard(
                columns: const ['Rider', 'Deliveries', 'Order to door', 'Ride', 'Late', 'Skips', 'Cash collected', 'Cash deposited'],
                empty: 'No riders at this store.',
                rows: [
                  for (final x in riders)
                    DataRow(cells: [
                      DataCell(Text('${x['name']}')),
                      DataCell(Text('${x['deliveries']}')),
                      DataCell(Text(_min(x['avg_total_min']))),
                      DataCell(Text(_min(x['avg_ride_min']))),
                      DataCell(Text('${x['late']}', style: TextStyle(color: ((x['late'] as num?) ?? 0) > 0 ? c.danger : null))),
                      DataCell(Text('${x['skips']}')),
                      DataCell(Text(_rs(x['cash_collected']))),
                      DataCell(Text(_rs(x['cash_deposited']))),
                    ]),
                ],
              ),
            ],
          );
        },
      );
}
