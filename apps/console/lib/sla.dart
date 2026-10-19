import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:vestra_core/vestra_core.dart';

import 'ops.dart' show showOrder;

/// What each step means to the people who act on it. Keys match the backend's SLA steps.
const slaSteps = <String, String>{
  'payment': 'Waiting for payment',
  'rider_accept': 'Finding a rider',
  'start_picking': 'Start picking',
  'pack': 'Picking and packing',
  'pickup': 'Bag waiting for rider',
  'travel': 'On the way',
  'handover': 'At the door',
  'total': 'Confirmed to delivered',
};

/// "45 sec", "3 min", "1 h 5 min".
String duration(num? seconds) {
  if (seconds == null) return '—';
  final s = seconds.round();
  if (s < 60) return '$s sec';
  final m = (s / 60).round();
  return m < 60 ? '$m min' : '${m ~/ 60} h ${m % 60} min';
}

// Late orders -------------------------------------------------------------------

/// Every live order's current step against its time limit, worst first, plus how each step did over a period.
class LateOrdersPage extends StatefulWidget {
  const LateOrdersPage({super.key});

  @override
  State<LateOrdersPage> createState() => _LateOrdersPageState();
}

class _LateOrdersPageState extends State<LateOrdersPage> {
  int _days = 1;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Live<Json>(
      every: const Duration(seconds: 10),
      load: () async => asJson(await api('ops_sla_live')),
      builder: (context, live, _) {
        final steps = asList(live['steps']).where((s) => s['state'] != 'ok').toList();
        return PageFrame(
          title: 'Late orders',
          subtitle: 'Each step has a time limit. Refreshes every 10 seconds; store managers get a push when a limit passes.',
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                StatTile('Over the limit', '${live['breached']}', tone: (live['breached'] as num) > 0 ? c.danger : c.ok),
                StatTile('Close to the limit', '${live['at_risk']}', tone: (live['at_risk'] as num) > 0 ? c.warn : null),
                StatTile('Steps in progress', '${asList(live['steps']).length}'),
              ],
            ),
            const SizedBox(height: 20),
            TableCard(
              empty: 'Every order is moving within its limits.',
              columns: const ['Order', 'Store', 'Stuck at', 'For', 'Limit', ''],
              rows: [
                for (final s in steps)
                  DataRow(
                    onSelectChanged: (_) => showOrder(context, s['order_id'] as String),
                    cells: [
                      monoCell(context, s['order_no'] as String),
                      DataCell(Text(s['store'] as String)),
                      DataCell(Text(slaSteps[s['step']] ?? humanize(s['step'] as String))),
                      monoCell(
                        context,
                        duration(s['elapsed_s'] as num),
                        color: s['state'] == 'breached' ? c.danger : c.warn,
                      ),
                      monoCell(context, duration(s['budget_s'] as num)),
                      DataCell(
                        s['state'] == 'breached'
                            ? StatusPill('Over by ${duration((s['elapsed_s'] as num) - (s['budget_s'] as num))}', color: c.danger)
                            : StatusPill('Close', color: c.warn),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 28),
            Row(
              children: [
                const Expanded(child: SectionLabel('How each step is doing')),
                for (final (days, label) in [(1, 'Today'), (7, 'Last 7 days'), (30, 'Last 30 days')])
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: ChoiceChip(
                      label: Text(label),
                      selected: _days == days,
                      onSelected: (_) => setState(() => _days = days),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            _SlaReport(key: ValueKey(_days), days: _days),
          ],
        );
      },
    );
  }
}

class _SlaReport extends StatelessWidget {
  const _SlaReport({super.key, required this.days});
  final int days;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final day = DateFormat('yyyy-MM-dd');
    final to = DateTime.now();
    final from = to.subtract(Duration(days: days - 1));
    return Live<Json>(
      every: const Duration(minutes: 1),
      load: () async => asJson(await api('ops_sla_report', {'p_from': day.format(from), 'p_to': day.format(to)})),
      builder: (context, r, _) {
        final breaches = asJson(r['breaches']);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                StatTile('Orders', '${r['orders']}'),
                StatTile('Delivered', '${r['delivered']}'),
                StatTile(
                  'Delivered on time',
                  r['on_time_pct'] == null ? '—' : '${r['on_time_pct']}%',
                  tone: r['on_time_pct'] == null ? null : ((r['on_time_pct'] as num) >= 90 ? c.ok : c.warn),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TableCard(
              empty: 'No finished steps in this period yet.',
              columns: const ['Step', 'Orders', 'Typical', 'Slowest 10%', 'Limit', 'Within limit', 'Times over'],
              rows: [
                for (final s in asList(r['steps']))
                  DataRow(
                    cells: [
                      DataCell(Text(slaSteps[s['step']] ?? humanize(s['step'] as String))),
                      monoCell(context, '${s['count']}'),
                      monoCell(context, duration(s['p50_s'] as num?)),
                      monoCell(context, duration(s['p90_s'] as num?)),
                      monoCell(context, s['budget_s'] == null ? '—' : duration(s['budget_s'] as num)),
                      monoCell(
                        context,
                        s['within_budget_pct'] == null ? '—' : '${s['within_budget_pct']}%',
                        color: s['within_budget_pct'] == null
                            ? null
                            : ((s['within_budget_pct'] as num) >= 90 ? c.ok : c.danger),
                      ),
                      monoCell(context, '${breaches[s['step']] ?? 0}'),
                    ],
                  ),
              ],
            ),
          ],
        );
      },
    );
  }
}

// One order's timeline ------------------------------------------------------------

/// Everything that happened to one order, with who did it. Shown inside the order dialog.
const _overrides = {
  'start_picking': 'started picking',
  'packed': 'marked packed',
  'assign': 'assigned a rider',
  'unassign': 'took the rider off',
  'dispatch': 'marked dispatched',
  'arrived': 'marked arrived',
  'settle': 'settled the try-on',
  'delivered': 'marked delivered',
  'cancel': 'cancelled',
};

class OrderTimeline extends StatelessWidget {
  const OrderTimeline({super.key, required this.orderId});
  final String orderId;

