import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'picks.dart';

// The store's riders, for the fleet coordinator (and, to look, assistant managers and the manager). These call the
// console's rider functions, which give a store person only their own store's riders and allow only their role's
// steps. The cash page is copied from the partner app's store mode, which goes when Store Console replaces it.

(String, Color) _state(BuildContext context, String s) {
  final c = context.colors;
  return switch (s) {
    'sos' => ('SOS', c.danger),
    'idle' => ('Free at store', c.ok),
    'offered' => ('Order offered', c.warn),
    'to_store' => ('Going to pick up', c.drone),
    'delivering' => ('Delivering', c.accent),
    'cash_limit' => ('Cash limit, no orders', c.danger),
    'returning' => ('Returning', const Color(0xFF7A6FF0)),
    'no_signal' => ('No signal', c.muted),
    _ => ('Offline', c.line),
  };
}

const _stateOrder = ['sos', 'idle', 'offered', 'to_store', 'delivering', 'cash_limit', 'returning', 'no_signal', 'offline'];

/// Riders now: SOS alerts, orders waiting for a rider, and each rider's state, order, cash and skips.
class RidersPage extends StatelessWidget {
  const RidersPage({super.key, required this.role});
  final String role;

  bool get _fleet => role == 'fleet_coordinator';
  bool get _assigns => _fleet || role == 'store_manager';

  @override
  Widget build(BuildContext context) => Live<(Json, Json, Json)>(
        every: const Duration(seconds: 10),
        load: () async => (asJson(await api('ops_fleet')), asJson(await api('store_board')), asJson(await api('ops_rider_skips'))),
        builder: (context, data, reload) {
          final (fleet, board, skips) = data;
          final c = context.colors;
          final riders = [for (final r in asList(fleet['riders'])) asJson(r)]
            ..sort((a, b) => _stateOrder.indexOf(a['state'] as String).compareTo(_stateOrder.indexOf(b['state'] as String)));
          final incidents = [for (final i in asList(fleet['incidents'])) asJson(i)].where((i) => i['status'] != 'resolved').toList();
          final skipsBy = {for (final r in asList(skips['riders'])) r['user_id']: asJson(r)};
          final counts = asJson(fleet['counts']);
          final orders = [for (final o in asList(board['orders'])) asJson(o)]
              .where((o) => o['delivery_mode'] == 'rider' && ['confirmed', 'picking', 'packed'].contains(o['status']))
              .toList();

          Future<void> act(Json o, String action, [String? rider]) async {
            final reason = await askText(context, action == 'assign' ? 'Why give ${o['order_no']} by hand?' : 'Why take the rider off ${o['order_no']}?',
                hint: 'Goes into the order\'s timeline');
            if (reason == null || reason.trim().length < 3 || !context.mounted) return;
            await attempt(context, () => api('ops_order_action', {
                  'p_order': o['id'], 'p_action': action, 'p_reason': reason.trim(),
                  'p': {'rider_id': ?rider},
                }));
            await reload();
          }

          Future<void> assign(Json o) async {
            final free = riders.where((r) => ['idle', 'returning', 'offered'].contains(r['state'])).toList();
            final pick = await showDialog<String>(
              context: context,
              builder: (context) => SimpleDialog(title: Text('Give ${o['order_no']} to'), children: [
                if (free.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('No rider is free right now.')),
                for (final r in free)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, r['user_id'] as String),
                    child: Text('${r['name']} · ${_state(context, r['state'] as String).$1}'),
                  ),
              ]),
            );
            if (pick != null && context.mounted) await act(o, 'assign', pick);
          }

