import 'package:flutter/material.dart';

import 'api.dart';
import 'format.dart';
import 'shell.dart';
import 'theme.dart';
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

/// One variance. [central] is Vestra Console: it decides through the ops functions and can also reverse an approved
/// count or damage and waive or keep a charge.
class VarianceScreen extends StatefulWidget {
  const VarianceScreen({super.key, required this.id, this.central = false});
  final String id;
  final bool central;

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

  Future<void> _raiseCase(Json v) async {
    final args = await showDialog<Json>(context: context, builder: (_) => _CaseDialog(v: v));
    if (args == null || !mounted) return;
    await _run('store_case_raise', {'p_variance': widget.id, ...args});
  }

  Future<void> _judge(Json c, bool genuine) async {
    final note = (await askText(context, genuine ? 'Genuine: it\'s deducted now. Why?' : 'Not genuine: the case is dropped. Why?'))?.trim();
    if (note == null || note.isEmpty || !mounted) return;
    await _run('ops_case_decide', {'p_case': c['id'], 'p_genuine': genuine, 'p_note': note});
  }

  Future<void> _reverse() async {
    final why = (await askText(context, 'Why reverse? Stock goes back and any charge is waived.'))?.trim();
    if (why == null || why.isEmpty || !mounted) return;
    await _run('ops_variance_reverse', {'p_variance': widget.id, 'p_note': why});
  }

  Future<void> _waive(Json c) async {
    final note = (await askText(context, 'Waive the deduction: why?'))?.trim();
    if (note == null || note.isEmpty || !mounted) return;
    await _run('ops_charge_decide', {'p_charge': c['id'], 'p_waive': true, 'p_note': note});
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Json>(
        future: _v,
        builder: (context, snap) {
          final c = context.colors;
          final v = snap.data;
          final cases = [for (final x in asList(v?['cases'])) asJson(x)];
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
                        if (cases.isNotEmpty || (!widget.central && v['can_raise_case'] == true)) ...[
                          const SizedBox(height: 20),
                          const SectionLabel('Damage cases'),
                          const SizedBox(height: 8),
                          for (final x in cases)
                            _CaseCard(
                              c: x,
                              actions: [
                                if (widget.central && x['status'] == 'review') ...[
                                  FilledButton(onPressed: () => _judge(x, true), child: const Text('Genuine, deduct')),
                                  OutlinedButton(onPressed: () => _judge(x, false), child: const Text('Not genuine')),
                                ],
                                if (widget.central && x['status'] == 'charged')
                                  OutlinedButton(onPressed: () => _waive(x), child: const Text('Waive deduction')),
                              ],
                            ),
                          if (!widget.central && v['can_raise_case'] == true)
                            Align(
                              alignment: Alignment.centerLeft,
                              child: OutlinedButton.icon(
                                onPressed: () => _raiseCase(v),
                                icon: const Icon(Icons.report_outlined),
                                label: const Text('Raise a damage case'),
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

/// What a damage case's status means to the people involved.
String caseStatusLabel(String? s) => switch (s) {
      'review' => 'Under review by Vestra',
      'charged' => 'Deducted',
      'rejected' => 'Not genuine, no deduction',
      'waived' => 'Waived',
      'disputed' => 'Disputed',
      _ => 'Kept',
    };

Color caseStatusColor(BuildContext context, String? s) {
  final c = context.colors;
  return switch (s) { 'review' => c.warn, 'charged' => c.danger, 'rejected' || 'waived' => c.ok, _ => c.muted };
}

/// Damage photos in a row; tap one to see it full size.
class DamagePhotos extends StatelessWidget {
  const DamagePhotos({super.key, required this.paths, this.size = 64});
  final List<String> paths;
  final double size;

  @override
  Widget build(BuildContext context) => Wrap(spacing: 8, runSpacing: 8, children: [
        for (final path in paths)
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => showPhoto(context, PrivateImage(bucket: 'damage', path: path, fit: BoxFit.contain)),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox.square(dimension: size, child: PrivateImage(bucket: 'damage', path: path)),
            ),
          ),
      ]);
}

class _CaseCard extends StatelessWidget {
  const _CaseCard({required this.c, this.actions = const []});
  final Json c;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final status = c['status'] as String?;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: colors.surface, borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text('${c['code'] ?? ''}', style: mono(context, weight: FontWeight.w800)),
              Text('${c['name'] ?? ''} · ${c['role']}', style: context.text.titleSmall),
              StatusPill(caseStatusLabel(status), color: caseStatusColor(context, status)),
            ]),
          ),
          Text(rupees(c['amount'] as num), style: mono(context, size: 16, weight: FontWeight.w800, color: caseStatusColor(context, status))),
        ]),
        const SizedBox(height: 4),
        Text([
          if (c['mode'] == 'pct') '${c['pct']}% of the selling price' else 'Fixed amount',
          'raised by ${c['raised_by']} · ${dayAndTime(c['at'])}',
        ].join(' · '), style: context.text.bodySmall),
        const SizedBox(height: 6),
        Text('${c['details']}', style: context.text.bodyMedium),
        const SizedBox(height: 8),
        DamagePhotos(paths: [...?(c['photos'] as List?)?.cast<String>()]),
        if (c['reply_note'] != null) ...[
          const SizedBox(height: 8),
          Text('Their side: ${c['reply_note']}', style: context.text.bodyMedium?.copyWith(color: colors.warn)),
        ],
        if (c['decision_note'] != null) ...[
          const SizedBox(height: 4),
          Text('Vestra: ${c['decision_note']}', style: context.text.bodySmall),
        ],
        if (actions.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: actions),
        ],
      ]),
    );
  }
}

