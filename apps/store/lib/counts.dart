import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

// Cycle counts: today's shelves to count, blind counting, and approving differences. The server decides what matches,
// who may recount and who may approve.

/// Today's count list, differences waiting for approval, and how accurate the shelves are.
class CountsPage extends StatelessWidget {
  const CountsPage({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 15),
        load: () async => asJson(await api('store_counts')),
        builder: (context, d, reload) {
          final c = context.colors;
          final toCount = [for (final t in asList(d['to_count'])) asJson(t)];
          final review = [for (final r in asList(d['review'])) asJson(r)];
          final acc = asJson(d['accuracy']);
          final lines = (acc['lines'] as num).toInt();
          final pct = lines == 0 ? null : ((acc['matched'] as num) * 100 / lines).round();
          return PageFrame(
            title: 'Cycle counts',
            subtitle: 'Count what is on each shelf. You won\'t see the expected numbers.',
            children: [
              Wrap(spacing: 10, runSpacing: 10, children: [
                StatTile('To count today', '${toCount.length}', tone: toCount.isNotEmpty ? c.accent : null),
                StatTile('Counted today', '${d['done_today']}'),
                if (review.isNotEmpty) StatTile('Waiting for approval', '${review.length}', tone: c.warn),
                StatTile('Counts that matched, 30 days', pct == null ? '–' : '$pct%',
                    tone: pct == null ? null : (pct >= 95 ? c.ok : c.warn)),
              ]),
              if (review.isNotEmpty) ...[
                const SizedBox(height: 20),
                const SectionLabel('Waiting for approval'),
                const SizedBox(height: 8),
                for (final r in review) _Review(r: r, reload: reload),
              ],
              const SizedBox(height: 20),
              const SectionLabel('Shelves to count'),
              const SizedBox(height: 8),
              if (toCount.isEmpty) Text('All counted for today.', style: context.text.bodySmall),
              for (final t in toCount)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: Text(t['shelf'] as String, style: mono(context, size: 16, weight: FontWeight.w800)),
                    title: Wrap(spacing: 6, children: [
                      if (t['status'] == 'recount') StatusPill('Recount', color: c.warn),
                      if (t['reason'] == 'not_on_shelf') StatusPill('Item not found here', color: c.danger),
                      if (t['status'] == 'open' && t['reason'] == 'scheduled') StatusPill('Regular count', color: c.muted),
                    ]),
                    subtitle: Text(t['counting'] != null
                        ? '${t['counting']} is counting'
                        : t['can_count'] == true
                            ? 'Tap to count'
                            : 'You did the first count; someone else recounts'),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    enabled: t['can_count'] == true,
                    onTap: () async {
                      await Navigator.push(context, MaterialPageRoute(builder: (_) => _CountScreen(taskId: t['id'] as String)));
                      await reload();
                    },
                  ),
                ),
              if (asList(acc['worst']).isNotEmpty) ...[
                const SizedBox(height: 20),
                const SectionLabel('Shelves that miss most, 30 days'),
                const SizedBox(height: 8),
                TableCard(columns: const ['Shelf', 'Items counted', 'Didn\'t match'], rows: [
                  for (final w in asList(acc['worst']))
                    DataRow(cells: [monoCell(context, w['shelf'] as String), DataCell(Text('${w['lines']}')),
                                    DataCell(Text('${w['missed']}', style: TextStyle(color: c.danger)))]),
                ]),
              ],
            ],
          );
        },
      );
}

class _Review extends StatelessWidget {
  const _Review({required this.r, required this.reload});
  final Json r;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Future<void> decide(String action) async {
      String? note;
      if (action == 'decline') {
        note = (await askText(context, 'Why decline? Stock stays as it is.', hint: 'e.g. pieces from another shelf were here'))?.trim();
        if (note == null || note.isEmpty || !context.mounted) return;
      }
      await attempt(context, () => api('store_count_decide', {'p_task': r['id'], 'p_action': action, 'p_note': note}));
      await reload();
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text(r['shelf'] as String, style: mono(context, size: 16, weight: FontWeight.w800)),
          const SizedBox(width: 10),
          Expanded(
            child: Text('${r['variance'] ?? ''} · ${r['code']} · counted by ${r['first_by']}, recounted by ${r['recount_by']}',
                style: context.text.bodySmall),
          ),
        ]),
        const SizedBox(height: 10),
        _LossGain(summary: asJson(r['summary'])),
        const SizedBox(height: 10),
        for (final l in asList(r['lines']))
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(children: [
              Expanded(child: Text('${l['title']} · ${l['size']} · ${l['colour']}', style: context.text.bodyMedium)),
              Text('system ${l['expected']} · counted ${l['first']}, ${l['recount']}  ', style: context.text.bodySmall),
              Text('${(l['diff'] as num) > 0 ? '+' : ''}${l['diff']}',
                  style: mono(context, weight: FontWeight.w800, color: (l['diff'] as num) < 0 ? c.danger : c.ok)),
            ]),
          ),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
          FilledButton(onPressed: () => decide('approve'), child: const Text('Approve, change stock')),
          OutlinedButton(
            onPressed: () => decide('decline'),
            style: OutlinedButton.styleFrom(foregroundColor: c.danger),
            child: const Text('Decline, keep stock'),
          ),
          TextButton(onPressed: () => decide('count_again'), child: const Text('Count again')),
        ]),
      ]),
    );
  }
}

