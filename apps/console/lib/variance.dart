import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'store_scope.dart';

// Counts & variances: every store's cycle-count differences, damage and losses by VAR or CC ID, for all of India, a
// city, a cluster or one store. Central decides what's still waiting, reverses approved counts and damage, and exports
// variances. Tickets about them are decided on Store tickets. The server gives every store; this page narrows.

class VarianceCentralPage extends StatefulWidget {
  const VarianceCentralPage({super.key});

  @override
  State<VarianceCentralPage> createState() => _VarianceCentralPageState();
}

class _VarianceCentralPageState extends State<VarianceCentralPage> {
  String _scope = 'india';
  String? _pick;
  String? _status; // all, so the totals above cover everything in the period
  String? _source;
  String? _query;
  int _days = 30;
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Live<Json>(
        key: ValueKey('$_status|$_source|$_query|$_days'),
        every: const Duration(seconds: 60),
        load: () async => asJson(await api('ops_variances', {'p_status': _status, 'p_source': _source, 'p_query': _query, 'p_days': _days})),
        builder: (context, d, reload) {
          final c = context.colors;
          final all = [for (final s in asList(d['stores'])) asJson(s)];
          final (options, pick, stores) = narrowStores(all, _scope, _pick);
          final rows = [for (final v in asList(d['variances']).map(asJson)) if (stores.containsKey(v['store_id'])) v];
          num sum(String key, [bool Function(Json)? where]) =>
              rows.where(where ?? (_) => true).fold<num>(0, (n, v) => n + (v[key] as num? ?? 0));
          bool decided(Json v) => v['status'] == 'approved' || v['status'] == 'auto_approved';
          String store(dynamic id) => '${asJson(stores[id] ?? {})['code'] ?? ''}';

          Future<void> open(String id) async {
            await Navigator.push(context, MaterialPageRoute(builder: (_) => VarianceScreen(id: id, central: true)));
            await reload();
          }

          return PageFrame(
            title: 'Counts & variances',
            subtitle: '${_scope == 'india' ? 'All of India' : options[pick] ?? ''} · last $_days days and anything still waiting',
            actions: [
              OutlinedButton.icon(
                onPressed: () => saveCsv('vestra-variances.csv', [
                  ['VAR ID', 'Store', 'Source', 'Status', 'Shelf', 'CC ID', 'Items', 'Loss pieces', 'Loss (₹)', 'Loss cost (₹)',
                   'Gain pieces', 'Gain (₹)', 'Raised by', 'Decided by', 'Raised at', 'Decided at', 'Note'],
                  for (final v in rows)
                    [v['code'], store(v['store_id']), varianceSources[v['source']] ?? v['source'], varianceStatuses[v['status']] ?? v['status'],
                     v['shelf'], v['count_code'], v['items'], v['loss_pieces'], csvMoney(v['loss_value']), csvMoney(v['loss_cost']),
                     v['gain_pieces'], csvMoney(v['gain_value']), v['raised_by'], v['decided_by'], v['created_at'], v['decided_at'], v['note']],
                ]),
                icon: const Icon(Icons.download_rounded, size: 18),
                label: const Text('Variances CSV'),
              ),
            ],
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
                child: Wrap(spacing: 12, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  ...scopePickers(_scope, pick, options, (scope, p) => setState(() {
                        _scope = scope;
                        _pick = p;
                      })),
                  for (final n in [7, 30, 90])
                    ChoiceChip(label: Text('$n days'), selected: _days == n, onSelected: (_) => setState(() => _days = n)),
                  SizedBox(
                    width: 260,
                    child: TextField(
                      controller: _search,
                      decoration: const InputDecoration(labelText: 'VAR or CC ID, or item code', prefixIcon: Icon(Icons.search_rounded)),
                      onSubmitted: (t) => setState(() => _query = t.trim().isEmpty ? null : t.trim()),
                    ),
                  ),
                ]),
              ),
              const SizedBox(height: 16),
              Wrap(spacing: 10, runSpacing: 10, children: [
                StatTile('Waiting at stores', '${rows.where((v) => v['status'] == 'pending' && v['source'] != 'missing_at_pick').length}',
                    tone: c.warn, onTap: () => setState(() => _status = 'pending')),
                StatTile('Loss', rupees(sum('loss_value', decided)), tone: c.danger),
                StatTile('Loss at cost', rupees(sum('loss_cost', decided))),
                StatTile('Gain', rupees(sum('gain_value', decided)), tone: c.ok),
              ]),
              const SizedBox(height: 20),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final s in {'pending': 'Waiting', 'closed': 'Decided', null: 'All'}.entries)
                  ChoiceChip(label: Text(s.value), selected: _status == s.key, onSelected: (_) => setState(() => _status = s.key)),
                const SizedBox(width: 10),
                for (final s in {null: 'Any source', 'cycle_count': 'Counts', 'damage': 'Damage', 'missing_at_pick': 'Missing at pick',
                                 'return_write_off': 'Returns'}.entries)
                  ChoiceChip(label: Text(s.value), selected: _source == s.key, onSelected: (_) => setState(() => _source = s.key)),
                if (_query != null)
                  InputChip(label: Text(_query!), onDeleted: () => setState(() {
                        _query = null;
                        _search.clear();
                      })),
              ]),
              const SizedBox(height: 12),
              if (rows.isEmpty) Text('Nothing here.', style: context.text.bodySmall),
              if (rows.isNotEmpty)
                TableCard(columns: const ['VAR ID', 'Store', 'What', 'Status', 'Shelf / count', 'Loss', 'Gain', 'Raised'], rows: [
                  for (final v in rows)
                    DataRow(onSelectChanged: (_) => open(v['id'] as String), cells: [
                      monoCell(context, v['code'] as String),
                      DataCell(Text(store(v['store_id']))),
                      DataCell(Text([varianceSources[v['source']] ?? v['source'], if (v['items'] != null) v['items']].join(' · '),
                          overflow: TextOverflow.ellipsis)),
                      DataCell(StatusPill(varianceStatuses[v['status']] ?? '${v['status']}',
                          color: varianceStatusColor(context, v['status'] as String))),
                      DataCell(Text([if (v['shelf'] != null) v['shelf'], if (v['count_code'] != null) v['count_code']].join(' · '))),
                      DataCell(Text((v['loss_pieces'] as num) > 0 ? '-${v['loss_pieces']} · ${rupees(v['loss_value'] as num)}' : '–',
                          style: TextStyle(color: (v['loss_pieces'] as num) > 0 ? c.danger : null))),
                      DataCell(Text((v['gain_pieces'] as num) > 0 ? '+${v['gain_pieces']} · ${rupees(v['gain_value'] as num)}' : '–',
                          style: TextStyle(color: (v['gain_pieces'] as num) > 0 ? c.ok : null))),
                      DataCell(Text(dayAndTime(v['created_at']))),
                    ]),
                ]),
            ],
          );
        },
      );
}
