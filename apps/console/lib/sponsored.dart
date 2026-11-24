import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:vestra_core/vestra_core.dart';

import 'drops.dart';

// Sponsored products: a product or a whole brand shown as an "Ad" card in search and browse lists for a range of days,
// at some stores or every store. Weight (1 to 100) is how often it wins a slot against other sponsorships.

class SponsoredPage extends StatelessWidget {
  const SponsoredPage({super.key});

  Future<void> _edit(BuildContext context, Json? s, Future<void> Function() reload) async {
    if (await showDialog<bool>(context: context, builder: (_) => _SponsoredDialog(item: s)) == true) await reload();
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('ops_sponsored')),
    builder: (context, items, reload) => PageFrame(
      title: 'Sponsored',
      subtitle: 'Products or brands shown as an "Ad" card in search and lists: at most one card in six, only where it fits '
          'the search and is in stock.',
      actions: [
        FilledButton.icon(
          icon: const Icon(Icons.add_rounded),
          label: const Text('New sponsorship'),
          onPressed: () => _edit(context, null, reload),
        ),
      ],
      children: [
        TableCard(
          empty: 'Nothing sponsored yet.',
          columns: const ['Promotes', 'Days', 'Stores', 'Weight', ''],
          rows: [
            for (final s in items)
              DataRow(
                cells: [
                  DataCell(Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(s['product_id'] != null ? '${s['product_title']}' : 'All of ${s['brand_name']}'),
                      if (s['running'] == true) ...[const SizedBox(width: 8), StatusPill('Running', color: context.colors.ok)],
                    ],
                  )),
                  DataCell(Text('${s['from']} to ${s['to']}')),
                  DataCell(Text(asList(s['store_ids']).isEmpty ? 'Every store' : '${asList(s['store_ids']).length} stores')),
                  monoCell(context, '${s['weight']}'),
                  DataCell(
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(tooltip: 'Edit', icon: const Icon(Icons.edit_outlined), onPressed: () => _edit(context, s, reload)),
                        IconButton(
                          tooltip: 'Delete',
                          icon: const Icon(Icons.delete_outline_rounded),
                          onPressed: () async {
                            if (!await confirm(context, 'Stop this sponsorship?', 'It stops showing as an ad at once.', yes: 'Delete')) return;
                            if (!context.mounted) return;
                            await attempt(context, () => api('ops_sponsored_delete', {'p_id': s['id']}));
                            await reload();
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

class _SponsoredDialog extends StatefulWidget {
  const _SponsoredDialog({this.item});
  final Json? item;

  @override
  State<_SponsoredDialog> createState() => _SponsoredDialogState();
}

class _SponsoredDialogState extends State<_SponsoredDialog> {
  late final Json s = widget.item ?? {};
  // What it promotes: exactly one product or one brand, with its name to show.
  late String? _product = s['product_id'] as String?;
  late String? _brand = _product == null ? s['brand_id'] as String? : null;
  late String _name = _product != null ? '${s['product_title']}' : s['brand_name'] as String? ?? '';
  late DateTimeRange _days = DateTimeRange(
    start: DateTime.tryParse('${s['from']}') ?? DateTime.now(),
    end: DateTime.tryParse('${s['to']}') ?? DateTime.now().add(const Duration(days: 7)),
  );
  late final Set<String> _stores = {for (final id in asList(s['store_ids'])) '$id'};
  late final _weight = TextEditingController(text: '${s['weight'] ?? 10}');

  @override
  void dispose() {
    _weight.dispose();
    super.dispose();
  }

  String _day(DateTime d) => DateFormat('yyyy-MM-dd').format(d);

  Future<void> _save() async {
    await api('ops_sponsored_save', {
      'p_id': s['id'],
      'p_product': _product,
      'p_brand': _brand,
      'p_from': _day(_days.start),
      'p_to': _day(_days.end),
      'p_store_ids': _stores.isEmpty ? null : _stores.toList(),
      'p_weight': int.tryParse(_weight.text.trim()),
    });
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.item == null ? 'New sponsorship' : 'Edit sponsorship'),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(_name.isEmpty ? 'Pick a product or a brand' : _brand != null ? 'All of $_name' : _name, style: context.text.titleMedium),
            const SizedBox(height: 8),
            CatalogSearch(
              label: 'Find a product or brand',
              kinds: const {'product', 'brand'},
              onPick: (x) async => setState(() {
                final brand = x['kind'] == 'brand';
                _product = brand ? null : x['ref'] as String;
                _brand = brand ? x['ref'] as String : null;
                _name = '${x['label']}';
              }),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Days (both included)'),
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
              controller: _weight,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'Weight (1 to 100: how often it wins a slot)'),
            ),
            const SizedBox(height: 14),
            Text('Stores (none picked: every store)', style: context.text.titleSmall),
            const SizedBox(height: 6),
            StoreChips(picked: _stores),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      SizedBox(width: 110, child: BusyButton(onPressed: _save, child: const Text('Save'))),
    ],
  );
}

/// The online payment safety switch, for the dashboard: whether online payment is on, the last 5 minutes of payment
/// outcomes, and Auto / Pay off / Pay on ('pay_off' and 'pay_on' hold until set back to 'auto').
class PaySwitchCard extends StatelessWidget {
  const PaySwitchCard({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
    every: const Duration(seconds: 15),
    load: () async => asJson(await api('ops_pay_breaker', {'p_mode': null})),
    wrap: (_) => const SizedBox.shrink(),
    builder: (context, b, reload) {
      final c = context.colors;
      final last = asJson(b['last_5_min']);
      final down = b['down'] == true;
      final mode = b['mode'] as String? ?? 'auto';
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: down ? c.danger : c.line),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(down ? Icons.credit_card_off_rounded : Icons.credit_card_rounded, color: down ? c.danger : c.ok),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    down
                        ? mode == 'pay_off'
                              ? 'Online payment is off (set by ops)'
                              : 'Online payment is off for ${b['down_for_s']} s more: too many failed payments'
                        : mode == 'pay_on'
                        ? 'Online payment is on, and stays on (set by ops)'
                        : 'Online payment is on',
                    style: context.text.titleSmall?.copyWith(color: down ? c.danger : null),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Last 5 minutes: ${last['attempts']} payments by ${last['shoppers'] ?? 0} shoppers, ${last['failed']} failed, '
              '${last['expired']} not paid in time',
              style: context.text.bodySmall,
            ),
            const SizedBox(height: 10),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'auto', label: Text('Auto')),
                ButtonSegment(value: 'pay_off', label: Text('Pay off')),
                ButtonSegment(value: 'pay_on', label: Text('Pay on')),
              ],
              selected: {mode},
              onSelectionChanged: (m) async {
                await attempt(context, () => api('ops_pay_breaker', {'p_mode': m.first}));
                await reload();
              },
            ),
          ],
        ),
      );
    },
  );
}
