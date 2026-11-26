import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'picks.dart';

// The store's live board, its orders (move between pickers), and the picker roster. All read store_board().

Future<Json> _board() async => asJson(await api('store_board'));

bool _late(Json o) {
  final eta = parseTime(o['eta_at']);
  return eta != null && eta.isBefore(DateTime.now()) && ['confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived'].contains(o['status']);
}

String _stage(Json o) => switch (o['status']) {
      'confirmed' => o['picker'] == null ? 'Waiting for a picker' : 'With a picker',
      'picking' => 'Picking',
      'packed' => 'Packed, waiting for rider',
      _ => 'Out for delivery',
    };

const _pickerStates = {
  'online': ('Online', Icons.circle),
  'break': ('On a break', Icons.free_breakfast_outlined),
  'no_signal': ('App closed', Icons.signal_wifi_off_rounded),
  'off': ('Clocked out', Icons.circle_outlined),
};

Color _pickerColor(BuildContext context, String s) => switch (s) {
      'online' => context.colors.ok,
      'break' => context.colors.warn,
      'no_signal' => context.colors.danger,
      _ => context.colors.muted,
    };

Color _riderColor(BuildContext context, String s) => switch (s) {
      'free' => context.colors.ok,
      'sos' || 'cash_limit' => context.colors.danger,
      'offline' => context.colors.muted,
      'returning' => context.colors.warn,
      _ => context.colors.accent,
    };

/// Live board: orders by stage, pickers and riders right now, and what needs attention.
class BoardPage extends StatelessWidget {
  const BoardPage({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 5),
        topics: const {'order'},
        load: _board,
        builder: (context, b, _) {
          final c = context.colors;
          final orders = [for (final o in asList(b['orders'])) asJson(o)];
          final pickers = [for (final p in asList(b['pickers'])) asJson(p)];
          final riders = [for (final r in asList(b['riders'])) asJson(r)];
          final sla = asJson(b['sla'] ?? {});
          int count(String stage) => orders.where((o) => _stage(o) == stage).length;
          final waiting = count('Waiting for a picker');
          final online = pickers.where((p) => p['state'] == 'online').length;
          final late = orders.where(_late).length;
          final alerts = [
            if (waiting > 0 && online == 0) ('$waiting order${waiting == 1 ? '' : 's'} waiting and no picker online', c.danger),
            if (pickers.any((p) => p['state'] == 'no_signal'))
              ('${pickers.where((p) => p['state'] == 'no_signal').map((p) => p['name']).join(', ')}: app closed while clocked in', c.warn),
            if (late > 0) ('$late order${late == 1 ? '' : 's'} past the time promised to the customer', c.danger),
            if (((sla['breached'] as num?) ?? 0) > 0) ('${sla['breached']} step${sla['breached'] == 1 ? '' : 's'} over the time limit', c.warn),
            if (riders.any((r) => r['state'] == 'sos')) ('A rider sent an SOS', c.danger),
          ];
          final store = asJson(b['store']);
          return PageFrame(
            title: 'Live board',
            subtitle: '${store['code']} · ${store['open'] == true ? 'open' : 'closed'} · refreshes every 5 seconds',
            children: [
              if (alerts.isNotEmpty) ...[
                for (final (text, color) in alerts)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: color.withValues(alpha: 0.5)),
                    ),
                    child: Row(children: [
                      Icon(Icons.warning_amber_rounded, color: color),
                      const SizedBox(width: 10),
                      Expanded(child: Text(text, style: context.text.bodyMedium?.copyWith(fontWeight: FontWeight.w600))),
                    ]),
                  ),
                const SizedBox(height: 8),
              ],
              Wrap(spacing: 10, runSpacing: 10, children: [
                StatTile('Waiting for a picker', '$waiting', tone: waiting > 0 && online == 0 ? c.danger : (waiting > 0 ? c.warn : null)),
                StatTile('With a picker', '${count('With a picker')}'),
                StatTile('Picking', '${count('Picking')}', tone: c.accent),
                StatTile('Packed, waiting for rider', '${count('Packed, waiting for rider')}'),
                StatTile('Out for delivery', '${count('Out for delivery')}'),
                StatTile('Running late', '$late', tone: late > 0 ? c.danger : null),
              ]),
              const SizedBox(height: 20),
              const SectionLabel('Pickers'),
              const SizedBox(height: 8),
              if (pickers.isEmpty) Text('No pickers at this store yet.', style: context.text.bodySmall),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final p in pickers)
                  Chip(
                    avatar: Icon(_pickerStates[p['state']]?.$2 ?? Icons.circle, size: 14, color: _pickerColor(context, p['state'] as String)),
                    label: Text('${p['name']} · ${_pickerStates[p['state']]?.$1 ?? p['state']}'
                        '${asList(p['open']).isEmpty ? '' : ' · ${asList(p['open']).map((o) => o['order_no']).join(', ')}'}'),
                  ),
              ]),
              const SizedBox(height: 20),
              const SectionLabel('Riders'),
              const SizedBox(height: 8),
              if (riders.isEmpty) Text('No riders at this store yet.', style: context.text.bodySmall),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final r in riders)
                  Chip(
                    avatar: Icon(Icons.two_wheeler_rounded, size: 16, color: _riderColor(context, r['state'] as String)),
                    label: Text('${r['name']} · ${humanize(r['state'] as String)}${r['order_no'] != null ? ' · ${r['order_no']}' : ''}'),
                  ),
              ]),
            ],
          );
        },
      );
}

