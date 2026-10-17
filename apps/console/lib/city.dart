import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'ops.dart';
import 'ui.dart';

// Drill-downs from the dashboard: one store's day, and riders' delivery times. Both refresh on their own.

String _ago(dynamic seconds) {
  final s = (seconds as num?)?.toInt();
  if (s == null) return '—';
  return s < 60 ? '${s}s ago' : s < 3600 ? '${s ~/ 60} min ago' : '${s ~/ 3600} h ago';
}

/// A store's day: today's orders and sales, what's late, its live orders with their promised times, its riders and
/// demand. Every number opens the orders behind it.
// [page] is the dashboard's context: dialogs sit above the console shell, so only it can open another page.
Future<void> showStore(BuildContext page, Json store) => showDialog<void>(
  context: page,
  builder: (dialogContext) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 1040, maxHeight: 820),
      child: Live<Json>(
        every: const Duration(seconds: 10),
        wrap: (w) => SizedBox(height: 260, child: w),
        load: () async {
          final r = await Future.wait([
            api('ops_orders', {'p_store': store['id'], 'p_today': true, 'p_limit': 200}),
            api('ops_orders', {'p_store': store['id'], 'p_view': 'active', 'p_limit': 200}),
            api('ops_fleet', {'p_store': store['id']}),
          ]);
          return {'today': r[0], 'active': r[1], 'fleet': r[2]};
        },
        builder: (context, d, _) {
          final c = context.colors;
          final today = [for (final o in asList(d['today'])) asJson(o)];
          final active = [for (final o in asList(d['active'])) asJson(o)];
          final fleet = asJson(d['fleet']);
          final riders = asList(fleet['riders']);
          final fleetStore = asList(fleet['stores']).firstOrNull;
          final kept = today.where((o) => o['status'] != 'cancelled').toList();
          final delivered = today.where((o) => o['delivered_at'] != null).toList();
          final minutes = [
            for (final o in delivered)
              parseTime(o['delivered_at'])!.difference(parseTime(o['placed_at'])!).inSeconds / 60,
          ];
          final avg = minutes.isEmpty ? null : minutes.reduce((a, b) => a + b) / minutes.length;
          final late = active
              .where((o) => o['eta_at'] != null && parseTime(o['eta_at'])!.isBefore(DateTime.now()) && o['status'] != 'trying_on')
              .length;
          final label = '${store['code']} · ${store['name']}';
          void orders(Json filter) {
            Navigator.pop(dialogContext);
            openPage(page, 'Orders', {'store': store['id'], 'store_label': label, ...filter});
          }

          return ListView(
            padding: const EdgeInsets.all(24),
            shrinkWrap: true,
            children: [
              Row(
                children: [
                  Expanded(child: Text(label, style: context.text.headlineSmall)),
                  store['open'] == true ? StatusPill('Open', color: c.ok) : StatusPill('Closed', color: c.muted),
                  const SizedBox(width: 8),
                  ((store['surge_fee'] as num?) ?? 0) > 0
                      ? StatusPill('High demand · +${rupees(store['surge_fee'] as num)}', color: c.warn)
                      : StatusPill('Normal demand', color: c.ok),
                  IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(dialogContext), icon: const Icon(Icons.close_rounded)),
                ],
              ),
              Text('Refreshes every 10 seconds.', style: context.text.bodySmall),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  StatTile('Orders today', '${kept.length}', onTap: () => orders({'today': true})),
                  StatTile(
                    'Sales today',
                    rupees(kept.fold<num>(0, (s, o) => s + (o['total'] as num))),
                    onTap: () => orders({'today': true}),
                  ),
                  StatTile('Delivered', '${delivered.length}', onTap: () => orders({'today': true, 'view': 'delivered'})),
                  StatTile('Avg delivery', avg == null ? '—' : '${avg.toStringAsFixed(1)} min'),
                  StatTile(
                    'Cancelled',
                    '${today.length - kept.length}',
                    tone: today.length > kept.length ? c.warn : null,
                    onTap: () => orders({'today': true, 'status': 'cancelled'}),
                  ),
                  StatTile('Running late', '$late', tone: late > 0 ? c.danger : null, onTap: () => orders({'view': 'late'})),
                  StatTile(
                    'Waiting for a rider',
                    '${fleetStore?['waiting'] ?? 0}',
                    tone: ((fleetStore?['waiting'] as num?) ?? 0) > 0 ? c.warn : null,
                    onTap: () => orders({'view': 'unassigned'}),
                  ),
                  StatTile(
                    'Riders free / online',
                    '${store['riders_free'] ?? '–'} / ${store['riders_online'] ?? '–'}',
                    onTap: () {
                      Navigator.pop(dialogContext);
                      openPage(page, 'Fleet map');
                    },
                  ),
                ],
              ),
              const SizedBox(height: 22),
              const SectionLabel('Live orders'),
              const SizedBox(height: 8),
              TableCard(
                empty: 'Nothing in progress right now.',
                columns: const ['Order', 'Status', 'Rider', 'Promised', 'Placed', 'Total'],
                rows: [
                  for (final o in active)
                    DataRow(
                      onSelectChanged: (_) => showOrder(context, o['id'] as String),
                      cells: [
                        monoCell(context, o['order_no'] as String),
                        DataCell(StatusPill(humanize(o['status'] as String))),
                        DataCell(Text(o['rider'] as String? ?? 'No rider yet',
                            style: o['rider'] == null ? TextStyle(color: c.warn) : null)),
                        DataCell(_promised(context, o)),
                        DataCell(Text(dayAndTime(o['placed_at']))),
                        monoCell(context, rupees(o['total'] as num)),
                      ],
                    ),
                ],
              ),
              const SizedBox(height: 22),
              const SectionLabel('Riders'),
              const SizedBox(height: 8),
              TableCard(
                empty: 'No riders at this store yet.',
                columns: const ['Rider', 'Now', 'Order', 'From store', 'Last seen', 'Today'],
                rows: [
                  for (final r in riders)
                    DataRow(
                      cells: [
                        DataCell(Text(r['name'] as String? ?? 'Rider')),
                        DataCell(StatusPill(
                          humanize(r['state'] as String),
                          color: switch (r['state']) {
                            'idle' => c.ok,
                            'sos' || 'cash_limit' => c.danger,
                            'offline' || 'no_signal' => c.muted,
                            _ => c.accent,
                          },
                        )),
                        monoCell(context, r['order_no'] as String? ?? '—'),
                        monoCell(context, r['from_store_m'] == null ? '—' : '${r['from_store_m']} m'),
                        DataCell(Text(_ago(r['seen_s']))),
                        monoCell(context, '${r['done_today'] ?? 0} done'),
                      ],
                    ),
                ],
              ),
            ],
          );
        },
      ),
    ),
  ),
);