          return PageFrame(
            title: 'Riders',
            subtitle: '${riders.where((r) => r['state'] != 'offline').length} of ${riders.length} riders online · refreshes every 10 seconds',
            children: [
              for (final i in incidents)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: c.danger.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: c.danger.withValues(alpha: 0.6)),
                  ),
                  child: Row(children: [
                    Icon(Icons.sos_rounded, color: c.danger),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('${i['rider']} · ${humanize(i['kind'] as String)} · ${mins(i['age_s'] as num)} ago',
                            style: context.text.titleSmall),
                        Text([
                          if (i['note'] != null) i['note'],
                          'phone ${i['phone']}',
                          if (i['order_no'] != null) 'order ${i['order_no']}',
                          if (i['rider_safe_at'] != null) 'rider says they\'re safe',
                          if (i['acknowledged_by'] != null) '${i['acknowledged_by']} is on it',
                        ].join(' · '), style: context.text.bodySmall),
                      ]),
                    ),
                    if (_fleet && i['status'] == 'open')
                      FilledButton(
                        style: FilledButton.styleFrom(backgroundColor: c.danger),
                        onPressed: () async {
                          await attempt(context, () => api('ops_ack_incident', {'p_incident': i['id']}));
                          await reload();
                        },
                        child: const Text('I\'m on it'),
                      ),
                  ]),
                ),
              if (incidents.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text('Call the rider first. Vestra\'s SOS desk closes the alert.', style: context.text.bodySmall),
                ),
              Wrap(spacing: 10, runSpacing: 10, children: [
                for (final s in _stateOrder.where((s) => (counts[s] ?? 0) != 0))
                  StatTile(_state(context, s).$1, '${counts[s]}', tone: _state(context, s).$2),
              ]),
              const SizedBox(height: 20),
              const SectionLabel('Orders going by rider'),
              const SizedBox(height: 8),
              if (orders.isEmpty) Text('No orders waiting for a rider.', style: context.text.bodySmall),
              for (final o in orders)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    title: Text(o['order_no'] as String, style: mono(context, weight: FontWeight.w700)),
                    subtitle: Text('${humanize(o['status'] as String)} · '
                        '${o['rider'] == null ? 'no rider yet' : '${o['rider']['name']} (${humanize(o['rider']['status'] as String)})'}'),
                    trailing: !_assigns
                        ? null
                        : Wrap(spacing: 4, children: [
                            TextButton(onPressed: () => assign(o), child: Text(o['rider'] == null ? 'Give a rider' : 'Move')),
                            if (o['rider'] != null) TextButton(onPressed: () => act(o, 'unassign'), child: const Text('Take off')),
                          ]),
                  ),
                ),
              const SizedBox(height: 20),
              const SectionLabel('Riders'),
              const SizedBox(height: 8),
              for (final r in riders)
                Builder(builder: (context) {
                  final (label, color) = _state(context, r['state'] as String);
                  final sk = skipsBy[r['user_id']];
                  return Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: Icon(Icons.two_wheeler_rounded, color: color),
                      title: Row(children: [
                        Flexible(child: Text(r['name'] as String? ?? 'Rider', style: context.text.titleSmall)),
                        const SizedBox(width: 8),
                        StatusPill(label, color: color),
                      ]),
                      subtitle: Text([
                        if (r['order_no'] != null) r['order_no'],
                        '${r['done_today']} delivered today',
                        if ((r['cash_held'] as num) > 0) '${rupees(r['cash_held'] as num)} cash',
                        if (sk != null && (sk['skips'] as num) > 0) '${sk['skips']} skips${sk['over'] == true ? ', bonuses off' : ''}',
                        if (r['vehicle_no'] != null) r['vehicle_no'],
                      ].join(' · ')),
                      trailing: !_fleet
                          ? null
                          : Wrap(spacing: 4, children: [
                              if (r['state'] == 'returning')
                                TextButton(
                                  onPressed: () async {
                                    await attempt(context, () => api('store_rider_back', {'p_rider': r['user_id']}));
                                    await reload();
                                  },
                                  child: const Text('Back at store'),
                                ),
                              if (sk != null && (sk['skips'] as num) > 0)
                                TextButton(
                                  onPressed: () async {
                                    if (!await confirm(context, 'Clear ${r['name']}\'s skips?',
                                        'Their skip count goes back to 0 and bonuses come back for today.')) {
                                      return;
                                    }
                                    if (!context.mounted) return;
                                    await attempt(context, () => api('ops_waive_skips', {'p_rider': r['user_id']}));
                                    await reload();
                                  },
                                  child: const Text('Clear skips'),
                                ),
                            ]),
                    ),
                  );
                }),
            ],
          );
        },
      );
}

/// Riders of this store holding cash from pay-at-door orders. Count what they hand in, then record it here.
class RiderCashPage extends StatelessWidget {
  const RiderCashPage({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 10),
        load: () async => asList(await api('store_rider_cash')).map(asJson).toList(),
        builder: (context, riders, reload) => PageFrame(
          title: 'Rider cash',
          subtitle: 'Count what a rider hands in, then record it here',
          children: [
            if (riders.isEmpty) Text('No rider holds cash right now.', style: context.text.bodySmall),
            for (final r in riders)
              Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Flexible(child: Text(r['name'] as String, style: context.text.titleMedium)),
                          if (r['blocked'] == true) ...[
                            const SizedBox(width: 8),
                            StatusPill('Over limit', color: context.colors.danger),
                          ],
                        ]),
                        Text('Phone ending ${r['phone_last4']} · limit ${rupees(r['limit'] as num)}', style: context.text.bodySmall),
                        const SizedBox(height: 4),
                        Text(rupees(r['held'] as num), style: mono(context, size: 22, weight: FontWeight.w800)),
                      ]),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size(110, 48)),
                      onPressed: () => _take(context, r, reload),
                      child: const Text('Take cash'),
                    ),
                  ]),
                ),
              ),
          ],
        ),
      );

  static Future<void> _take(BuildContext context, Json r, Future<void> Function() reload) async {
    final held = r['held'] as num;
    final text = TextEditingController(text: (held / 100).toStringAsFixed(held % 100 == 0 ? 0 : 2));
    final rupeesIn = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Cash from ${r['name']}'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('They hold ${rupees(held)}. Count the notes, then enter what you received.'),
          const SizedBox(height: 12),
          TextField(
            controller: text,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(prefixText: '₹ ', labelText: 'Amount received'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, text.text), child: const Text('Record')),
        ],
      ),
    ).whenComplete(text.dispose);
    final amount = double.tryParse(rupeesIn?.trim() ?? '');
    if (amount == null || !context.mounted) return;
    final left = await attempt(context, () async => asJson(await api('store_take_cash', {
          'p_rider': r['user_id'],
          'p_amount': (amount * 100).round(),
        })));
    if (left != null && context.mounted) showNote(context, 'Recorded. ${r['name']} now holds ${rupees(left['held'] as num)}.');
    await reload();
  }
}
