import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'order_sheets.dart';
import 'picks.dart';

// The store's riders, for the fleet coordinator (and, to look, assistant managers and the manager). These call the
// console's rider functions, which give a store person only their own store's riders and allow only their role's
// steps. The cash page is copied from the partner app's store mode, which goes when Store Console replaces it.

(String, Color) _state(BuildContext context, String s) {
  final c = context.colors;
  return switch (s) {
    'sos' => ('SOS', c.danger),
    'idle' => ('Free at store', c.ok),
    'offered' => ('Order offered', c.warn),
    'to_store' => ('Going to pick up', c.drone),
    'delivering' => ('Delivering', c.accent),
    'cash_limit' => ('Cash limit, no orders', c.danger),
    'returning' => ('Returning', const Color(0xFF7A6FF0)),
    'no_signal' => ('No signal', c.muted),
    _ => ('Offline', c.line),
  };
}

/// Rider groups, each a column on the board: riders needing help (shown only when someone does), at the store, out
/// delivering, on the way to the store, and offline.
const _columns = [
  ('Needs help', Icons.sos_rounded, ['sos']),
  ('Active at the store', Icons.storefront_outlined, ['idle', 'offered', 'cash_limit']),
  ('Ongoing deliveries', Icons.delivery_dining_rounded, ['delivering']),
  ('Coming to the store', Icons.u_turn_left_rounded, ['to_store', 'returning']),
  ('Offline', Icons.cloud_off_rounded, ['no_signal', 'offline']),
];

/// How many riders a board column shows before "View all".
const _perColumn = 4;

/// The store's riders now: today's numbers, alerts, riders by group (a board of columns, or one group in full), and
/// orders going by rider with their distance and a live-track button.
class RidersPage extends StatefulWidget {
  const RidersPage({super.key, required this.role});
  final String role;

  @override
  State<RidersPage> createState() => _RidersPageState();
}

class _RidersPageState extends State<RidersPage> {
  String? _group; // the group shown in full; null shows every group as a column

  bool get _fleet => widget.role == 'fleet_coordinator';
  bool get _assigns => _fleet || widget.role == 'store_manager';

  void _track(String rider) => showDialog<void>(context: context, builder: (_) => _TrackDialog(rider: rider));

