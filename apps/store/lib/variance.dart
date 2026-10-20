import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

// Store variance: every difference between the system and the shelves, from counts and damage, each with its VAR ID,
// items, history and any charge to a picker or rider. Managers decide the pending ones; the server checks everything.

const _sources = {
  'cycle_count': 'Cycle count',
  'shelf_damage': 'Damaged on shelf',
  'picker_damage': 'Picker damage',
  'rider_damage': 'Rider damage',
  'receiving_damage': 'Damaged at receiving',
  'return_write_off': 'Return written off',
  'missing_at_pick': 'Missing at pick',
};

const _statuses = {'pending': 'Waiting', 'auto_approved': 'Auto-approved', 'approved': 'Approved', 'declined': 'Declined', 'reversed': 'Reversed'};

Color _statusColor(BuildContext context, String s) {
  final c = context.colors;
  return switch (s) { 'pending' => c.warn, 'approved' => c.accent, 'declined' => c.danger, 'auto_approved' => c.ok, _ => c.muted };
}

class VariancePage extends StatefulWidget {
  const VariancePage({super.key});

  @override
  State<VariancePage> createState() => _VariancePageState();
}

class _VariancePageState extends State<VariancePage> {
  String? _status = 'pending';
  String? _source;
  String? _query;

  @override
  Widget build(BuildContext context) => Live<Json>(
        key: ValueKey('$_status|$_source|$_query'),
        every: const Duration(seconds: 30),
        load: () async => asJson(await api('store_variances', {'p_status': _status, 'p_source': _source, 'p_query': _query})),
        builder: (context, d, reload) {
          final c = context.colors;
          final rows = [for (final v in asList(d['variances'])) asJson(v)];
          return PageFrame(
            title: 'Store variance',
            subtitle: 'Every difference between the system and the shelves, by its VAR ID.',
            children: [
              Wrap(spacing: 10, runSpacing: 10, children: [
                StatTile('Waiting for you', '${d['waiting']}', tone: (d['waiting'] as num) > 0 ? c.warn : null,
                    onTap: () => setState(() => _status = 'pending')),
                StatTile('Loss approved, 30 days', rupees(d['loss_30d'] as num), tone: (d['loss_30d'] as num) > 0 ? c.danger : null),
                StatTile('Gain approved, 30 days', rupees(d['gain_30d'] as num), tone: (d['gain_30d'] as num) > 0 ? c.ok : null),
                StatTile('Charged to staff, 30 days', rupees(d['charged_30d'] as num)),
              ]),
              const SizedBox(height: 16),
              ScanField(hint: 'Search a VAR or CC ID, or scan an item', onScan: (code) => setState(() => _query = code)),
              const SizedBox(height: 10),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final s in {'pending': 'Waiting', 'closed': 'Decided', null: 'All'}.entries)
                  ChoiceChip(label: Text(s.value), selected: _status == s.key, onSelected: (_) => setState(() => _status = s.key)),
                const SizedBox(width: 10),
                for (final s in {null: 'Any source', 'cycle_count': 'Counts', 'damage': 'Damage'}.entries)
                  ChoiceChip(label: Text(s.value), selected: _source == s.key, onSelected: (_) => setState(() => _source = s.key)),
                if (_query != null) InputChip(label: Text(_query!), onDeleted: () => setState(() => _query = null)),
              ]),
              const SizedBox(height: 12),
              if (rows.isEmpty) Text('Nothing here.', style: context.text.bodySmall),
              for (final v in rows)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    onTap: () async {
                      await Navigator.push(context, MaterialPageRoute(builder: (_) => VarianceScreen(id: v['id'] as String)));
                      await reload();
                    },
                    title: Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                      Text(v['code'] as String, style: mono(context, weight: FontWeight.w800)),
                      StatusPill(_statuses[v['status']] ?? '${v['status']}', color: _statusColor(context, v['status'] as String)),
                      Text(_sources[v['source']] ?? '${v['source']}', style: context.text.bodySmall),
                    ]),
                    subtitle: Text([
                      if (v['shelf'] != null) '${v['shelf']}',
                      if (v['count_code'] != null) '${v['count_code']}',
                      if (v['items'] != null) '${v['items']}',
                      dayAndTime(v['created_at']),
                      if (v['charged'] != null) 'charged ${asJson(v['charged'])['name']} ${rupees(asJson(v['charged'])['amount'] as num)}',
                    ].join(' · '), maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: _Amounts(v: v),
                  ),
                ),
            ],
          );
        },
      );
}

class _Amounts extends StatelessWidget {
  const _Amounts({required this.v});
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

/// One variance: items with photos, the history, any charge, and the decision for a pending one.
class VarianceScreen extends StatefulWidget {
  const VarianceScreen({super.key, required this.id});
  final String id;

