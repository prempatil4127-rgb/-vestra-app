import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'store_scope.dart';

// Store tickets: what stores tell Vestra really happened with a product, for all of India, a city, a cluster or one
// store. Central approves (any charge is deducted then) or rejects each one, waives a deduction later, and exports
// tickets and deductions (for payroll). The server gives every store's tickets; this page narrows.

class StoreTicketsPage extends StatefulWidget {
  const StoreTicketsPage({super.key});

  @override
  State<StoreTicketsPage> createState() => _StoreTicketsPageState();
}

class _StoreTicketsPageState extends State<StoreTicketsPage> {
  String _scope = 'india';
  String? _pick;
  String? _status = 'open';
  String? _team;
  String? _reason;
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
    key: ValueKey('$_status|$_team|$_reason|$_query|$_days'),
    every: const Duration(seconds: 60),
    load: () async => asJson(
      await api('ops_store_tickets', {'p_status': _status, 'p_team': _team, 'p_reason': _reason, 'p_query': _query, 'p_days': _days}),
    ),
    builder: (context, d, reload) {
      final c = context.colors;
      final (options, pick, stores) = narrowStores(asList(d['stores']), _scope, _pick);
      final tickets = [
        for (final t in asList(d['tickets']))
          if (stores.containsKey(asJson(t['store'])['id'])) t,
      ];
      final openByTeam = asJson(d['open_by_team']);

      Future<void> open(Json t) async {
        await Navigator.push(context, MaterialPageRoute(builder: (_) => TicketScreen(id: t['id'] as String, central: true)));
        await reload();
      }

      return PageFrame(
        title: 'Store tickets',
        subtitle: '${_scope == 'india' ? 'All of India' : options[pick] ?? ''} · last $_days days and every open ticket',
        actions: [
          OutlinedButton.icon(
            onPressed: () => saveCsv('vestra-store-tickets.csv', [
              [
                'Ticket',
                'Store',
                'Team',
                'What happened',
                'Status',
                'Item',
                'SKU',
                'Pieces',
                'VAR ID',
                'Order',
                'Staff code',
                'Name',
                'Role',
                'Charge (₹)',
                'Details',
                'Their side',
                'Vestra',
                'Raised by',
                'Raised at',
                'Decided at',
              ],
              for (final t in tickets)
                [
                  t['code'],
                  asJson(t['store'])['code'],
                  ticketTeams[t['team']],
                  ticketReasons[t['reason']],
                  ticketStatusLabel(t['status'] as String?),
                  asJson(t['product'])['title'],
                  asJson(t['product'])['sku_code'],
                  t['qty'],
                  t['variance'] == null ? null : asJson(t['variance'])['code'],
                  t['order_no'],
                  t['person'] == null ? null : asJson(t['person'])['code'],
                  t['person'] == null ? null : asJson(t['person'])['name'],
                  t['person'] == null ? null : asJson(t['person'])['role'],
                  csvMoney(t['amount']),
                  t['details'],
                  t['reply_note'],
                  t['decision_note'],
                  t['raised_by'],
                  t['at'],
                  t['decided_at'],
                ],
            ]),
            icon: const Icon(Icons.download_rounded, size: 18),
            label: const Text('Tickets CSV'),
          ),
          OutlinedButton.icon(
            // Every approved charge in the period and scope, whatever the list is filtered to.
            onPressed: () async {
              final all = await attempt(
                context,
                () async => asJson(await api('ops_store_tickets', {'p_status': 'approved', 'p_days': _days})),
              );
              if (all == null) return;
              saveCsv('vestra-deductions.csv', [
                ['Staff code', 'Name', 'Role', 'Store', 'Ticket', 'Deducted (₹)', 'Approved at'],
                for (final t in asList(all['tickets']))
                  if (t['amount'] != null && t['person'] != null && stores.containsKey(asJson(t['store'])['id']))
                    [
                      asJson(t['person'])['code'],
                      asJson(t['person'])['name'],
                      asJson(t['person'])['role'],
                      asJson(t['store'])['code'],
                      t['code'],
                      csvMoney(t['amount']),
                      t['decided_at'],
                    ],
              ]);
            },
            icon: const Icon(Icons.badge_outlined, size: 18),
            label: const Text('Deductions CSV'),
          ),
        ],
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
            child: Wrap(
              spacing: 12,
              runSpacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ...scopePickers(
                  _scope,
                  pick,
                  options,
                  (scope, p) => setState(() {
                    _scope = scope;
                    _pick = p;
                  }),
                ),
                SizedBox(
                  width: 220,
                  child: DropdownButtonFormField<String?>(
                    key: ValueKey('team-$_team'),
                    initialValue: _team,
                    decoration: const InputDecoration(labelText: 'Team'),
                    items: [
                      const DropdownMenuItem(value: null, child: Text('Every team')),
                      for (final e in ticketTeams.entries) DropdownMenuItem(value: e.key, child: Text(e.value)),
                    ],
                    onChanged: (v) => setState(() => _team = v),
                  ),
                ),
                SizedBox(
                  width: 220,
                  child: DropdownButtonFormField<String?>(
                    key: ValueKey('reason-$_reason'),
                    initialValue: _reason,
                    decoration: const InputDecoration(labelText: 'What happened'),
                    items: [
                      const DropdownMenuItem(value: null, child: Text('Anything')),
                      for (final e in ticketReasons.entries) DropdownMenuItem(value: e.key, child: Text(e.value)),
                    ],
                    onChanged: (v) => setState(() => _reason = v),
                  ),
                ),
                for (final n in [7, 30, 90])
                  ChoiceChip(label: Text('$n days'), selected: _days == n, onSelected: (_) => setState(() => _days = n)),
                SizedBox(
                  width: 280,
                  child: TextField(
                    controller: _search,
                    decoration: const InputDecoration(
                      labelText: 'TKT, VAR or order ID, staff code, SKU',
                      prefixIcon: Icon(Icons.search_rounded),
                    ),
                    onSubmitted: (t) => setState(() => _query = t.trim().isEmpty ? null : t.trim()),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final e in ticketTeams.entries)
                StatTile(
                  'Open · ${e.value}',
                  '${openByTeam[e.key] ?? 0}',
                  tone: (openByTeam[e.key] as num? ?? 0) > 0 ? c.warn : null,
                  onTap: () => setState(() {
                    _team = e.key;
                    _status = 'open';
                  }),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final s in {'open': 'Open', 'closed': 'Decided', null: 'All'}.entries)
                ChoiceChip(label: Text(s.value), selected: _status == s.key, onSelected: (_) => setState(() => _status = s.key)),
              if (_query != null)
                InputChip(
                  label: Text(_query!),
                  onDeleted: () => setState(() {
                    _query = null;
                    _search.clear();
                  }),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (tickets.isEmpty) Text('No tickets here.', style: context.text.bodySmall),
          for (final t in tickets) TicketCard(t: t, showStore: true, onTap: () => open(t)),
        ],
      );
    },
  );
}