Widget _promised(BuildContext context, Json o) {
  final eta = parseTime(o['eta_at']);
  if (eta == null) return const Text('—');
  final left = eta.difference(DateTime.now()).inMinutes;
  return left >= 0
      ? Text('${clock(o['eta_at'])} · $left min left')
      : Text('Late by ${-left} min', style: TextStyle(color: context.colors.danger, fontWeight: FontWeight.w700));
}

/// Riders' delivery times: deliveries, how long they take, who's late and who's skipping. Worst first.
Future<void> showRiderTimes(BuildContext context) => showDialog<void>(
  context: context,
  builder: (dialogContext) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 1100, maxHeight: 800),
      child: const _RiderTimes(),
    ),
  ),
);

class _RiderTimes extends StatefulWidget {
  const _RiderTimes();

  @override
  State<_RiderTimes> createState() => _RiderTimesState();
}

class _RiderTimesState extends State<_RiderTimes> {
  int _days = 1;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey(_days),
    every: const Duration(seconds: 30),
    wrap: (w) => SizedBox(height: 260, child: w),
    load: () async => [for (final r in asList(await api('ops_rider_times', {'p_days': _days}))) asJson(r)],
    builder: (context, riders, _) {
      final c = context.colors;
      String min(dynamic v) => v == null ? '—' : '$v min';
      return ListView(
        padding: const EdgeInsets.all(24),
        shrinkWrap: true,
        children: [
          Row(
            children: [
              Expanded(child: Text('Delivery times by rider', style: context.text.headlineSmall)),
              for (final (days, label) in [(1, 'Today'), (7, '7 days'), (30, '30 days')])
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: ChoiceChip(label: Text(label), selected: _days == days, onSelected: (_) => setState(() => _days = days)),
                ),
              IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
            ],
          ),
          Text(
            'Order to door: placed to delivered. Ride: pickup to delivered. Pickup: accepting to pickup. '
            'Late: delivered after the time promised to the customer.',
            style: context.text.bodySmall,
          ),
          const SizedBox(height: 14),
          TableCard(
            empty: 'No approved riders yet.',
            columns: const ['Rider', 'Store', 'Deliveries', 'Order to door', 'Ride', 'Pickup', 'Late', 'On time', 'Skips', 'Late now'],
            rows: [
              for (final r in riders)
                DataRow(
                  cells: [
                    DataCell(Text('${r['name']}${r['fleet'] == '3pl' ? ' · 3PL' : ''}')),
                    DataCell(Text(r['store'] as String? ?? '—')),
                    monoCell(context, '${r['deliveries']}'),
                    monoCell(context, min(r['avg_total_min'])),
                    monoCell(context, min(r['avg_ride_min'])),
                    monoCell(context, min(r['avg_pickup_min'])),
                    monoCell(context, '${r['late']}', color: (r['late'] as num) > 0 ? c.danger : null),
                    DataCell(
                      (r['deliveries'] as num) == 0
                          ? const Text('—')
                          : StatusPill(
                              '${(100 * (1 - (r['late'] as num) / (r['deliveries'] as num))).round()}%',
                              color: (r['late'] as num) == 0 ? c.ok : (r['late'] as num) / (r['deliveries'] as num) > 0.2 ? c.danger : c.warn,
                            ),
                    ),
                    monoCell(context, '${r['skips']}', color: (r['skips'] as num) > 3 ? c.danger : null),
                    DataCell(
                      r['late_now'] == null
                          ? const Text('—')
                          : StatusPill(r['late_now'] as String, color: c.danger),
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}