  static String _label(Json e) {
    final data = asJson(e['data']);
    return switch (e['kind'] as String) {
      'placed' => 'Placed',
      'rider_offered' => 'Offered to a rider',
      'rider_passed' => data['reason'] == 'expired' ? 'Rider didn\'t answer in time' : 'Rider declined',
      'rider_assigned' => 'Rider assigned',
      'picker_assigned' => 'Picker: ${data['name'] ?? 'assigned'}',
      'picker_released' => 'Back in the picking queue',
      'ops_override' => 'Ops: ${_overrides[data['action']] ?? humanize(data['action'] as String?)} · "${data['reason']}"',
      'mode_changed' => 'Switched to ${humanize(data['to'] as String?)} delivery',
      'sla_breach' => 'Over the limit: ${slaSteps[data['step']] ?? humanize(data['step'] as String?)}',
      final k when k.startsWith('drone_') => 'Drone ${humanize(k.substring(6)).toLowerCase()}',
      final k => humanize(k),
    };
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('order_timeline', {'p_order': orderId})),
    builder: (context, events, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final e in events)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: '${clock(e['at'])}  ', style: mono(context, size: 13)),
                  TextSpan(
                    text: _label(e),
                    style: context.text.bodyMedium?.copyWith(
                      color: e['kind'] == 'sla_breach' ? context.colors.danger : e['kind'] == 'ops_override' ? context.colors.warn : null,
                    ),
                  ),
                  if (e['actor'] != null && e['kind'] != 'placed')
                    TextSpan(
                      text: '  ·  ${e['actor']}',
                      style: context.text.bodySmall?.copyWith(color: context.colors.muted),
                    ),
                ],
              ),
            ),
          ),
      ],
    ),
  );
}
