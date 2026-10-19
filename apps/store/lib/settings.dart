import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'pages.dart' show roleLabel;
import 'picks.dart';

// Store settings (read-only: central runs hours, pausing and auto-pause from the console) and the team, which the
// store manager runs within the seats. The server checks both.

String _when(dynamic at) {
  final t = parseTime(at);
  return t == null ? 'never' : '${mins(DateTime.now().difference(t).inSeconds)} ago';
}

String _phone(dynamic p) {
  final s = '${p ?? ''}';
  return s.length == 12 && s.startsWith('91') ? '+91 ${s.substring(2, 7)} ${s.substring(7)}' : s;
}

/// The store's hours, pause state and auto-pause, read-only: Vestra's central team sets them from the console.
class StoreSettingsPage extends StatelessWidget {
  const StoreSettingsPage({super.key});

  @override
  Widget build(BuildContext context) => const PageFrame(
        title: 'Store settings',
        subtitle: 'Opening hours, pausing and rider-load auto-pause are set by Vestra\'s central team. '
            'Ask your Vestra lead to change them.',
        children: [StoreControls()],
      );
}

/// The store manager's team: seats per role, the people and invites, adding and removing, and the change log.
class TeamPage extends StatelessWidget {
  const TeamPage({super.key, required this.storeId});
  final String storeId;

  static const _roles = ['store_staff', 'assistant_store_manager', 'fleet_coordinator'];

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 30),
        load: () async => asJson(await api('ops_store_access', {'p_store': storeId})),
        builder: (context, t, reload) {
          final c = context.colors;
          final seats = [for (final s in asList(t['seats'])) asJson(s)];
          final people = [for (final p in asList(t['people'])) asJson(p)];

          Future<void> add() async {
            final phone = TextEditingController();
            final name = TextEditingController();
            var role = _roles.first;
            final ok = await showDialog<bool>(
              context: context,
              builder: (context) => StatefulBuilder(
                builder: (context, set) => AlertDialog(
                  title: const Text('Add to the team'),
                  content: SizedBox(
                    width: 360,
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      TextField(
                        controller: phone,
                        keyboardType: TextInputType.phone,
                        decoration: const InputDecoration(labelText: 'Mobile number', prefixText: '+91 '),
                      ),
                      const SizedBox(height: 12),
                      TextField(controller: name, decoration: const InputDecoration(labelText: 'Name')),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<String>(
                        initialValue: role,
                        decoration: const InputDecoration(labelText: 'Role'),
                        items: [for (final r in _roles) DropdownMenuItem(value: r, child: Text(roleLabel(r)))],
                        onChanged: (v) => set(() => role = v ?? role),
                      ),
                      const SizedBox(height: 10),
                      Text('They sign in to Store Console with this number. Someone who hasn\'t signed up yet gets access on '
                          'their first sign-in.', style: context.text.bodySmall),
                    ]),
                  ),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                    FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Add')),
                  ],
                ),
              ),
            );
            if (ok != true || !context.mounted) return;
            final r = await attempt(context, () => api('ops_store_add_person', {
                  'p_store': storeId, 'p_phone': phone.text.trim(), 'p_role': role,
                  'p_name': name.text.trim().isEmpty ? null : name.text.trim(),
                }));
            if (r != null && context.mounted) showNote(context, '${name.text.trim().isEmpty ? 'They' : name.text.trim()} can sign in now.');
            await reload();
          }

          Future<void> remove(Json p) async {
            if (!await confirm(context, 'Remove ${p['name'] ?? p['phone']}?',
                'They lose access to Store Console straight away and their seat frees up.', yes: 'Remove')) {
              return;
            }
            if (!context.mounted) return;
            await attempt(context, () => api('ops_store_remove_person', {'p_store': storeId, 'p_phone': p['phone']}));
            await reload();
          }

          return PageFrame(
            title: 'Team',
            subtitle: '${asJson(t['store'])['name']} · seats are set by Vestra',
            actions: [FilledButton.icon(onPressed: add, icon: const Icon(Icons.person_add_alt_1_rounded, size: 18), label: const Text('Add person'))],
            children: [
              Wrap(spacing: 10, runSpacing: 10, children: [
                for (final s in seats)
                  StatTile(roleLabel(s['role']), '${s['used']} of ${s['seats']}',
                      tone: (s['used'] as num) >= (s['seats'] as num) ? c.warn : c.ok),
              ]),
              const SizedBox(height: 22),
              const SectionLabel('People'),
              const SizedBox(height: 8),
              TableCard(columns: const ['Name', 'Mobile', 'Role', 'Status', 'Last active', ''], empty: 'Nobody yet.', rows: [
                for (final p in people)
                  DataRow(cells: [
                    DataCell(Text('${p['name'] ?? '—'}')),
                    monoCell(context, _phone(p['phone'])),
                    DataCell(Text(roleLabel(p['role']))),
                    DataCell(StatusPill(p['status'] == 'invited' ? 'Invited' : 'Active', color: p['status'] == 'invited' ? c.warn : c.ok)),
                    DataCell(Text(p['status'] == 'invited' ? 'not signed in yet' : _when(p['last_active_at']))),
                    DataCell(p['role'] == 'store_manager'
                        ? const SizedBox.shrink()
                        : IconButton(tooltip: 'Remove', onPressed: () => remove(p), icon: Icon(Icons.person_remove_outlined, color: c.danger))),
                  ]),
              ]),
              const SizedBox(height: 22),
              const SectionLabel('Changes'),
              const SizedBox(height: 8),
              TableCard(columns: const ['When', 'What', 'Who', 'Role', 'By'], empty: 'No changes yet.', rows: [
                for (final l in asList(t['log']).take(20))
                  DataRow(cells: [
                    DataCell(Text(_when(l['at']))),
                    DataCell(Text(humanize(l['action'] as String? ?? ''))),
                    DataCell(Text('${l['name'] ?? l['phone']}')),
                    DataCell(Text(roleLabel(l['role']))),
                    DataCell(Text('${l['by'] ?? 'Vestra'}')),
                  ]),
              ]),
            ],
          );
        },
      );
}
