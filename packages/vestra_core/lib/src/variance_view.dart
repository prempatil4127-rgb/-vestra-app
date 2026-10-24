import 'package:flutter/material.dart';

import 'api.dart';
import 'format.dart';
import 'shell.dart';
import 'theme.dart';
import 'tickets_view.dart';
import 'widgets.dart';

// One variance as Store Console and Vestra Console show it: items with photos, history, any charge, and the
// decisions the viewer may take. The server checks every decision again.

const varianceSources = {
  'cycle_count': 'Cycle count',
  'shelf_damage': 'Damaged on shelf',
  'picker_damage': 'Picker damage',
  'rider_damage': 'Rider damage',
  'receiving_damage': 'Damaged at receiving',
  'return_write_off': 'Return written off',
  'missing_at_pick': 'Missing at pick',
  'shelf_excess': 'Extra on shelf',
};

const varianceStatuses = {
  'pending': 'Waiting',
  'auto_approved': 'Auto-approved',
  'approved': 'Approved',
  'declined': 'Declined',
  'reversed': 'Reversed',
};

Color varianceStatusColor(BuildContext context, String s) {
  final c = context.colors;
  return switch (s) { 'pending' => c.warn, 'approved' => c.accent, 'declined' => c.danger, 'auto_approved' => c.ok, _ => c.muted };
}

/// A variance's loss and gain, stacked, for list rows.
class VarianceAmounts extends StatelessWidget {
  const VarianceAmounts({super.key, required this.v});
  final Json v;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loss = (v['loss_pieces'] as num).toInt();
    final gain = (v['gain_pieces'] as num).toInt();
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
      if (loss > 0) Text('-$loss · ${rupees(v['loss_value'] as num)}', style: mono(context, weight: FontWeight.w700, color: c.danger)),
      if (gain > 0) Text('+$gain · ${rupees(v['gain_value'] as num)}', style: mono(context, weight: FontWeight.w700, color: c.ok)),
      if (loss == 0 && gain == 0) Text('No difference', style: context.text.bodySmall),
    ]);
  }
}

/// One variance and its tickets. [central] is Vestra Console: it decides through the ops functions and can also
/// reverse an approved count or damage. [onRaiseTicket] (Store Console) opens the ticket form for this variance.
class VarianceScreen extends StatefulWidget {
  const VarianceScreen({super.key, required this.id, this.central = false, this.onRaiseTicket});
  final String id;
  final bool central;
  final Future<void> Function(Json variance)? onRaiseTicket;

  @override
  State<VarianceScreen> createState() => _VarianceScreenState();
}

class _VarianceScreenState extends State<VarianceScreen> {
  late Future<Json> _v = _load();

  Future<Json> _load() async => asJson(await api(widget.central ? 'ops_variance' : 'store_variance', {'p_variance': widget.id}));

  Future<void> _run(String fn, Json args) async {
    final r = await attempt(context, () => api(fn, args));
    if (r != null && mounted) setState(() => _v = _load());
  }

  Future<void> _decide(Json v, String action) async {
    String? note;
    if (action == 'decline') {
      note = (await askText(context, 'Why decline? Stock stays as it is.'))?.trim();
      if (note == null || note.isEmpty || !mounted) return;
    }
    await _run(widget.central ? 'ops_variance_decide' : 'store_variance_decide',
        {'p_variance': widget.id, 'p_action': action, 'p_note': note});
  }