  @override
  State<VarianceScreen> createState() => _VarianceScreenState();
}

class _VarianceScreenState extends State<VarianceScreen> {
  late Future<Json> _v = _load();

  Future<Json> _load() async => asJson(await api('store_variance', {'p_variance': widget.id}));

  Future<void> _decide(Json v, String action) async {
    String? note;
    String? person;
    int? amount;
    if (action == 'decline') {
      note = (await askText(context, 'Why decline? Stock stays as it is.'))?.trim();
      if (note == null || note.isEmpty) return;
    }
    if (!mounted) return;
    if (action == 'approve' && v['source'] != 'cycle_count') {
      final charge = await showDialog<(String?, int?, String?)>(context: context, builder: (_) => _ChargeDialog(v: v));
      if (charge == null) return;
      (person, amount, note) = charge;
    }
    if (!mounted) return;
    final r = await attempt(context, () async => asJson(await api('store_variance_decide', {
          'p_variance': widget.id, 'p_action': action, 'p_note': note, 'p_person': person, 'p_amount': amount,
        })));
    if (r != null && mounted) setState(() => _v = _load());
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Json>(
        future: _v,
        builder: (context, snap) {
          final c = context.colors;
          final v = snap.data;
          return Scaffold(
            appBar: AppBar(title: Text(v == null ? 'Variance' : '${v['code']} · ${_sources[v['source']] ?? v['source']}')),
            body: snap.hasError
                ? MessagePanel(icon: Icons.block_rounded, title: 'Can\'t open this variance', body: '${snap.error}',
                    action: 'Back', onAction: () => Navigator.pop(context))
                : v == null
                    ? const Loader()
                    : ListView(padding: const EdgeInsets.all(16), children: [
                        Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
                          StatusPill(_statuses[v['status']] ?? '${v['status']}', color: _statusColor(context, v['status'] as String)),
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
                          if (v['charged'] != null)
                            StatTile('Charged to ${asJson(v['charged'])['name']}', rupees(asJson(v['charged'])['amount'] as num),
                                tone: c.warn),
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

/// Approving damage: who damaged it, if anyone, and how much they're charged (default: the store's share of the
/// price, at most the cost). Returns (person, amount in paise, note).
class _ChargeDialog extends StatefulWidget {
  const _ChargeDialog({required this.v});
  final Json v;

  @override
  State<_ChargeDialog> createState() => _ChargeDialogState();
}

class _ChargeDialogState extends State<_ChargeDialog> {
  String? _person;
  late final _amount = TextEditingController(text: ((widget.v['default_charge'] as num? ?? 0) / 100).floor().toString());
  final _note = TextEditingController();

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final people = asList(widget.v['people']).map(asJson).toList();
    final cost = widget.v['loss_cost'] as num;
    return AlertDialog(
      title: const Text('Approve: the pieces leave stock'),
      content: SizedBox(
        width: 420,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          DropdownButtonFormField<String?>(
            initialValue: _person,
            decoration: const InputDecoration(labelText: 'Who damaged it?'),
            items: [
              const DropdownMenuItem(value: null, child: Text('Nobody to charge (store\'s loss)')),
              for (final p in people)
                DropdownMenuItem(value: p['id'] as String, child: Text('${p['name'] ?? 'No name'} · ${p['kind'] == 'rider' ? 'rider' : 'store team'}')),
            ],
            onChanged: (v) => setState(() => _person = v),
          ),
          if (_person != null) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _amount,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: 'Charge (₹)', helperText: 'From ₹0 up to the cost, ${rupees(cost)}'),
            ),
          ],
          const SizedBox(height: 12),
          TextField(controller: _note, decoration: const InputDecoration(labelText: 'Note (optional)')),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: () {
            final rupee = num.tryParse(_amount.text.trim());
            if (_person != null && rupee == null) return;
            Navigator.pop(context, (
              _person,
              _person == null ? null : (rupee! * 100).round(),
              _note.text.trim().isEmpty ? null : _note.text.trim(),
            ));
          },
          child: const Text('Approve'),
        ),
      ],
    );
  }
}

/// What the signed-in person has been charged for damage, and disputing a charge.
class ChargesPage extends StatelessWidget {
  const ChargesPage({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 60),
        load: () async => asList(await api('my_charges')).map(asJson).toList(),
        builder: (context, charges, reload) => PageFrame(
          title: 'My charges',
          subtitle: 'Damage you\'ve been charged for. You can dispute a charge once; Vestra\'s team decides.',
          children: [ChargesList(charges: charges, onChanged: reload)],
        ),
      );
}