/// Counting one shelf: scan every piece on it. Numbers start at 0 and the expected ones are never shown.
class _CountScreen extends StatefulWidget {
  const _CountScreen({required this.taskId});
  final String taskId;

  @override
  State<_CountScreen> createState() => _CountScreenState();
}

class _CountScreenState extends State<_CountScreen> {
  late final Future<Json> _task = api('store_count_start', {'p_task': widget.taskId}).then(asJson);
  final List<Json> _items = [];
  final Map<String, int> _n = {};
  String _shelf = '';
  String? _message;

  bool _matches(Json i, String code) =>
      code.toUpperCase() == (i['barcode'] as String?)?.toUpperCase() || code.toUpperCase() == (i['sku_code'] as String).toUpperCase();

  void _add(Json i, int by) => setState(() {
        _n[i['sku_id'] as String] = ((_n[i['sku_id']] ?? 0) + by).clamp(0, 9999);
        _message = '${i['title']} · ${i['size']} · ${i['colour']}: ${_n[i['sku_id']]}';
      });

  Future<void> _scan(String code) async {
    final hit = _items.where((i) => _matches(i, code)).firstOrNull;
    if (hit != null) return _add(hit, 1);
    // Not expected on this shelf: count it here, or send it back to the shelf the system has it on.
    final found = await attempt(context, () async => asList(await api('store_stock', {'p_query': code})).map(asJson).toList());
    final i = found?.where((i) => _matches(i, code)).firstOrNull;
    if (i == null) {
      setState(() => _message = '$code isn\'t an item this store stocks. Keep it aside for the manager.');
      return;
    }
    if (!mounted) return;
    final from = await showDialog<String>(context: context, builder: (_) => _WrongShelf(item: i, shelf: _shelf));
    if (from == null || !mounted) {
      setState(() => _message = 'Kept aside: ${i['title']} isn\'t counted.');
    } else if (from == '') {
      _items.add(i);
      _add(i, 1);
    } else {
      final moved = await attempt(context,
          () => api('store_move_stock', {'p_sku': i['sku_id'], 'p_from': from, 'p_to': 'RECEIVING', 'p_qty': 1}));
      if (moved != null) setState(() => _message = 'Not counted here. $from has one less; take the piece to put-away.');
    }
  }