/// Every live order at the store, its picker and timeline; move one to another picker.
class OrdersPage extends StatelessWidget {
  const OrdersPage({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 5),
        load: _board,
        builder: (context, b, reload) {
          final c = context.colors;
          final orders = [for (final o in asList(b['orders'])) asJson(o)];
          final clockedIn = [for (final p in asList(b['pickers'])) asJson(p)].where((p) => p['state'] != 'off').toList();

          Future<void> move(Json o) async {
            final to = await showDialog<String>(
              context: context,
              builder: (context) => SimpleDialog(
                title: Text('Give ${o['order_no']} to'),
                children: [
                  for (final p in clockedIn)
                    if (p['id'] != asJson(o['picker'] ?? {})['id'])
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(context, p['id'] as String),
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.circle, size: 12, color: _pickerColor(context, p['state'] as String)),
                          title: Text(p['name'] as String),
                          subtitle: Text('${_pickerStates[p['state']]?.$1} · ${asList(p['open']).length} open'),
                        ),
                      ),
                  if (o['picker'] != null)
                    SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, ''),
                      child: const ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.undo_rounded),
                        title: Text('Back to the queue'),
                        subtitle: Text('The next free picker gets it'),
                      ),
                    ),
                ],
              ),
            );
            if (to == null || !context.mounted) return;
            await attempt(context, () => api('store_move_order', {'p_order': o['id'], 'p_picker': to.isEmpty ? null : to}));
            await reload();
          }

          return PageFrame(
            title: 'Orders',
            subtitle: 'Orders at the store right now. Tap one for its timeline; move it to another picker if needed.',
            children: [
              TableCard(
                empty: 'No orders in progress.',
                columns: const ['Order', 'Stage', 'Picker', 'Promised', 'Pieces', 'Rider', ''],
                rows: [
                  for (final o in orders)
                    DataRow(
                      onSelectChanged: (_) => showTimeline(context, o),
                      cells: [
                        DataCell(Text(o['order_no'] as String, style: mono(context, weight: FontWeight.w700))),
                        DataCell(StatusPill(_stage(o), color: o['picker'] == null && o['status'] == 'confirmed' ? c.warn : c.accent)),
                        DataCell(Text(asJson(o['picker'] ?? {})['name'] as String? ?? '—')),
                        DataCell(o['eta_at'] == null
                            ? const Text('—')
                            : Text(_late(o) ? 'Late · ${clock(o['eta_at'])}' : clock(o['eta_at']),
                                style: _late(o) ? TextStyle(color: c.danger, fontWeight: FontWeight.w700) : null)),
                        DataCell(Text('${o['items']}')),
                        DataCell(o['rider_at_store_at'] != null
                            ? Tooltip(message: '${asJson(o['rider'] ?? {})['name'] ?? 'Rider'}', child: RiderHere(since: o['rider_at_store_at']))
                            : Text(o['rider'] == null ? '—' : '${asJson(o['rider'])['name']}')),
                        DataCell(['confirmed', 'picking'].contains(o['status'])
                            ? TextButton(onPressed: () => move(o), child: const Text('Move'))
                            : const SizedBox.shrink()),
                      ],
                    ),
                ],
              ),
              if (asList(b['booked']).isNotEmpty) ...[
                const SizedBox(height: 16),
                const SectionLabel('Booked for opening'),
                TableCard(
                  columns: const ['Order', 'Comes in at', 'Pieces'],
                  rows: [
                    for (final o in asList(b['booked']))
                      DataRow(cells: [
                        DataCell(Text(o['order_no'] as String, style: mono(context, weight: FontWeight.w700))),
                        DataCell(Text(clock(o['scheduled_for']))),
                        DataCell(Text('${o['items']}')),
                      ]),
                  ],
                ),
              ],
            ],
          );
        },
      );
}