  Future<void> _reverse() async {
    final why = (await askText(context, 'Why reverse? Stock goes back and its tickets close.'))?.trim();
    if (why == null || why.isEmpty || !mounted) return;
    await _run('ops_variance_reverse', {'p_variance': widget.id, 'p_note': why});
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Json>(
        future: _v,
        builder: (context, snap) {
          final c = context.colors;
          final v = snap.data;
          final tickets = asList(v?['tickets']);
          return Scaffold(
            appBar: AppBar(title: Text(v == null ? 'Variance' : '${v['code']} · ${varianceSources[v['source']] ?? v['source']}')),
            body: snap.hasError
                ? MessagePanel(icon: Icons.block_rounded, title: 'Can\'t open this variance', body: '${snap.error}',
                    action: 'Back', onAction: () => Navigator.pop(context))
                : v == null
                    ? const Loader()
                    : ListView(padding: const EdgeInsets.all(16), children: [
                        Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
                          StatusPill(varianceStatuses[v['status']] ?? '${v['status']}',
                              color: varianceStatusColor(context, v['status'] as String)),
                          if (widget.central && v['store'] != null)
                            Text('${asJson(v['store'])['code']} · ${asJson(v['store'])['name']}', style: context.text.bodyMedium),
                          if (v['shelf'] != null) Text('Shelf ${v['shelf']}', style: mono(context, weight: FontWeight.w700)),
                          if (v['count_code'] != null) Text('${v['count_code']}', style: mono(context)),
                        ]),
                        const SizedBox(height: 12),
                        Wrap(spacing: 10, runSpacing: 10, children: [
                          StatTile('Loss', '-${v['loss_pieces']} pc · ${rupees(v['loss_value'] as num)}',
                              tone: (v['loss_pieces'] as num) > 0 ? c.danger : null),
                          StatTile('Gain', '+${v['gain_pieces']} pc · ${rupees(v['gain_value'] as num)}',
                              tone: (v['gain_pieces'] as num) > 0 ? c.ok : null),
                          StatTile('Cost of the loss', rupees(v['loss_cost'] as num)),
                        ]),
                        if (v['note'] != null) ...[
                          const SizedBox(height: 10),
                          Text('${v['note']}', style: context.text.bodyMedium),
                        ],
                        if (v['status'] == 'pending' && v['source'] == 'missing_at_pick') ...[
                          const SizedBox(height: 14),
                          Text('The shelf\'s next cycle count settles this.', style: context.text.bodySmall),
                        ],
                        if (v['status'] == 'pending' && v['source'] != 'missing_at_pick') ...[
                          const SizedBox(height: 14),
                          Wrap(spacing: 8, runSpacing: 8, children: [
                            FilledButton(onPressed: () => _decide(v, 'approve'), child: const Text('Approve, change stock')),
                            OutlinedButton(
                              onPressed: () => _decide(v, 'decline'),
                              style: OutlinedButton.styleFrom(foregroundColor: c.danger),
                              child: const Text('Decline, keep stock'),
                            ),
                            if (v['source'] == 'cycle_count')
                              TextButton(onPressed: () => _decide(v, 'count_again'), child: const Text('Count again')),
                          ]),
                        ],
                        if (widget.central && v['status'] == 'approved' &&
                            const {'cycle_count', 'shelf_damage', 'picker_damage', 'rider_damage'}.contains(v['source'])) ...[
                          const SizedBox(height: 14),
                          OutlinedButton.icon(onPressed: _reverse, icon: const Icon(Icons.undo_rounded), label: const Text('Reverse')),
                        ],
                        if (tickets.isNotEmpty || (widget.onRaiseTicket != null && v['can_raise_ticket'] == true)) ...[
                          const SizedBox(height: 20),
                          const SectionLabel('Tickets'),
                          const SizedBox(height: 8),
                          for (final t in tickets) TicketCard(t: t),
                          if (widget.onRaiseTicket != null && v['can_raise_ticket'] == true)
                            Align(
                              alignment: Alignment.centerLeft,
                              child: OutlinedButton.icon(
                                onPressed: () async {
                                  await widget.onRaiseTicket!(v);
                                  if (mounted) setState(() => _v = _load());
                                },
                                icon: const Icon(Icons.confirmation_number_outlined),
                                label: const Text('Raise a ticket'),
                              ),
                            ),
                        ],
                        const SizedBox(height: 20),
                        const SectionLabel('Items'),
                        const SizedBox(height: 8),
                        for (final l in asList(v['lines']).map(asJson))
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(12)),
                            child: Row(children: [
                              SizedBox(
                                width: 36,
                                height: 46,
                                child: ProductSwatch(hex: l['colour_hex'] as String?, category: l['category_slug'] as String?,
                                    image: l['image'] as String?, radius: 6),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Text('${l['title']} · ${l['size']} · ${l['colour']}', style: context.text.titleSmall),
                                  Text('${l['sku_code']} · system ${l['expected']} · found ${l['counted']}', style: context.text.bodySmall),
                                ]),
                              ),
                              Text('${(l['change'] as num) > 0 ? '+' : ''}${l['change']}',
                                  style: mono(context, size: 16, weight: FontWeight.w800,
                                      color: (l['change'] as num) < 0 ? c.danger : (l['change'] as num) > 0 ? c.ok : c.muted)),
                            ]),
                          ),
                        const SizedBox(height: 20),
                        const SectionLabel('History'),
                        const SizedBox(height: 8),
                        for (final e in asList(v['events']).map(asJson))
                          ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(switch (e['kind']) {
                              'approved' || 'auto_approved' => Icons.check_circle_outline_rounded,
                              'declined' => Icons.cancel_outlined,
                              'charged' => Icons.currency_rupee_rounded,
                              'count_again' || 'recounted' => Icons.replay_rounded,
                              'reversed' => Icons.undo_rounded,
                              'disputed' || 'replied' => Icons.gavel_rounded,
                              'case_raised' => Icons.report_outlined,
                              'genuine' => Icons.currency_rupee_rounded,
                              'not_genuine' || 'waived' => Icons.money_off_rounded,
                              _ => Icons.flag_outlined,
                            }),
                            title: Text('${humanize(e['kind'] as String)}${e['by'] != null ? ' by ${e['by']}' : ''}'),
                            subtitle: Text([dayAndTime(e['at']), if (e['note'] != null) '${e['note']}'].join(' · ')),
                          ),
                      ]),
          );
        },
      );
}

