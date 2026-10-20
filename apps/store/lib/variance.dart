import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

// Store variance: every difference between the system and the shelves, from counts and damage, each with its VAR ID,
// items, history and any charge to a picker or rider. Managers decide the pending ones; the server checks everything.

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
                      StatusPill(varianceStatuses[v['status']] ?? '${v['status']}',
                          color: varianceStatusColor(context, v['status'] as String)),
                      Text(varianceSources[v['source']] ?? '${v['source']}', style: context.text.bodySmall),
                    ]),
                    subtitle: Text([
                      if (v['shelf'] != null) '${v['shelf']}',
                      if (v['count_code'] != null) '${v['count_code']}',
                      if (v['items'] != null) '${v['items']}',
                      dayAndTime(v['created_at']),
                      if (v['charged'] != null) 'charged ${asJson(v['charged'])['name']} ${rupees(asJson(v['charged'])['amount'] as num)}',
                    ].join(' · '), maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: VarianceAmounts(v: v),
                  ),
                ),
            ],
          );
        },
      );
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
          subtitle: 'Damage cases raised against you. Reply once with your side; nothing is deducted until Vestra finds a case genuine.',
          children: [ChargesList(charges: charges, onChanged: reload)],
        ),
      );
}