  // A list of riders (all, or those online) with their state, order, phone and a track button.
  void _riderList(String title, List<Json> riders) => showDialog<void>(
        context: context,
        builder: (context) => StoreSheet(
          title: title,
          subtitle: '${riders.length} rider${riders.length == 1 ? '' : 's'}',
          child: riders.isEmpty
              ? const Padding(padding: EdgeInsets.all(32), child: Text('Nobody here right now.', textAlign: TextAlign.center))
              : ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.all(16),
                  itemCount: riders.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, i) {
                    final r = riders[i];
                    final (label, color) = _state(context, r['state'] as String? ?? 'offline');
                    return Container(
                      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                      decoration: BoxDecoration(color: context.colors.bg, borderRadius: BorderRadius.circular(12)),
                      child: Row(children: [
                        CircleAvatar(
                            radius: 16,
                            backgroundColor: color.withValues(alpha: 0.18),
                            child: Icon(Icons.two_wheeler_rounded, size: 16, color: color)),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Flexible(child: Text('${r['name'] ?? 'Rider'}', style: context.text.titleSmall, overflow: TextOverflow.ellipsis)),
                              const SizedBox(width: 8),
                              StatusPill(label, color: color),
                            ]),
                            Text([
                              '${r['phone'] ?? ''}',
                              '${r['done_today'] ?? 0} delivered today',
                              if (r['vehicle_no'] != null) '${r['vehicle_no']}',
                            ].where((x) => x.isNotEmpty).join(' · '), style: context.text.bodySmall),
                          ]),
                        ),
                        if (r['order_id'] != null)
                          TextButton(
                            onPressed: () => showOrderDetail(context, r['order_id'] as String, onTrack: _track),
                            child: Text('${r['order_no']}', style: mono(context, weight: FontWeight.w700, color: context.colors.accent)),
                          ),
                        IconButton(
                          tooltip: 'Track',
                          onPressed: r['lat'] == null ? null : () => _track(r['user_id'] as String),
                          icon: Icon(Icons.location_on_rounded, color: context.colors.accent),
                        ),
                      ]),
                    );
                  },
                ),
        ),
      );

  @override
  Widget build(BuildContext context) => Live<(Json, Json, Json, Json)>(
        every: const Duration(seconds: 10),
        load: () async => (
          asJson(await api('ops_fleet')),
          asJson(await api('store_board')),
          asJson(await api('ops_rider_skips')),
          asJson(await api('store_orders_today')),
        ),
        builder: (context, data, reload) {
          final (fleet, board, skips, today) = data;
          final c = context.colors;
          final store = asJson(board['store']);
          final riders = [for (final r in asList(fleet['riders'])) asJson(r)];
          final incidents = [for (final i in asList(fleet['incidents'])) asJson(i)].where((i) => i['status'] != 'resolved').toList();
          final skipsBy = {for (final r in asList(skips['riders'])) r['user_id']: asJson(r)};
          final active = [for (final o in asList(board['orders'])) asJson(o)];
          final byRider = active
              .where((o) => o['delivery_mode'] == 'rider' && ['confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived'].contains(o['status']))
              .toList();
          bool isLate(Json o) => parseTime(o['eta_at'])?.isBefore(DateTime.now()) ?? false;
          final late = active.where(isLate).toList();
          final breached = [for (final s in asList(asJson(board['sla'])['steps'])) asJson(s)].where((s) => s['state'] == 'breached').toList();
          final online = riders.where((r) => !['offline', 'no_signal'].contains(r['state'])).length;
          final groups = _columns.where((g) => g.$3.first != 'sos' || riders.any((r) => r['state'] == 'sos')).toList();
          List<Json> inGroup(List<String> states) => riders.where((r) => states.contains(r['state'])).toList();
          final focus = groups.where((g) => g.$1 == _group).firstOrNull;

          Future<void> act(Json o, String action, [String? rider]) async {
            final reason = await askText(context, action == 'assign' ? 'Why give ${o['order_no']} by hand?' : 'Why take the rider off ${o['order_no']}?',
                hint: 'Goes into the order\'s timeline');
            if (reason == null || reason.trim().length < 3 || !context.mounted) return;
            await attempt(context, () => api('ops_order_action', {
                  'p_order': o['id'], 'p_action': action, 'p_reason': reason.trim(),
                  'p': {'rider_id': ?rider},
                }));
            await reload();
          }

          Future<void> assign(Json o) async {
            final free = riders.where((r) => ['idle', 'returning', 'offered'].contains(r['state'])).toList();
            final pick = await showDialog<String>(
              context: context,
              builder: (context) => SimpleDialog(title: Text('Give ${o['order_no']} to'), children: [
                if (free.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('No rider is free right now.')),
                for (final r in free)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, r['user_id'] as String),
                    child: Text('${r['name']} · ${_state(context, r['state'] as String).$1}'),
                  ),
              ]),
            );
            if (pick != null && context.mounted) await act(o, 'assign', pick);
          }

          Widget riderCard(Json r) {
            final (label, color) = _state(context, r['state'] as String);
            final sk = skipsBy[r['user_id']];
            final offline = ['offline', 'no_signal'].contains(r['state']);
            final name = r['name'] as String? ?? 'Rider';
            final small = TextButton.styleFrom(
                visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: const Size(0, 32));
            Widget fact(IconData icon, String text, [Color? tone]) => Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(icon, size: 14, color: tone ?? c.muted),
                  const SizedBox(width: 4),
                  Text(text, style: context.text.bodySmall?.copyWith(color: tone)),
                ]);
            return Container(
              padding: const EdgeInsets.fromLTRB(12, 12, 6, 6),
              decoration: BoxDecoration(
                color: c.bg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: color.withValues(alpha: 0.35)),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  CircleAvatar(
                    radius: 18,
                    backgroundColor: color.withValues(alpha: 0.18),
                    child: Text(name.split(' ').where((w) => w.isNotEmpty).take(2).map((w) => w[0]).join().toUpperCase(),
                        style: TextStyle(color: color, fontWeight: FontWeight.w800, fontSize: 13)),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(name, style: context.text.titleSmall, overflow: TextOverflow.ellipsis),
                      Text(label, style: context.text.labelSmall?.copyWith(color: color, fontWeight: FontWeight.w700)),
                    ]),
                  ),
                  IconButton(
                    tooltip: offline ? 'Last location' : 'Track live',
                    onPressed: r['lat'] == null ? null : () => _track(r['user_id'] as String),
                    icon: Icon(Icons.location_on_rounded, color: offline ? c.muted : c.accent),
                  ),
                ]),
                const SizedBox(height: 8),
                Wrap(spacing: 12, runSpacing: 4, children: [
                  if (r['order_no'] != null)
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: r['order_id'] == null ? null : () => showOrderDetail(context, r['order_id'] as String, onTrack: _track),
                      child: fact(Icons.receipt_long_outlined, '${r['order_no']}', c.accent),
                    ),
                  fact(Icons.check_circle_outline_rounded, '${r['done_today']} delivered'),
                  if ((r['cash_held'] as num) > 0) fact(Icons.payments_outlined, rupees(r['cash_held'] as num)),
                  if (sk != null && (sk['skips'] as num) > 0)
                    fact(Icons.block_rounded, '${sk['skips']} skips${sk['over'] == true ? ', no bonus' : ''}', sk['over'] == true ? c.danger : null),
                  if (offline) fact(Icons.schedule_rounded, 'seen ${mins(r['seen_s'] as num?)} ago'),
                ]),
                if (_fleet && (r['state'] == 'returning' || (sk != null && (sk['skips'] as num) > 0)))
                  Wrap(children: [
                    if (r['state'] == 'returning')
                      TextButton(
                        style: small,
                        onPressed: () async {
                          await attempt(context, () => api('store_rider_back', {'p_rider': r['user_id']}));
                          await reload();
                        },
                        child: const Text('Back at store'),
                      ),
                    if (sk != null && (sk['skips'] as num) > 0)
                      TextButton(
                        style: small,
                        onPressed: () async {
                          if (!await confirm(context, 'Clear $name\'s skips?', 'Their skip count goes back to 0 and bonuses come back for today.')) {
                            return;
                          }
                          if (!context.mounted) return;
                          await attempt(context, () => api('ops_waive_skips', {'p_rider': r['user_id']}));
                          await reload();
                        },
                        child: const Text('Clear skips'),
                      ),
                  ])
                else
                  const SizedBox(height: 6),
              ]),
            );
          }

          // One group as a board column: its first riders, and a way to open the whole group.
          Widget column((String, IconData, List<String>) g) {
            final mine = inGroup(g.$3);
            final color = _state(context, g.$3.first).$2;
            return Material(
              color: c.surface,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Container(height: 4, color: color),
                InkWell(
                  onTap: () => setState(() => _group = g.$1),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 12, 8, 10),
                    child: Row(children: [
                      Icon(g.$2, size: 18, color: color),
                      const SizedBox(width: 8),
                      Expanded(child: Text(g.$1, style: context.text.titleSmall)),
                      _Count(mine.length, color),
                      Icon(Icons.chevron_right_rounded, color: c.muted),
                    ]),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (mine.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 18),
                        child: Text('Nobody', textAlign: TextAlign.center, style: context.text.bodySmall),
                      ),
                    for (final r in mine.take(_perColumn)) Padding(padding: const EdgeInsets.only(bottom: 8), child: riderCard(r)),
                    if (mine.length > _perColumn)
                      TextButton(onPressed: () => setState(() => _group = g.$1), child: Text('View all ${mine.length}')),
                  ]),
                ),
              ]),
            );
          }

          final notDelivered = (today['undelivered'] as num).toInt();
          final lateNow = (today['late'] as num).toInt();
          final byCustomer = (today['cancelled_by_customer'] as num).toInt();

          return PageFrame(
            title: '${store['name']} riders',
            subtitle: '${store['code']} · ${store['open'] == true ? 'store open' : 'store closed'} · refreshes every 10 seconds',
            children: [
              LayoutBuilder(builder: (context, box) {
                final perRow = box.maxWidth >= 1100 ? 6 : (box.maxWidth >= 640 ? 3 : 2);
                final w = (box.maxWidth - 10 * (perRow - 1)) / perRow;
                return Wrap(spacing: 10, runSpacing: 10, children: [
                  for (final s in [
                    (Icons.two_wheeler_rounded, 'Total riders', '${riders.length}', c.ink, () => _riderList('All riders', riders)),
                    (Icons.wifi_tethering_rounded, 'Online now', '$online', online == 0 ? c.danger : c.ok,
                        () => _riderList('Online now', riders.where((r) => !['offline', 'no_signal'].contains(r['state'])).toList())),
                    (Icons.task_alt_rounded, 'Delivered today', '${today['delivered']}', c.ok,
                        () => showOrderList(context, 'delivered', onTrack: _track)),
                    (Icons.pending_actions_rounded, 'Not delivered yet', '$notDelivered', notDelivered > 0 ? c.accent : c.muted,
                        () => showOrderList(context, 'undelivered', onTrack: _track)),
                    (Icons.timer_off_outlined, 'Running late', '$lateNow', lateNow > 0 ? c.danger : c.muted,
                        () => showOrderList(context, 'late', onTrack: _track)),
                    (Icons.cancel_outlined, 'Cancelled by customers', '$byCustomer', byCustomer > 0 ? c.warn : c.muted,
                        () => showOrderList(context, 'cancelled_by_customer', onTrack: _track)),
                  ])
                    SizedBox(width: w, child: _StatCard(icon: s.$1, label: s.$2, value: s.$3, color: s.$4, onTap: s.$5)),
                ]);
              }),
              const SizedBox(height: 14),
              for (final i in incidents)
                _Alert(
                  color: c.danger,
                  icon: Icons.sos_rounded,
                  title: '${i['rider']} · ${humanize(i['kind'] as String)} · ${mins(i['age_s'] as num)} ago',
                  lines: [
                    [
                      if (i['note'] != null) i['note'],
                      'phone ${i['phone']}',
                      if (i['order_no'] != null) 'order ${i['order_no']}',
                      if (i['rider_safe_at'] != null) 'rider says they\'re safe',
                      if (i['acknowledged_by'] != null) '${i['acknowledged_by']} is on it',
                    ].join(' · '),
                    'Call the rider first. Vestra\'s SOS desk closes the alert.',
                  ],
                  action: _fleet && i['status'] == 'open'
                      ? FilledButton(
                          style: FilledButton.styleFrom(backgroundColor: c.danger),
                          onPressed: () async {
                            await attempt(context, () => api('ops_ack_incident', {'p_incident': i['id']}));
                            await reload();
                          },
                          child: const Text('I\'m on it'),
                        )
                      : null,
                ),
              if (late.isNotEmpty || breached.isNotEmpty)
                _Alert(
                  color: c.warn,
                  icon: Icons.timer_off_outlined,
                  onTap: () => showSlaList(context, breached, active, onTrack: _track),
                  action: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
                    FilledButton.icon(
                      style: FilledButton.styleFrom(backgroundColor: c.warn, foregroundColor: Colors.black),
                      onPressed: () => showSlaList(context, breached, active, onTrack: _track),
                      icon: const Icon(Icons.list_alt_rounded, size: 18),
                      label: Text('SLA orders · ${breached.map((s) => s['order_no']).toSet().length}'),
                    ),
                    const SizedBox(height: 4),
                    TextButton(onPressed: () => showOrderList(context, 'late', onTrack: _track), child: Text('Late orders · ${late.length}')),
                  ]),
                  title: [
                    if (late.isNotEmpty) '${late.length} order${late.length == 1 ? '' : 's'} past the time promised',
                    if (breached.isNotEmpty) '${breached.length} step${breached.length == 1 ? '' : 's'} over the SLA',
                  ].join(' · '),
                  lines: [
                    // One line per order: how late it is, who has it, and each step over its time limit.
                    for (final no in {...late.map((o) => o['order_no']), ...breached.map((s) => s['order_no'])})
                      (() {
                        final o = active.where((o) => o['order_no'] == no).firstOrNull;
                        final eta = parseTime(o?['eta_at']);
                        return [
                          no,
                          if (o != null) humanize(o['status'] as String),
                          if (eta != null && eta.isBefore(DateTime.now())) '${mins(DateTime.now().difference(eta).inSeconds)} late',
                          if (o != null) o['rider'] == null ? 'no rider' : o['rider']['name'],
                          for (final s in breached.where((s) => s['order_no'] == no))
                            '${humanize(s['step'] as String).toLowerCase()} ${mins((s['elapsed_s'] as num) - (s['budget_s'] as num))} over',
                        ].join(' · ');
                      })(),
                  ],
                ),
              const SizedBox(height: 10),
              // Groups: tap one to see all its riders; "All groups" goes back to the board.
              Wrap(spacing: 8, runSpacing: 8, children: [
                ChoiceChip(
                  avatar: const Icon(Icons.view_column_rounded, size: 16),
                  label: Text('All groups · ${riders.length}'),
                  selected: focus == null,
                  onSelected: (_) => setState(() => _group = null),
                ),
                for (final g in groups)
                  ChoiceChip(
                    avatar: Icon(g.$2, size: 16, color: _state(context, g.$3.first).$2),
                    label: Text('${g.$1} · ${inGroup(g.$3).length}'),
                    selected: focus == g,
                    onSelected: (_) => setState(() => _group = g.$1),
                  ),
              ]),
              const SizedBox(height: 12),
              if (focus != null)
                Material(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Container(height: 4, color: _state(context, focus.$3.first).$2),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 8, 4),
                      child: Row(children: [
                        Icon(focus.$2, color: _state(context, focus.$3.first).$2),
                        const SizedBox(width: 8),
                        Expanded(child: Text(focus.$1, style: context.text.titleMedium)),
                        _Count(inGroup(focus.$3).length, _state(context, focus.$3.first).$2),
                        TextButton.icon(
                          onPressed: () => setState(() => _group = null),
                          icon: const Icon(Icons.view_column_rounded, size: 18),
                          label: const Text('All groups'),
                        ),
                      ]),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: inGroup(focus.$3).isEmpty
                          ? Padding(
                              padding: const EdgeInsets.symmetric(vertical: 24),
                              child: Text('Nobody in this group right now.', textAlign: TextAlign.center, style: context.text.bodySmall),
                            )
                          : LayoutBuilder(builder: (context, box) {
                              final perRow = (box.maxWidth / 300).floor().clamp(1, 4);
                              final w = (box.maxWidth - 10 * (perRow - 1)) / perRow;
                              return Wrap(spacing: 10, runSpacing: 10, children: [
                                for (final r in inGroup(focus.$3)) SizedBox(width: w, child: riderCard(r)),
                              ]);
                            }),
                    ),
                  ]),
                )
              else
                LayoutBuilder(builder: (context, box) {
                  const minWidth = 250.0;
                  if (box.maxWidth >= groups.length * (minWidth + 10)) {
                    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      for (final (i, g) in groups.indexed) ...[
                        if (i > 0) const SizedBox(width: 10),
                        Expanded(child: column(g)),
                      ],
                    ]);
                  }
                  // Narrow screens: the columns scroll sideways instead of squashing.
                  return SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      for (final g in groups) Padding(padding: const EdgeInsets.only(right: 10), child: SizedBox(width: 280, child: column(g))),
                    ]),
                  );
                }),
              const SizedBox(height: 24),
              SectionLabel('Orders going by rider · ${byRider.length}'),
              const SizedBox(height: 8),
              if (byRider.isEmpty)
                Container(
                  padding: const EdgeInsets.all(24),
                  decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
                  child: Text('No orders going by rider right now.', textAlign: TextAlign.center, style: context.text.bodySmall),
                ),
              for (final o in byRider)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _OrderRow(
                    order: o,
                    late: isLate(o),
                    onOpen: () => showOrderDetail(context, o['id'] as String, onTrack: _track),
                    onTrack: o['rider']?['id'] == null ? null : () => _track(o['rider']['id'] as String),
                    actions: !_assigns || ['out_for_delivery', 'arrived'].contains(o['status'])
                        ? const []
                        : [
                            TextButton(onPressed: () => assign(o), child: Text(o['rider'] == null ? 'Give a rider' : 'Move')),
                            if (o['rider'] != null) TextButton(onPressed: () => act(o, 'unassign'), child: const Text('Take off')),
                          ],
                  ),
                ),
            ],
          );
        },
      );
}

