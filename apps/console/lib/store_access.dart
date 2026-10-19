import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';


// Store access: who can use Store Console at each store. Central sets seats per role per store code and adds or
// removes people; every change is logged.

const storeRoles = {
  'store_staff': ('Picker', Icons.shopping_basket_outlined),
  'assistant_store_manager': ('Assistant manager', Icons.supervisor_account_outlined),
  'store_manager': ('Store manager', Icons.badge_outlined),
  'fleet_coordinator': ('Fleet coordinator', Icons.two_wheeler_rounded),
};

String _role(dynamic r) => storeRoles[r]?.$1 ?? humanize(r as String?);

class StoreAccessPage extends StatefulWidget {
  const StoreAccessPage({super.key});

  @override
  State<StoreAccessPage> createState() => _StoreAccessPageState();
}

class _StoreAccessPageState extends State<StoreAccessPage> {
  String? _store;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => [for (final s in asList(await api('list_stores'))) asJson(s)],
    builder: (context, stores, _) {
      final id = _store ?? stores.firstOrNull?['id'] as String?;
      return PageFrame(
        title: 'Store access',
        subtitle:
            'Who can use Store Console at each store. Set how many people each role can have, then add them by phone. '
            'People not signed up yet are invited and get access on their first sign-in.',
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final s in stores)
                ChoiceChip(
                  avatar: const Icon(Icons.store_mall_directory_outlined, size: 18),
                  label: Text('${s['code']} · ${s['name']}'),
                  selected: id == s['id'],
                  onSelected: (_) => setState(() => _store = s['id'] as String),
                ),
            ],
          ),
          const SizedBox(height: 16),
          if (id != null) _StoreAccess(key: ValueKey(id), storeId: id),
        ],
      );
    },
  );
}

class _StoreAccess extends StatelessWidget {
  const _StoreAccess({super.key, required this.storeId});
  final String storeId;