  @override
  Widget build(BuildContext context) => FutureBuilder<Json>(
        future: _task,
        builder: (context, snap) {
          final c = context.colors;
          final t = snap.data;
          if (t != null && _items.isEmpty && asList(t['items']).isNotEmpty) _items.addAll(asList(t['items']).map(asJson));
          if (t != null) _shelf = t['shelf'] as String;
          return Scaffold(
            appBar: AppBar(title: Text(t == null ? 'Count' : 'Count ${t['shelf']}${t['status'] == 'recount' ? ' · recount' : ''}')),
            body: snap.hasError
                ? MessagePanel(icon: Icons.block_rounded, title: 'Can\'t count this shelf', body: '${snap.error}',
                    action: 'Back', onAction: () => Navigator.pop(context))
                : t == null
                    ? const Loader()
                    : ListView(padding: const EdgeInsets.all(16), children: [
                        ScanField(hint: 'Scan every piece on the shelf', onScan: _scan),
                        if (_message != null)
                          Padding(padding: const EdgeInsets.only(top: 8), child: Text(_message!, style: context.text.bodyMedium)),
                        const SizedBox(height: 12),
                        for (final i in _items)
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
                            decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
                            child: Row(children: [
                              SizedBox(width: 36, height: 46, child: ProductSwatch(hex: i['colour_hex'] as String?, image: i['image'] as String?, radius: 6)),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Text('${i['title']}', style: context.text.titleSmall),
                                  Text('${i['size']} · ${i['colour']} · ${i['sku_code']}', style: context.text.bodySmall),
                                ]),
                              ),
                              IconButton(tooltip: 'One less', icon: const Icon(Icons.remove_rounded), onPressed: () => _add(i, -1)),
                              Text('${_n[i['sku_id']] ?? 0}', style: mono(context, size: 16, weight: FontWeight.w800)),
                              IconButton(tooltip: 'One more', icon: const Icon(Icons.add_rounded), onPressed: () => _add(i, 1)),
                            ]),
                          ),
                        const SizedBox(height: 8),
                        Text('Items you didn\'t find count as none.', style: context.text.bodySmall),
                        const SizedBox(height: 8),
                        BusyButton(
                          onPressed: () async {
                            final r = asJson(await api('store_count_submit', {
                              'p_task': widget.taskId,
                              'p_counts': [for (final i in _items) {'sku_id': i['sku_id'], 'qty': _n[i['sku_id']] ?? 0}],
                            }));
                            if (!context.mounted) return;
                            await showDialog<void>(
                              context: context,
                              builder: (context) => AlertDialog(
                                title: Text(switch (r['status']) {
                                  'done' => 'Shelf counted. It matches.',
                                  'recount' => 'It doesn\'t match. Someone else will recount it.',
                                  _ => 'The recount differs too. It\'s waiting for approval.',
                                }),
                                content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Text('${r['code']} · ${t['shelf']}', style: mono(context, weight: FontWeight.w700)),
                                  const SizedBox(height: 12),
                                  _LossGain(summary: asJson(r['summary'])),
                                ]),
                                actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
                              ),
                            );
                            if (context.mounted) Navigator.pop(context);
                          },
                          child: const Text('Hand in the count'),
                        ),
                      ]),
          );
        },
      );
}

/// A scanned item the shelf isn't meant to hold: its photo, where the system has it, and what to do. Returns '' to
/// count it on this shelf, a shelf code to send it back from there, or null to keep it aside.
class _WrongShelf extends StatelessWidget {
  const _WrongShelf({required this.item, required this.shelf});
  final Json item;
  final String shelf;

  @override
  Widget build(BuildContext context) {
    final homes = [
      for (final l in asList(item['locations']).map(asJson))
        if (l['kind'] == 'shelf' && (l['qty'] as num) > 0 && l['code'] != shelf) l,
    ];
    return AlertDialog(
      title: Text('Not expected on $shelf'),
      content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            SizedBox(
              width: 72,
              height: 92,
              child: ProductSwatch(hex: item['colour_hex'] as String?, category: item['category_slug'] as String?,
                  image: item['image'] as String?, radius: 10),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${item['title']}', style: context.text.titleMedium),
                Text('${item['size']} · ${item['colour']} · ${item['sku_code']}', style: context.text.bodySmall),
                const SizedBox(height: 8),
                Text(homes.isEmpty
                    ? 'The system doesn\'t have it on any shelf.'
                    : 'The system has it on ${homes.map((l) => '${l['code']} (${l['qty']})').join(', ')}.',
                    style: context.text.bodyMedium),
              ]),
            ),
          ]),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Keep aside')),
        for (final l in homes.take(3))
          OutlinedButton(onPressed: () => Navigator.pop(context, l['code'] as String), child: Text('It\'s from ${l['code']}')),
        FilledButton(onPressed: () => Navigator.pop(context, ''), child: Text('Add to $shelf')),
      ],
    );
  }
}

/// What a count leaves the shelf short of (loss) and over (gain) against the system, in pieces and money.
class _LossGain extends StatelessWidget {
  const _LossGain({required this.summary});
  final Json summary;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loss = (summary['loss_pieces'] as num).toInt();
    final gain = (summary['gain_pieces'] as num).toInt();
    return Wrap(spacing: 10, runSpacing: 10, children: [
      StatTile('Loss', loss == 0 ? 'None' : '-$loss pc · ${rupees(summary['loss_value'] as num)}', tone: loss > 0 ? c.danger : null),
      StatTile('Gain', gain == 0 ? 'None' : '+$gain pc · ${rupees(summary['gain_value'] as num)}', tone: gain > 0 ? c.ok : null),
    ]);
  }
}