class _Count extends StatelessWidget {
  const _Count(this.n, this.color);
  final int n;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(10)),
        child: Text('$n', style: mono(context, size: 12, weight: FontWeight.w800, color: color)),
      );
}

/// One order going by rider. The order number (or the row) opens its details; the pin tracks its rider.
class _OrderRow extends StatelessWidget {
  const _OrderRow({required this.order, required this.late, required this.onOpen, this.onTrack, this.actions = const []});
  final Json order;
  final bool late;
  final VoidCallback onOpen;
  final VoidCallback? onTrack;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final o = order;
    final rider = o['rider'] == null ? null : asJson(o['rider']);
    final eta = parseTime(o['eta_at']);
    final left = eta?.difference(DateTime.now()).inSeconds;
    final tone = late ? c.danger : c.accent;
    final no = Text('${o['order_no']}',
        style: mono(context, size: 15, weight: FontWeight.w800, color: tone)
            .copyWith(decoration: TextDecoration.underline, decorationColor: tone.withValues(alpha: 0.5)));
    final stage = StatusPill(humanize(o['status'] as String? ?? ''), color: switch (o['status']) {
      'packed' => c.warn,
      'out_for_delivery' || 'arrived' => c.accent,
      _ => c.muted,
    });
    final who = Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.two_wheeler_rounded, size: 16, color: rider == null ? c.muted : c.ink),
      const SizedBox(width: 6),
      Flexible(
        child: Text(rider == null ? 'No rider yet' : '${rider['name']} · ${humanize(rider['status'] as String? ?? '').toLowerCase()}',
            overflow: TextOverflow.ellipsis, style: context.text.bodyMedium?.copyWith(color: rider == null ? c.muted : null)),
      ),
    ]);
    final km = Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.route_rounded, size: 16, color: c.drone),
      const SizedBox(width: 4),
      Text(o['km'] == null ? '—' : '${o['km']} km', style: mono(context, weight: FontWeight.w700)),
    ]);
    final due = Text(left == null ? '—' : (left < 0 ? '${mins(-left)} late' : 'in ${mins(left)}'),
        style: context.text.bodyMedium?.copyWith(color: (left ?? 0) < 0 ? c.danger : c.ok, fontWeight: FontWeight.w700));
    final pin = IconButton(
      tooltip: rider == null ? 'No rider yet' : 'Track ${rider['name']}',
      onPressed: onTrack,
      icon: Icon(Icons.location_on_rounded, color: onTrack == null ? c.line : c.accent),
    );
    return Material(
      color: c.surface,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Container(
          decoration: BoxDecoration(border: Border(left: BorderSide(color: late ? c.danger : c.line, width: 3))),
          padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
          child: LayoutBuilder(builder: (context, box) {
            if (box.maxWidth >= 780) {
              return Row(children: [
                SizedBox(width: 120, child: Align(alignment: Alignment.centerLeft, child: no)),
                SizedBox(width: 150, child: Align(alignment: Alignment.centerLeft, child: stage)),
                Expanded(child: who),
                SizedBox(width: 90, child: km),
                SizedBox(width: 120, child: due),
                ...actions,
                pin,
              ]);
            }
            return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [no, const SizedBox(width: 10), stage, const Spacer(), pin]),
              Wrap(spacing: 16, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [who, km, due]),
              if (actions.isNotEmpty) Wrap(children: actions),
            ]);
          }),
        ),
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({required this.icon, required this.label, required this.value, required this.color, this.onTap});
  final IconData icon;
  final String label;
  final String value;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: context.colors.surface,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(border: Border(left: BorderSide(color: color, width: 4))),
            child: Row(children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(color: color.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(10)),
            child: Icon(icon, size: 20, color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(value, style: mono(context, size: 22, weight: FontWeight.w800, color: color)),
              Text(label, style: context.text.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
            ]),
          ),
          if (onTap != null) Icon(Icons.arrow_outward_rounded, size: 16, color: context.colors.muted),
            ]),
          ),
        ),
      );
}

