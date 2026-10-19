import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'pages.dart' show roleLabel;
import 'picks.dart';

// Store settings (hours, pause and resume, auto-pause) and the team. The store manager changes them; assistant
// managers see the settings. The server checks both.

String _when(dynamic at) {
  final t = parseTime(at);
  return t == null ? 'never' : '${mins(DateTime.now().difference(t).inSeconds)} ago';
}

String _phone(dynamic p) {
  final s = '${p ?? ''}';
  return s.length == 12 && s.startsWith('91') ? '+91 ${s.substring(2, 7)} ${s.substring(7)}' : s;
}

class StoreSettingsPage extends StatelessWidget {
  const StoreSettingsPage({super.key, required this.manager});
  final bool manager;

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 15),
        load: () async => asJson(asList(await api('ops_store_load')).first),
        builder: (context, s, reload) {
          final c = context.colors;
          final paused = s['paused_at'] != null;
          final hoursOpen = s['hours_open'] == true;
          final (status, color) = paused
              ? ('Paused · ${s['pause_reason'] == 'manual' ? 'by the store' : s['pause_reason'] == 'no_riders' ? 'no rider online' : 'too many orders per rider'}', c.danger)
              : hoursOpen
                  ? ('Open for orders', c.ok)
                  : ('Closed (outside hours)', c.muted);

          Future<void> setHours() async {
            final opens = TextEditingController(text: '${s['opens_at']}');
            final closes = TextEditingController(text: '${s['closes_at']}');
            final ok = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Store hours'),
                content: SizedBox(
                  width: 320,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    TextField(controller: opens, decoration: const InputDecoration(labelText: 'Opens (24-hour, like 08:00)')),
                    const SizedBox(height: 12),
                    TextField(controller: closes, decoration: const InputDecoration(labelText: 'Closes (like 23:30)')),
                  ]),
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Save')),
                ],
              ),
            );
            if (ok != true || !context.mounted) return;
            await attempt(context, () => api('store_set_hours', {'p_opens': opens.text.trim(), 'p_closes': closes.text.trim()}));
            await reload();
          }

          Future<void> pause(bool on) async {
            String? note;
            if (on) {
              note = await askText(context, 'Pause ${s['name']}?', hint: 'Why: power cut, stock check, short of riders…');
              if (note == null || !context.mounted) return;
            } else if (!await confirm(context, 'Take orders again?', 'Customers can order from ${s['name']} straight away.', yes: 'Resume')) {
              return;
            }
            if (!context.mounted) return;
            await attempt(context, () => api('store_pause', {'p_on': on, 'p_note': note}));
            await reload();
          }

          return PageFrame(
            title: 'Store settings',
            subtitle: '${s['name']} · ${s['code']}${manager ? '' : ' · only the store manager can change these'}',
            children: [
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border(left: BorderSide(color: color, width: 4)),
                ),
                child: Row(children: [
                  Icon(paused ? Icons.pause_circle_rounded : (hoursOpen ? Icons.storefront_rounded : Icons.nights_stay_outlined), color: color, size: 36),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(status, style: context.text.titleMedium?.copyWith(color: color)),
                      if (paused)
                        Text([
                          'since ${_when(s['paused_at'])}',
                          if (s['pause_note'] != null) '${s['pause_note']}',
                          if (s['pause_reason'] != 'manual') 'reopens by itself once riders free up',
                        ].join(' · '), style: context.text.bodySmall),
                    ]),
                  ),
                  if (manager)
                    paused
                        ? FilledButton.icon(onPressed: () => pause(false), icon: const Icon(Icons.play_arrow_rounded), label: const Text('Resume'))
                        : OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(foregroundColor: c.danger),
                            onPressed: () => pause(true),
                            icon: const Icon(Icons.pause_rounded),
                            label: const Text('Pause orders')),
                ]),
              ),
              const SizedBox(height: 14),
              LayoutBuilder(builder: (context, box) {
                final w = box.maxWidth >= 760 ? (box.maxWidth - 14) / 2 : box.maxWidth;
                Widget card(String title, IconData icon, List<Widget> children, [Widget? action]) => SizedBox(
                      width: w,
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Row(children: [
                            Icon(icon, size: 18, color: c.accent),
                            const SizedBox(width: 8),
                            Expanded(child: Text(title, style: context.text.titleSmall)),
                            ?action,
                          ]),
                          const SizedBox(height: 10),
                          ...children,
                        ]),
                      ),
                    );
                return Wrap(spacing: 14, runSpacing: 14, children: [
                  card('Opening hours', Icons.schedule_rounded, [
                    Text('${s['opens_at']} to ${s['closes_at']}', style: mono(context, size: 24, weight: FontWeight.w800)),
                    Text('Indian time, every day', style: context.text.bodySmall),
                  ], manager ? TextButton(onPressed: setHours, child: const Text('Change')) : null),
                  card('Rider-load auto-pause', Icons.speed_rounded, [
                    Text(
                      'Stops new orders when there are more than ${s['pause_above']} orders waiting per free rider '
                      '${s['pause_no_riders'] == true ? 'or no rider is online ' : ''}for ${mins(s['hold_s'] as num?)}, '
                      'and reopens below ${s['resume_below']}.',
                      style: context.text.bodySmall,
                    ),
                    const SizedBox(height: 10),
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      StatusPill('Load ${s['load_factor'] ?? '—'}', color: c.accent),
                      StatusPill('${s['waiting'] ?? 0} waiting', color: c.warn),
                      StatusPill('${s['free_riders'] ?? 0} free riders', color: c.ok),
                      StatusPill('${s['online_riders'] ?? 0} online', color: c.drone),
                      StatusPill('${s['pauses_today'] ?? 0} pauses today', color: c.muted),
                    ]),
                  ], Switch(
                    value: s['auto_pause'] == true,
                    onChanged: !manager
                        ? null
                        : (on) async {
                            await attempt(context, () => api('ops_set_auto_pause', {'p_store': s['store_id'], 'p_on': on}));
                            await reload();
                          },
                  )),
                ]);
              }),
              const SizedBox(height: 22),
              const SectionLabel('Recent pauses'),
              const SizedBox(height: 8),
              TableCard(columns: const ['When', 'What', 'Why', 'Waiting', 'Free riders'], empty: 'No pauses yet.', rows: [
                for (final e in asList(s['recent']))
                  DataRow(cells: [
                    DataCell(Text(_when(e['at']))),
                    DataCell(Text(e['kind'] == 'paused' ? 'Paused' : 'Reopened')),
                    DataCell(Text(switch (e['reason']) {
                      'manual' => 'By the store',
                      'no_riders' => 'No rider online',
                      'load' => 'Rider load ${e['load_factor']}',
                      _ => '—',
                    })),
                    DataCell(Text('${e['waiting'] ?? '—'}')),
                    DataCell(Text('${e['free_riders'] ?? '—'}')),
                  ]),
              ]),
            ],
          );
        },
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
