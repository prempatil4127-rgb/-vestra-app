import 'dart:js_interop';

import 'package:csv/csv.dart';
import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:web/web.dart' as web;

// Counts & variances: every store's cycle-count differences, damage and losses by VAR or CC ID, for all of India, a
// city, a cluster or one store. Central decides what's waiting, reverses approved counts and damage, decides damage cases
// charges, and exports variances and staff charges (for payroll). The server gives every store; this page narrows.

const _scopes = {'india': 'All of India', 'city': 'City', 'cluster': 'Cluster', 'store': 'Store'};

void _saveCsv(String name, List<List<Object?>> rows) {
  final url = web.URL.createObjectURL(
      web.Blob([Csv().encode(rows).toJS].toJS, web.BlobPropertyBag(type: 'text/csv;charset=utf-8')));
  (web.HTMLAnchorElement()
        ..href = url
        ..download = name)
      .click();
  web.URL.revokeObjectURL(url);
}

String _money(dynamic paise) => ((paise as num? ?? 0) / 100).toStringAsFixed(2);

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

  String _key(Json s) => switch (_scope) {
        'city' => '${s['city']}',
        'cluster' => '${s['cluster'] ?? 'No cluster'}',
        _ => '${s['id']}',
      };

  @override
  Widget build(BuildContext context) => Live<Json>(
        key: ValueKey('$_status|$_source|$_query|$_days'),
        every: const Duration(seconds: 60),
        load: () async => asJson(await api('ops_variances', {'p_status': _status, 'p_source': _source, 'p_query': _query, 'p_days': _days})),
        builder: (context, d, reload) {
          final c = context.colors;
          final all = [for (final s in asList(d['stores'])) asJson(s)];
          final options = {
            for (final s in all) _key(s): switch (_scope) { 'store' => '${s['code']} · ${s['name']}', _ => _key(s) },
          };
          final pick = _scope == 'india' ? 'india' : (options.containsKey(_pick) ? _pick! : options.keys.firstOrNull);
          final stores = {for (final s in all) if (_scope == 'india' || _key(s) == pick) s['id']: s};
          final rows = [for (final v in asList(d['variances']).map(asJson)) if (stores.containsKey(v['store_id'])) v];
          final charges = [for (final ch in asList(d['charges']).map(asJson)) if (stores.containsKey(ch['store_id'])) ch];
          final disputes = charges.where((ch) => ch['status'] == 'review').toList();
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
                onPressed: () => _saveCsv('vestra-variances.csv', [
                  ['VAR ID', 'Store', 'Source', 'Status', 'Shelf', 'CC ID', 'Items', 'Loss pieces', 'Loss (₹)', 'Loss cost (₹)',
                   'Gain pieces', 'Gain (₹)', 'Raised by', 'Decided by', 'Raised at', 'Decided at', 'Note'],
                  for (final v in rows)
                    [v['code'], store(v['store_id']), varianceSources[v['source']] ?? v['source'], varianceStatuses[v['status']] ?? v['status'],
                     v['shelf'], v['count_code'], v['items'], v['loss_pieces'], _money(v['loss_value']), _money(v['loss_cost']),
                     v['gain_pieces'], _money(v['gain_value']), v['raised_by'], v['decided_by'], v['created_at'], v['decided_at'], v['note']],
                ]),
                icon: const Icon(Icons.download_rounded, size: 18),
                label: const Text('Variances CSV'),
              ),
              OutlinedButton.icon(
                onPressed: () => _saveCsv('vestra-staff-charges.csv', [
                  ['VAR ID', 'Store', 'Staff code', 'Name', 'Role', 'Charge (₹)', 'Status', 'What happened', 'Their side', 'Raised at', 'Decided at'],
                  for (final ch in charges)
                    [ch['code'], store(ch['store_id']), ch['staff_code'], ch['name'], ch['role'], _money(ch['amount']),
                     caseStatusLabel(ch['status'] as String?), ch['details'], ch['reply_note'],
                     ch['at'], ch['decided_at']],
                ]),
                icon: const Icon(Icons.badge_outlined, size: 18),
                label: const Text('Staff charges CSV'),
              ),
            ],
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
                child: Wrap(spacing: 12, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  SizedBox(
                    width: 190,
                    child: DropdownButtonFormField<String>(
                      initialValue: _scope,
                      decoration: const InputDecoration(labelText: 'Show'),
                      items: [for (final e in _scopes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                      onChanged: (v) => setState(() {
                        _scope = v ?? 'india';
                        _pick = null;
                      }),
                    ),
                  ),
                  if (_scope != 'india')
                    SizedBox(
                      width: 300,
                      child: DropdownButtonFormField<String>(
                        key: ValueKey('$_scope-$pick'),
                        initialValue: pick,
                        isExpanded: true,
                        decoration: InputDecoration(labelText: _scopes[_scope]),
                        items: [for (final e in options.entries) DropdownMenuItem(value: e.key, child: Text(e.value, overflow: TextOverflow.ellipsis))],
                        onChanged: (v) => setState(() => _pick = v),
                      ),
                    ),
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
                StatTile('Charged to staff',
                    rupees(charges.where((ch) => ch['status'] == 'charged').fold<num>(0, (n, ch) => n + (ch['amount'] as num)))),
                StatTile('Cases to review', '${disputes.length}', tone: disputes.isEmpty ? null : c.warn),
              ]),
              if (disputes.isNotEmpty) ...[
                const SizedBox(height: 20),
                const SectionLabel('Damage cases to review'),
                const SizedBox(height: 8),
                for (final ch in disputes)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      onTap: () => open(ch['variance_id'] as String),
                      leading: const Icon(Icons.report_outlined),
                      title: Text('${ch['code']} · ${ch['staff_code'] ?? ''} ${ch['name']} (${ch['role']}) · ${store(ch['store_id'])}'),
                      subtitle: Text([
                        '${ch['details'] ?? ''}',
                        '${ch['photos']} photo${ch['photos'] == 1 ? '' : 's'}',
                        ch['reply_note'] == null ? 'no reply yet' : 'their side: "${ch['reply_note']}"',
                      ].join(' · '), maxLines: 2, overflow: TextOverflow.ellipsis),
                      trailing: Text(rupees(ch['amount'] as num), style: mono(context, weight: FontWeight.w700, color: c.warn)),
                    ),
                  ),
              ],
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