class _Alert extends StatelessWidget {
  const _Alert({required this.color, required this.icon, required this.title, required this.lines, this.action, this.onTap});
  final Color color;
  final IconData icon;
  final String title;
  final List<String> lines;
  final Widget? action;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Material(
          color: color.withValues(alpha: 0.1),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: color.withValues(alpha: 0.6)),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(children: [
                Icon(icon, color: color),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(title, style: context.text.titleSmall),
                    for (final l in lines) Text(l, style: context.text.bodySmall),
                  ]),
                ),
                if (action != null) ...[const SizedBox(width: 10), action!],
              ]),
            ),
          ),
        ),
      );
}

/// One rider on a map, refreshed every 5 seconds: where they are, the store, their drop points and the route of the
/// current delivery. When they go offline it stays on their last known position.
class _TrackDialog extends StatefulWidget {
  const _TrackDialog({required this.rider});
  final String rider;

  @override
  State<_TrackDialog> createState() => _TrackDialogState();
}

class _TrackDialogState extends State<_TrackDialog> {
  final _map = MapController();

  LatLng? _at(dynamic lat, dynamic lng) => lat == null || lng == null ? null : LatLng((lat as num).toDouble(), (lng as num).toDouble());

  Marker _pin(LatLng at, IconData icon, Color color, String label) => Marker(
        point: at,
        width: 150,
        height: 56,
        alignment: Alignment.topCenter,
        child: Column(children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(6)),
            child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700),
                overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(height: 2),
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 2)),
            child: Icon(icon, size: 15, color: Colors.white),
          ),
        ]),
      );

  @override
  Widget build(BuildContext context) => Dialog(
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: 760,
          height: 600,
          child: Live<Json>(
            every: const Duration(seconds: 5),
            load: () async => asJson(await api('store_rider_track', {'p_rider': widget.rider})),
            builder: (context, t, _) {
              final c = context.colors;
              final me = _at(t['lat'], t['lng']);
              final store = asJson(t['store']);
              final home = _at(store['lat'], store['lng']);
              final orders = [for (final o in asList(t['orders'])) asJson(o)];
              final route = [
                for (final p in (t['route'] as List? ?? []).cast<List>()) LatLng((p[0] as num).toDouble(), (p[1] as num).toDouble()),
              ];
              final online = t['online'] == true;
              final points = [?me, ?home, for (final o in orders) ?_at(o['lat'], o['lng'])];
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                  child: Row(children: [
                    Icon(Icons.two_wheeler_rounded, color: online ? c.ok : c.muted),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('${t['name']}', style: context.text.titleMedium),
                        Text([
                          online ? 'Live · updated ${mins(t['seen_s'] as num?)} ago' : 'Offline · last seen ${mins(t['seen_s'] as num?)} ago',
                          '${t['phone']}',
                          if (t['vehicle_no'] != null) t['vehicle_no'],
                        ].join(' · '), style: context.text.bodySmall?.copyWith(color: online ? c.ok : c.muted)),
                      ]),
                    ),
                    if (me != null)
                      TextButton.icon(
                        onPressed: () => _map.move(me, 15),
                        icon: const Icon(Icons.center_focus_strong_rounded, size: 18),
                        label: const Text('Center on rider'),
                      ),
                    IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
                  ]),
                ),
                Expanded(
                  child: FlutterMap(
                    mapController: _map,
                    options: MapOptions(
                      initialCameraFit: points.length > 1
                          ? CameraFit.bounds(bounds: LatLngBounds.fromPoints(points), padding: const EdgeInsets.all(60), maxZoom: 16)
                          : null,
                      initialCenter: points.firstOrNull ?? const LatLng(18.5204, 73.8567),
                      initialZoom: 15,
                      interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
                    ),
                    children: [
                      TileLayer(urlTemplate: mapTiles, userAgentPackageName: 'in.vestra.store'),
                      SimpleAttributionWidget(source: Text(mapCredit)),
                      if (route.length > 1)
                        PolylineLayer(polylines: [Polyline(points: route, strokeWidth: 4, color: c.accent.withValues(alpha: 0.8))]),
                      MarkerLayer(markers: [
                        if (home != null) _pin(home, Icons.store_rounded, const Color(0xFF2B2233), '${store['name']}'),
                        for (final o in orders)
                          if (_at(o['lat'], o['lng']) case final drop?) _pin(drop, Icons.home_rounded, c.drone, '${o['order_no']}'),
                        if (me != null) _pin(me, Icons.two_wheeler_rounded, online ? c.accent : c.muted, online ? 'Now' : 'Last seen'),
                      ]),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                  child: orders.isEmpty
                      ? Text('No live orders.', style: context.text.bodySmall)
                      : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          for (final o in orders)
                            Text([
                              o['order_no'],
                              humanize(o['delivery'] as String),
                              if ((o['place'] as String?)?.isNotEmpty ?? false) o['place'],
                              if (parseTime(o['eta_at']) case final eta?)
                                eta.isBefore(DateTime.now())
                                    ? '${mins(DateTime.now().difference(eta).inSeconds)} late'
                                    : 'due in ${mins(eta.difference(DateTime.now()).inSeconds)}',
                            ].join(' · '), style: context.text.bodyMedium),
                        ]),
                ),
              ]);
            },
          ),
        ),
      );
}