  @override
  Widget build(BuildContext context) => Live<Json>(
    every: const Duration(seconds: 30),
    load: () async => asJson(await api('ops_store_access', {'p_store': storeId})),
    builder: (context, a, reload) {
      final c = context.colors;
      final seats = [for (final s in asList(a['seats'])) asJson(s)];
      final people = [for (final p in asList(a['people'])) asJson(p)];
      final log = [for (final l in asList(a['log'])) asJson(l)];
      final code = asJson(a['store'])['code'];

      Future<void> setSeats(Json s) async {
        final v = await askText(context, '${_role(s['role'])} seats at $code', initial: '${s['seats']}');
        final n = int.tryParse(v?.trim() ?? '');
        if (n == null || !context.mounted) return;
        await attempt(context, () => api('ops_set_store_seats', {'p_store': storeId, 'p_role': s['role'], 'p_seats': n}));
        await reload();
      }

      Future<void> add() async {
        final r = await showDialog<(String, String, String)>(context: context, builder: (_) => _AddPerson(seats: seats));
        if (r == null || !context.mounted) return;
        await attempt(
          context,
          () => api('ops_store_add_person', {'p_store': storeId, 'p_phone': r.$1, 'p_name': r.$2, 'p_role': r.$3}),
        );
        await reload();
      }

      Future<void> remove(Json p) async {
        if (!await confirm(
          context,
          'Remove ${p['name'] ?? '+${p['phone']}'} from $code?',
          p['status'] == 'invited'
              ? 'Their invite is cancelled and the seat is freed.'
              : 'They lose Store Console access straight away and the seat is freed. Their history stays.',
          yes: 'Remove',
        )) {
          return;
        }
        if (!context.mounted) return;
        await attempt(context, () => api('ops_store_remove_person', {'p_store': storeId, 'p_phone': p['phone']}));
        await reload();
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(child: SectionLabel('Seats')),
              FilledButton.icon(onPressed: add, icon: const Icon(Icons.person_add_alt_1_rounded, size: 18), label: const Text('Add person')),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final s in seats)
                SizedBox(
                  width: 230,
                  child: StatTile(
                    '${_role(s['role'])} · tap to change',
                    '${s['used']} / ${s['seats']}',
                    tone: (s['used'] as num) >= (s['seats'] as num) ? c.warn : null,
                    onTap: () => setSeats(s),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 22),
          const SectionLabel('People'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'Nobody has Store Console access at $code yet.',
            columns: const ['Name', 'Phone', 'Role', 'Status', 'Last active', ''],
            rows: [
              for (final p in people)
                DataRow(
                  cells: [
                    DataCell(Text(p['name'] as String? ?? '—')),
                    monoCell(context, '+${p['phone']}'),
                    DataCell(Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(storeRoles[p['role']]?.$2 ?? Icons.person_outline, size: 18, color: c.muted),
                        const SizedBox(width: 6),
                        Text(_role(p['role'])),
                      ],
                    )),
                    DataCell(
                      p['status'] == 'invited'
                          ? StatusPill('Invited, not signed in', color: c.warn)
                          : StatusPill('Active', color: c.ok),
                    ),
                    DataCell(Text(p['last_active_at'] == null ? '—' : dayAndTime(p['last_active_at']))),
                    DataCell(
                      TextButton(
                        style: TextButton.styleFrom(foregroundColor: c.danger),
                        onPressed: () => remove(p),
                        child: const Text('Remove'),
                      ),
                    ),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 22),
          const SectionLabel('Access log'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'No changes yet.',
            columns: const ['When', 'What', 'By'],
            rows: [
              for (final l in log)
                DataRow(
                  cells: [
                    DataCell(Text(dayAndTime(l['at']))),
                    DataCell(SizedBox(width: 520, child: Text(_describe(l)))),
                    DataCell(Text(l['by'] as String? ?? 'System')),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );

  static String _describe(Json l) {
    final who = l['name'] ?? '+${l['phone']}';
    final d = asJson(l['detail'] ?? {});
    return switch (l['action']) {
      'added' => 'Added $who as ${_role(l['role'])}',
      'invited' => 'Invited $who as ${_role(l['role'])}',
      'moved_in' => 'Moved $who here from ${d['from']} as ${_role(l['role'])}',
      'moved_out' => 'Moved $who to ${d['to']}',
      'role_changed' => 'Changed $who from ${_role(d['from'])} to ${_role(l['role'])}',
      'removed' => 'Removed $who (${_role(l['role'])})${d['invite'] == true ? ', invite cancelled' : ''}',
      'seats' => '${_role(l['role'])} seats ${d['from']} → ${d['to']}',
      _ => humanize(l['action'] as String?),
    };
  }
}

class _AddPerson extends StatefulWidget {
  const _AddPerson({required this.seats});
  final List<Json> seats;

  @override
  State<_AddPerson> createState() => _AddPersonState();
}

class _AddPersonState extends State<_AddPerson> {
  final _phone = TextEditingController();
  final _name = TextEditingController();
  String _role = 'store_staff';

  @override
  void dispose() {
    _phone.dispose();
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Add person'),
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _phone,
            autofocus: true,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(labelText: 'Mobile number', prefixText: '+91 '),
          ),
          const SizedBox(height: 12),
          TextField(controller: _name, decoration: const InputDecoration(labelText: 'Name')),
          const SizedBox(height: 16),
          Text('Role', style: context.text.titleSmall),
          const SizedBox(height: 6),
          RadioGroup<String>(
            groupValue: _role,
            onChanged: (v) => setState(() => _role = v!),
            child: Column(
              children: [
                for (final s in widget.seats)
                  RadioListTile<String>(
                    contentPadding: EdgeInsets.zero,
                    value: s['role'] as String,
                    enabled: (s['used'] as num) < (s['seats'] as num),
                    title: Text(storeRoles[s['role']]?.$1 ?? humanize(s['role'] as String)),
                    subtitle: Text(
                      (s['used'] as num) >= (s['seats'] as num)
                          ? 'No free seat (${s['used']} of ${s['seats']})'
                          : '${(s['seats'] as num) - (s['used'] as num)} of ${s['seats']} seats free',
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        onPressed: () => Navigator.pop(context, (_phone.text, _name.text, _role)),
        child: const Text('Add'),
      ),
    ],
  );
}