Future<void> showTimeline(BuildContext context, Json o) => showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(o['order_no'] as String),
        content: SizedBox(
          width: 420,
          child: Live<List<Json>>(
            wrap: (w) => SizedBox(height: 160, child: w),
            load: () async => [for (final e in asList(await api('order_timeline', {'p_order': o['id']}))) asJson(e)],
            builder: (context, events, _) => ListView(shrinkWrap: true, children: [
              for (final e in events)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Text(clock(e['at']), style: mono(context, size: 12)),
                  title: Text(switch (e['kind']) {
                    'picker_assigned' => 'Given to ${asJson(e['data'])['name'] ?? 'a picker'}',
                    'picker_released' => 'Back to the queue',
                    'rider_assigned' => 'Rider assigned',
                    final k => humanize(k as String),
                  }),
                  subtitle: e['actor'] == null ? null : Text('${e['actor']}'),
                ),
            ]),
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
      ),
    );

/// The picker roster: who is clocked in, on a break or gone quiet, their orders and speed today.
class PickersPage extends StatelessWidget {
  const PickersPage({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 5),
        load: _board,
        builder: (context, b, reload) {
          final pickers = [for (final p in asList(b['pickers'])) asJson(p)];
          return PageFrame(
            title: 'Pickers',
            subtitle: 'Each picker gets up to ${b['max_orders']} orders at a time. Someone whose app has been closed for 3 minutes '
                'gets no new orders, and their unstarted ones go to others. PPT is out of 100: half speed against the pick timer, '
                'half orders on time, with missed orders counted as late.',
            children: [
              TableCard(
                empty: 'No pickers at this store yet. Ask central to add them in Store access.',
                columns: const ['Picker', 'Now', 'Clocked in', 'Online today', 'Open orders', 'Packed today', 'Avg pick', 'PPT today', 'PPT week', ''],
                rows: [
                  for (final p in pickers)
                    DataRow(cells: [
                      DataCell(Text(p['name'] as String)),
                      DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(_pickerStates[p['state']]?.$2 ?? Icons.circle, size: 14, color: _pickerColor(context, p['state'] as String)),
                        const SizedBox(width: 6),
                        Text(_pickerStates[p['state']]?.$1 ?? '${p['state']}'),
                      ])),
                      DataCell(Text(p['shift_started'] == null ? '—' : '${clock(p['shift_started'])} (${since(p['shift_started'])})')),
                      DataCell(Text(mins(asJson(p['today'])['online_s'] as num?))),
                      DataCell(Text(asList(p['open']).isEmpty ? '—' : asList(p['open']).map((o) => o['order_no']).join(', '))),
                      DataCell(Text('${asJson(p['today'])['packed'] ?? 0}')),
                      DataCell(Text(mins(asJson(p['today'])['avg_pick_s'] as num?))),
                      DataCell(_Ppt(asJson(p['today'])['ppt'] as num?)),
                      DataCell(_Ppt(asJson(p['today'])['ppt_week'] as num?)),
                      DataCell(p['state'] == 'off'
                          ? const SizedBox.shrink()
                          : TextButton(
                              onPressed: () async {
                                if (!await confirm(context, 'Clock out ${p['name']}?',
                                    'Their orders not started go to other pickers.', yes: 'Clock out')) {
                                  return;
                                }
                                if (!context.mounted) return;
                                await attempt(context, () => api('store_clock_out_picker', {'p_picker': p['id']}));
                                await reload();
                              },
                              child: const Text('Clock out'),
                            )),
                    ]),
                ],
              ),
            ],
          );
        },
      );
}

/// A PPT score, coloured: 80 and up good, under 60 needs a word.
class _Ppt extends StatelessWidget {
  const _Ppt(this.score);
  final num? score;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = score;
    return Text(s == null ? '—' : '$s',
        style: mono(context, weight: FontWeight.w800, color: s == null ? c.muted : s >= 80 ? c.ok : s >= 60 ? c.warn : c.danger));
  }
}