/// Riders of this store holding cash from pay-at-door orders. Count what they hand in, then record it here.
class RiderCashPage extends StatelessWidget {
  const RiderCashPage({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 10),
        load: () async => asList(await api('store_rider_cash')).map(asJson).toList(),
        builder: (context, riders, reload) => PageFrame(
          title: 'Rider cash',
          subtitle: 'Count what a rider hands in, then record it here',
          children: [
            if (riders.isEmpty) Text('No rider holds cash right now.', style: context.text.bodySmall),
            for (final r in riders)
              Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Flexible(child: Text(r['name'] as String, style: context.text.titleMedium)),
                          if (r['blocked'] == true) ...[
                            const SizedBox(width: 8),
                            StatusPill('Over limit', color: context.colors.danger),
                          ],
                        ]),
                        Text('Phone ending ${r['phone_last4']} · limit ${rupees(r['limit'] as num)}', style: context.text.bodySmall),
                        const SizedBox(height: 4),
                        Text(rupees(r['held'] as num), style: mono(context, size: 22, weight: FontWeight.w800)),
                      ]),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size(110, 48)),
                      onPressed: () => _take(context, r, reload),
                      child: const Text('Take cash'),
                    ),
                  ]),
                ),
              ),
          ],
        ),
      );

  static Future<void> _take(BuildContext context, Json r, Future<void> Function() reload) async {
    final held = r['held'] as num;
    final text = TextEditingController(text: (held / 100).toStringAsFixed(held % 100 == 0 ? 0 : 2));
    final rupeesIn = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Cash from ${r['name']}'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('They hold ${rupees(held)}. Count the notes, then enter what you received.'),
          const SizedBox(height: 12),
          TextField(
            controller: text,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(prefixText: '₹ ', labelText: 'Amount received'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, text.text), child: const Text('Record')),
        ],
      ),
    ).whenComplete(text.dispose);
    final amount = double.tryParse(rupeesIn?.trim() ?? '');
    if (amount == null || !context.mounted) return;
    final left = await attempt(context, () async => asJson(await api('store_take_cash', {
          'p_rider': r['user_id'],
          'p_amount': (amount * 100).round(),
        })));
    if (left != null && context.mounted) showNote(context, 'Recorded. ${r['name']} now holds ${rupees(left['held'] as num)}.');
    await reload();
  }
}
