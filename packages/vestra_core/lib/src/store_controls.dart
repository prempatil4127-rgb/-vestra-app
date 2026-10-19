import 'package:flutter/material.dart';

import 'api.dart';
import 'format.dart';
import 'theme.dart';
import 'widgets.dart';
import 'shell.dart';

String _ago(dynamic at) {
  final t = parseTime(at);
  if (t == null) return 'never';
  final m = DateTime.now().difference(t).inMinutes;
  return m < 1 ? 'just now' : (m < 60 ? '$m min ago' : '${m ~/ 60} h ${m % 60} min ago');
}

String _span(num? seconds) {
  final s = (seconds ?? 0).round();
  return s < 60 ? '$s s' : '${s ~/ 60} min';
}

/// One store's opening hours, pause state and rider-load auto-pause, with its recent pauses. Vestra Console passes
/// [editable] so central can change them; Store Console shows them read-only to the store's managers. [storeId] is
/// null in Store Console (the server gives the person's own store). [onEditRules] opens the all-store rule editor.
class StoreControls extends StatelessWidget {
  const StoreControls({super.key, this.storeId, this.editable = false, this.onEditRules});
  final String? storeId;
  final bool editable;
  final Future<void> Function(Json load)? onEditRules;

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 15),
        load: () async => asJson(asList(await api('ops_store_load', {'p_store': storeId})).first),
        builder: (context, s, reload) {
          final c = context.colors;
          final id = s['store_id'] as String?;
          final paused = s['paused_at'] != null;
          final hoursOpen = s['hours_open'] == true;
          final (status, color) = paused
              ? (
                  'Paused · ${switch (s['pause_reason']) {
                    'manual' => 'by Vestra',
                    'no_riders' => 'no rider online',
                    _ => 'too many orders per rider',
                  }}',
                  c.danger,
                )
              : hoursOpen
                  ? ('Open for orders', c.ok)
                  : ('Closed · outside opening hours', c.muted);

          Future<void> setHours() async {
            final opens = TextEditingController(text: '${s['opens_at']}');
            final closes = TextEditingController(text: '${s['closes_at']}');
            final ok = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: Text('${s['code']} opening hours'),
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
            await attempt(context,
                () => api('ops_set_store_hours', {'p_store': id, 'p_opens': opens.text.trim(), 'p_closes': closes.text.trim()}));
            await reload();
          }

          Future<void> pause(bool on) async {
            String? note;
            if (on) {
              note = await askText(context, 'Pause ${s['code']} for new orders?',
                  hint: 'Why: power cut, stock check, short of riders… The store team sees this.');
              if (note == null || !context.mounted) return;
            } else if (!await confirm(context, 'Reopen ${s['code']}?', 'Customers can order from ${s['name']} straight away.',
                yes: 'Reopen')) {
              return;
            }
            if (!context.mounted) return;
            await attempt(context, () => api('ops_pause_store', {'p_store': id, 'p_on': on, 'p_note': note}));
            await reload();
          }

          Widget card(String title, IconData icon, List<Widget> children, [Widget? action]) => Container(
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
              );

          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: c.surface,
                borderRadius: BorderRadius.circular(16),
                border: Border(left: BorderSide(color: color, width: 4)),
              ),
              child: Row(children: [
                Icon(paused ? Icons.pause_circle_rounded : (hoursOpen ? Icons.storefront_rounded : Icons.nights_stay_outlined),
                    color: color, size: 36),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('${s['name']} · ${s['code']}', style: context.text.bodySmall),
                    Text(status, style: context.text.titleMedium?.copyWith(color: color)),
                    if (paused)
                      Text([
                        'since ${_ago(s['paused_at'])}',
                        if (s['pause_note'] != null) '${s['pause_note']}',
                        if (s['pause_reason'] != 'manual') 'reopens by itself once riders free up',
                      ].join(' · '), style: context.text.bodySmall),
                  ]),
                ),
                if (editable)
                  paused
                      ? FilledButton.icon(onPressed: () => pause(false), icon: const Icon(Icons.play_arrow_rounded), label: const Text('Reopen'))
                      : OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(foregroundColor: c.danger),
                          onPressed: () => pause(true),
                          icon: const Icon(Icons.pause_rounded),
                          label: const Text('Pause orders'),
                        ),
              ]),
            ),
            const SizedBox(height: 14),
            LayoutBuilder(builder: (context, box) {
              final hours = card('Opening hours', Icons.schedule_rounded, [
                Text('${s['opens_at']} to ${s['closes_at']}', style: mono(context, size: 24, weight: FontWeight.w800)),
                Text('Indian time, every day. Outside these hours the store takes no orders.', style: context.text.bodySmall),
              ], editable ? TextButton(onPressed: setHours, child: const Text('Change')) : null);
              final load = card('Rider-load auto-pause', Icons.speed_rounded, [
                Text(
                  'Stops new orders when there are ${s['pause_above']} or more orders waiting per free rider '
                  '${s['pause_no_riders'] == true ? 'or no rider is online ' : ''}for ${_span(s['hold_s'] as num?)}, '
                  'and reopens at ${s['resume_below']}. ${s['auto_pause'] == true ? 'On' : 'Off'} for this store.',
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
                if (editable && onEditRules != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () async {
                        await onEditRules!(s);
                        await reload();
                      },
                      icon: const Icon(Icons.tune_rounded, size: 18),
                      label: const Text('Change the rules (all stores)'),
                    ),
                  ),
              ], editable
                  ? Switch(
                      value: s['auto_pause'] == true,
                      onChanged: (on) async {
                        await attempt(context, () => api('ops_set_auto_pause', {'p_store': id, 'p_on': on}));
                        await reload();
                      },
                    )
                  : StatusPill(s['auto_pause'] == true ? 'On' : 'Off', color: s['auto_pause'] == true ? c.ok : c.muted));
              return box.maxWidth >= 760
                  ? IntrinsicHeight(
                      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Expanded(child: hours),
                        const SizedBox(width: 14),
                        Expanded(child: load),
                      ]),
                    )
                  : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [hours, const SizedBox(height: 14), load]);
            }),
            const SizedBox(height: 22),
            const SectionLabel('Recent pauses'),
            const SizedBox(height: 8),
            TableCard(columns: const ['When', 'What', 'Why', 'Waiting', 'Free riders'], empty: 'No pauses yet.', rows: [
              for (final e in asList(s['recent']))
                DataRow(cells: [
                  DataCell(Text(_ago(e['at']))),
                  DataCell(Text(e['kind'] == 'paused' ? 'Paused' : 'Reopened')),
                  DataCell(Text(switch (e['reason']) {
                    'manual' => 'By Vestra',
                    'no_riders' => 'No rider online',
                    'load' => 'Rider load ${e['load_factor']}',
                    _ => '—',
                  })),
                  DataCell(Text('${e['waiting'] ?? '—'}')),
                  DataCell(Text('${e['free_riders'] ?? '—'}')),
                ]),
            ]),
          ]);
        },
      );
}