/// Raising a damage case: who (by staff code), a % of the selling price or a rupee amount up to the cost, 1 to 3
/// photos and what happened. Returns store_case_raise's arguments.
class _CaseDialog extends StatefulWidget {
  const _CaseDialog({required this.v});
  final Json v;

  @override
  State<_CaseDialog> createState() => _CaseDialogState();
}

class _CaseDialogState extends State<_CaseDialog> {
  String? _person;
  String _mode = 'pct';
  late final _value = TextEditingController(text: '${widget.v['default_pct'] ?? 50}');
  final _details = TextEditingController();
  final _photos = <String>[];
  bool _uploading = false;

  @override
  void dispose() {
    _value.dispose();
    _details.dispose();
    super.dispose();
  }

  // The charge in paise, or null when the number isn't valid.
  int? get _charge {
    final n = num.tryParse(_value.text.trim());
    if (n == null || n <= 0) return null;
    return _mode == 'pct' ? ((widget.v['loss_value'] as num) * n / 100).round() : (n * 100).round();
  }

  Future<void> _addPhoto() async {
    setState(() => _uploading = true);
    final path = await attempt(context, () => pickPrivatePhoto(context, 'damage'));
    if (!mounted) return;
    setState(() {
      _uploading = false;
      if (path != null) _photos.add(path);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final people = asList(widget.v['people']).map(asJson).toList();
    final cost = widget.v['loss_cost'] as num;
    final charge = _charge;
    final over = charge != null && charge > cost;
    final ready = _person != null && charge != null && !over && _photos.isNotEmpty && _details.text.trim().isNotEmpty;
    return AlertDialog(
      title: const Text('Raise a damage case'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            DropdownButtonFormField<String>(
              initialValue: _person,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Picker or rider'),
              items: [
                for (final p in people)
                  DropdownMenuItem(
                    value: p['id'] as String,
                    child: Text('${p['code'] ?? '-'} · ${p['name'] ?? 'No name'} · ${p['kind'] == 'rider' ? 'rider' : 'store team'}',
                        overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (v) => setState(() => _person = v),
            ),
            const SizedBox(height: 14),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'pct', label: Text('% of price')),
                ButtonSegment(value: 'amount', label: Text('₹ amount')),
              ],
              selected: {_mode},
              onSelectionChanged: (s) => setState(() {
                _mode = s.first;
                _value.text = _mode == 'pct' ? '${widget.v['default_pct'] ?? 50}' : '';
              }),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _value,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: _mode == 'pct' ? 'Percent of ${rupees(widget.v['loss_value'] as num)}' : 'Amount (₹)',
                helperText: charge == null ? 'Up to the cost, ${rupees(cost)}' : 'Charge ${rupees(charge)} · up to ${rupees(cost)}',
                errorText: over ? 'More than the cost, ${rupees(cost)}' : null,
              ),
            ),
            const SizedBox(height: 14),
            Text('Photos of the damage (1 to 3)', style: context.text.labelLarge),
            const SizedBox(height: 8),
            Row(children: [
              DamagePhotos(paths: _photos, size: 56),
              if (_photos.isNotEmpty) const SizedBox(width: 8),
              if (_photos.length < 3)
                OutlinedButton.icon(
                  onPressed: _uploading ? null : _addPhoto,
                  icon: _uploading
                      ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.add_a_photo_outlined),
                  label: const Text('Add photo'),
                ),
            ]),
            const SizedBox(height: 14),
            TextField(
              controller: _details,
              maxLines: 3,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: 'What happened?', hintText: 'Where, when and how it was damaged'),
            ),
            const SizedBox(height: 8),
            Text('Vestra reviews the case and the person\'s reply. Nothing is deducted until Vestra finds it genuine.',
                style: context.text.bodySmall?.copyWith(color: c.muted)),
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: !ready
              ? null
              : () => Navigator.pop(context, <String, dynamic>{
                    'p_person': _person,
                    'p_photos': _photos,
                    'p_details': _details.text.trim(),
                    if (_mode == 'pct') 'p_pct': num.parse(_value.text.trim()) else 'p_amount': charge,
                  }),
          child: const Text('Send to Vestra'),
        ),
      ],
    );
  }
}
