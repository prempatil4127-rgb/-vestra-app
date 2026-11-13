import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'ui.dart';

// Rider management: the live fleet map, shift planner, incentives and the SOS desk.
// Times are shown and entered in India time, whatever the browser's time zone.

DateTime _ist(dynamic v) => DateTime.parse(v.toString()).toUtc().add(const Duration(hours: 5, minutes: 30));
DateTime get _istNow => DateTime.now().toUtc().add(const Duration(hours: 5, minutes: 30));
String _hm(dynamic v) => DateFormat('HH:mm').format(_ist(v));
String _dayLabel(DateTime d) => DateFormat('EEE d MMM').format(d);
String _ymd(DateTime d) => DateFormat('yyyy-MM-dd').format(d);
String _isoIst(DateTime d, String hhmm) => '${_ymd(d)}T$hhmm:00+05:30';
String _mins(num s) =>
    s < 3600 ? '${(s / 60).floor()} min' : '${(s / 3600).floor()} h ${((s % 3600) / 60).floor()} min';
String _kind(dynamic k) => k == 'sos' ? 'SOS' : humanize(k as String);
String _ago(num s) => s < 60 ? '${s.round()} s' : (s < 3600 ? '${(s / 60).floor()} min' : '${(s / 3600).floor()} h');

/// Rider states on the fleet map: label and colour.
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

const _stateOrder = ['sos', 'idle', 'offered', 'to_store', 'delivering', 'cash_limit', 'returning', 'no_signal', 'offline'];

class _StoreFilter extends StatelessWidget {
  const _StoreFilter({
    required this.stores,
    required this.value,
    required this.onChanged,
    this.allLabel = 'All stores',
  });
  final List<Json> stores;
  final String? value;
  final ValueChanged<String?> onChanged;
  final String allLabel;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 260,
    child: DropdownButtonFormField<String>(
      initialValue: value ?? '',
      isExpanded: true,
      decoration: const InputDecoration(labelText: 'Store'),
      items: [
        DropdownMenuItem(value: '', child: Text(allLabel)),
        for (final s in stores) DropdownMenuItem(value: s['id'] as String, child: Text('${s['code']} · ${s['name']}')),
      ],
      onChanged: (v) => onChanged(v == '' ? null : v),
    ),
  );
}

// Fleet map ------------------------------------------------------------------------------------------------------------

class FleetPage extends StatefulWidget {
  const FleetPage({super.key});

  @override
  State<FleetPage> createState() => _FleetPageState();
}

class _FleetPageState extends State<FleetPage> {
  final _map = MapController();
  final _tiles = TileLayer(urlTemplate: mapTiles, userAgentPackageName: 'in.vestra.console');
  String? _store;
  String? _fleet;
  String? _selected;

  @override
  Widget build(BuildContext context) => Live<(Json, List<Json>, List<Json>)>(
    key: ValueKey(_store),
    every: const Duration(seconds: 5),
    load: () async => (
      asJson(await api('ops_fleet', {'p_store': _store})),
      asList(await api('list_stores')),
      asList(await api('ops_store_load', {'p_store': _store})),
    ),
    builder: (context, data, reload) {
      final (fleet, allStores, loads) = data;
      final c = context.colors;
      final everyone = asList(fleet['riders']);
      final riders = everyone.where((r) => _fleet == null || (r['fleet'] ?? 'own') == _fleet).toList();
      final stores = asList(fleet['stores']);
      final counts = <String, int>{};
      for (final r in riders) {
        counts.update(r['state'] as String, (n) => n + 1, ifAbsent: () => 1);
      }
      final incidents = asList(fleet['incidents']).where((i) => i['status'] != 'resolved').toList();
      final placed = riders.where((r) => r['lat'] != null && r['state'] != 'offline').toList();
      final points = [
        for (final s in stores) LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble()),
        for (final r in placed) LatLng((r['lat'] as num).toDouble(), (r['lng'] as num).toDouble()),
      ];
      final focus = riders.where((r) => r['user_id'] == _selected).firstOrNull;

      final map = SizedBox(
        height: 600,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: Stack(
            children: [
              FlutterMap(
                mapController: _map,
                options: MapOptions(
                  initialCameraFit: points.length > 1
                      ? CameraFit.bounds(
                          bounds: LatLngBounds.fromPoints(points),
                          padding: const EdgeInsets.all(60),
                          maxZoom: 14,
                        )
                      : null,
                  initialCenter: points.firstOrNull ?? const LatLng(18.5204, 73.8567),
                  initialZoom: 13,
                  interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
                ),
                children: [
                  _tiles,
                  CircleLayer(
                    circles: [
                      for (final s in stores)
                        CircleMarker(
                          point: LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble()),
                          radius: 3000,
                          useRadiusInMeter: true,
                          color: c.accent.withValues(alpha: 0.04),
                          borderColor: c.accent.withValues(alpha: 0.35),
                          borderStrokeWidth: 1,
                        ),
                    ],
                  ),
                  MarkerLayer(
                    markers: [
                      for (final s in stores)
                        Marker(
                          point: LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble()),
                          width: 190,
                          height: 58,
                          alignment: Alignment.topCenter,
                          child: Column(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(color: c.ink, borderRadius: BorderRadius.circular(8)),
                                child: Text(
                                  '${s['code']}${(s['waiting'] as num) > 0 ? ' · ${s['waiting']} waiting' : ''}',
                                  style: context.text.labelSmall?.copyWith(color: Colors.white),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Container(
                                width: 30,
                                height: 30,
                                decoration: BoxDecoration(
                                  color: c.ink,
                                  shape: BoxShape.circle,
                                  border: Border.all(color: Colors.white, width: 2),
                                ),
                                child: const Icon(Icons.store_rounded, size: 16, color: Colors.white),
                              ),
                            ],
                          ),
                        ),
                      for (final r in placed)
                        Marker(
                          point: LatLng((r['lat'] as num).toDouble(), (r['lng'] as num).toDouble()),
                          width: 34,
                          height: 34,
                          child: GestureDetector(
                            onTap: () => setState(() => _selected = r['user_id'] as String),
                            child: Tooltip(
                              message: '${r['name']} · ${_state(context, r['state'] as String).$1}',
                              child: _RiderDot(state: r['state'] as String, selected: r['user_id'] == _selected),
                            ),
                          ),
                        ),
                    ],
                  ),
                  SimpleAttributionWidget(source: Text(mapCredit)),
                ],
              ),
              if (incidents.isNotEmpty)
                Positioned(
                  left: 12,
                  right: 12,
                  top: 12,
                  child: Material(
                    color: c.danger,
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: Row(
                        children: [
                          const Icon(Icons.sos_rounded, color: Colors.white),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              incidents
                                  .map(
                                    (i) =>
                                        '${i['rider']} (${_kind(i['kind'])}, ${_ago(i['age_s'] as num)} ago'
                                        '${i['status'] == 'acknowledged' ? ', picked up' : ''})',
                                  )
                                  .join(' · '),
                              style: context.text.bodyMedium?.copyWith(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          TextButton(
                            style: TextButton.styleFrom(foregroundColor: Colors.white),
                            onPressed: () {
                              final i = incidents.first;
                              if (i['lat'] != null) {
                                _map.move(LatLng((i['lat'] as num).toDouble(), (i['lng'] as num).toDouble()), 16);
                              }
                            },
                            child: const Text('Show'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              Positioned(left: 12, bottom: 12, child: _legend(context, counts)),
            ],
          ),
        ),
      );

      final list = Container(
        decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
        height: 600,
        child: riders.isEmpty
            ? const MessagePanel(icon: Icons.two_wheeler_rounded, title: 'No approved riders yet')
            : ListView.separated(
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: riders.length,
                separatorBuilder: (_, _) => Divider(height: 1, color: c.line),
                itemBuilder: (context, k) {
                  final r = riders[k];
                  final (label, colour) = _state(context, r['state'] as String);
                  return ListTile(
                    selected: r['user_id'] == _selected,
                    leading: _RiderDot(state: r['state'] as String),
                    title: Row(
                      children: [
                        Flexible(child: Text(r['name'] as String? ?? 'Rider', overflow: TextOverflow.ellipsis)),
                        if (r['on_shift'] == true) ...[const SizedBox(width: 6), StatusPill('On shift', color: c.ok)],
                        if (r['fleet'] == '3pl') ...[
                          const SizedBox(width: 6),
                          StatusPill(r['partner'] as String? ?? '3PL', color: c.drone),
                        ],
                      ],
                    ),
                    subtitle: Text(
                      [
                        label,
                        if (r['order_no'] != null) r['order_no'],
                        '${r['done_today']} today',
                        if (r['state'] != 'offline' && r['seen_s'] != null) 'seen ${_ago(r['seen_s'] as num)} ago',
                      ].join(' · '),
                      style: context.text.bodySmall?.copyWith(color: r['state'] == 'sos' ? colour : null),
                    ),
                    trailing: Text(r['store'] as String? ?? '', style: mono(context, size: 12)),
                    onTap: () {
                      setState(() => _selected = r['user_id'] as String);
                      if (r['lat'] != null) {
                        _map.move(LatLng((r['lat'] as num).toDouble(), (r['lng'] as num).toDouble()), 15);
                      }
                    },
                  );
                },
              ),
      );

      return PageFrame(
        title: 'Fleet map',
        subtitle: 'Every approved rider, live. Refreshes every 5 seconds. Circles are each store\'s 3 km Express area.',
        actions: [_StoreFilter(stores: allStores, value: _store, onChanged: (v) => setState(() => _store = v))],
        children: [
          FleetTabs(
            value: _fleet,
            allowAll: true,
            counts: {
              '': everyone.length,
              for (final f in riderFleets.keys) f: everyone.where((r) => (r['fleet'] ?? 'own') == f).length,
            },
            onChanged: (v) => setState(() => _fleet = v),
          ),
          const SizedBox(height: 12),
          StoreLoadStrip(loads: loads, reload: reload),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              StatTile('Free at store', '${counts['idle'] ?? 0}', tone: c.ok),
              StatTile(
                'On a delivery',
                '${(counts['delivering'] ?? 0) + (counts['to_store'] ?? 0) + (counts['offered'] ?? 0)}',
                tone: c.accent,
              ),
              StatTile('Returning', '${counts['returning'] ?? 0}'),
              StatTile(
                'No signal',
                '${counts['no_signal'] ?? 0}',
                tone: (counts['no_signal'] ?? 0) > 0 ? c.warn : null,
              ),
              for (final s in stores)
                StatTile(
                  '${s['code']} on shift now',
                  '${s['on_shift_booked']} of ${s['slots_now']}',
                  tone: (s['on_shift_booked'] as num) < (s['slots_now'] as num) ? c.warn : null,
                ),
            ],
          ),
          const SizedBox(height: 16),
          LayoutBuilder(
            builder: (context, box) => box.maxWidth >= 1000
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: map),
                      const SizedBox(width: 16),
                      SizedBox(width: 340, child: list),
                    ],
                  )
                : Column(children: [map, const SizedBox(height: 16), list]),
          ),
          if (focus != null) ...[
            const SizedBox(height: 12),
            Text(
              '${focus['name']} · +${focus['phone']} · ${focus['vehicle_no'] ?? 'no vehicle number'} · '
              '${focus['from_store_m'] == null ? '' : '${((focus['from_store_m'] as num) / 1000).toStringAsFixed(1)} km from ${focus['store']}'}',
              style: context.text.bodyMedium,
            ),
          ],
        ],
      );
    },
  );

  Widget _legend(BuildContext context, Map<String, int> counts) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: context.colors.surface.withValues(alpha: 0.94),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Wrap(
      spacing: 12,
      runSpacing: 4,
      children: [
        for (final s in _stateOrder.where((s) => s != 'offline'))
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.circle, size: 10, color: _state(context, s).$2),
              const SizedBox(width: 4),
              Text('${_state(context, s).$1} ${counts[s] ?? 0}', style: context.text.bodySmall),
            ],
          ),
      ],
    ),
  );
}

class _RiderDot extends StatelessWidget {
  const _RiderDot({required this.state, this.selected = false});
  final String state;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colour = _state(context, state).$2;
    return Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        color: colour,
        shape: BoxShape.circle,
        border: Border.all(color: selected ? context.colors.ink : Colors.white, width: selected ? 3 : 2),
        boxShadow: state == 'sos'
            ? [BoxShadow(color: colour.withValues(alpha: 0.6), blurRadius: 14, spreadRadius: 4)]
            : null,
      ),
      child: Icon(state == 'sos' ? Icons.sos_rounded : Icons.two_wheeler_rounded, size: 16, color: Colors.white),
    );
  }
}

// Shift planner --------------------------------------------------------------------------------------------------------

class ShiftsPage extends StatefulWidget {
  const ShiftsPage({super.key});

  @override
  State<ShiftsPage> createState() => _ShiftsPageState();
}

class _ShiftsPageState extends State<ShiftsPage> {
  String? _store;
  late DateTime _week = _monday(_istNow);

  static DateTime _monday(DateTime d) => DateTime(d.year, d.month, d.day).subtract(Duration(days: d.weekday - 1));

  @override
  Widget build(BuildContext context) => Live<(Json, List<Json>)>(
    key: ValueKey('$_store|$_week'),
    every: const Duration(seconds: 30),
    load: () async {
      final stores = asList(await api('list_stores'));
      _store ??= stores.firstOrNull?['id'] as String?;
      return (asJson(await api('ops_shifts', {'p_store': _store, 'p_from': _ymd(_week), 'p_days': 7})), stores);
    },
    builder: (context, data, reload) {
      final (plan, stores) = data;
      final c = context.colors;
      final shifts = asList(plan['shifts']);
      final byDay = <String, List<Json>>{};
      for (final s in shifts) {
        byDay.putIfAbsent(_ymd(_ist(s['starts_at'])), () => []).add(asJson(s));
      }
      final slots = shifts.where((s) => s['status'] == 'open').fold<num>(0, (a, s) => a + (s['slots'] as num));
      final booked = shifts.where((s) => s['status'] == 'open').fold<num>(0, (a, s) => a + (s['booked'] as num));
      final short = shifts
          .where(
            (s) =>
                s['status'] == 'open' &&
                s['suggested_riders'] != null &&
                (s['slots'] as num) < (s['suggested_riders'] as num),
          )
          .length;

      return PageFrame(
        title: 'Rider shifts',
        subtitle:
            'Publish shifts, see who booked them, and compare with expected orders (average of the last 4 same '
            'weekdays, ${plan['orders_per_rider_hour']} orders per rider per hour). Riders online for 80% of a booked shift '
            'are topped up to its hourly minimum.',
        actions: [
          _StoreFilter(
            stores: stores,
            value: _store,
            allLabel: 'Pick a store',
            onChanged: (v) => setState(() => _store = v),
          ),
        ],
        children: [
          Row(
            children: [
              IconButton(
                onPressed: () => setState(() => _week = _week.subtract(const Duration(days: 7))),
                icon: const Icon(Icons.chevron_left_rounded),
              ),
              Text('Week of ${_dayLabel(_week)}', style: context.text.titleMedium),
              IconButton(
                onPressed: () => setState(() => _week = _week.add(const Duration(days: 7))),
                icon: const Icon(Icons.chevron_right_rounded),
              ),
              const Spacer(),
              OutlinedButton.icon(
                icon: const Icon(Icons.copy_all_rounded),
                label: const Text('Copy this week to next week'),
                onPressed: _store == null
                    ? null
                    : () async {
                        final n = await attempt(
                          context,
                          () => api('ops_copy_shift_week', {'p_store': _store, 'p_week': _ymd(_week)}),
                        );
                        if (n != null && context.mounted) {
                          showNote(
                            context,
                            '$n shifts copied to the week of ${_dayLabel(_week.add(const Duration(days: 7)))}.',
                          );
                        }
                      },
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: const Size(120, 44)),
                icon: const Icon(Icons.add_rounded),
                label: const Text('Shift'),
                onPressed: _store == null
                    ? null
                    : () async {
                        if (await _edit(context, null)) await reload();
                      },
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              StatTile('Shifts this week', '${shifts.where((s) => s['status'] == 'open').length}'),
              StatTile('Rider slots booked', '$booked of $slots', tone: booked < slots ? c.warn : c.ok),
              StatTile('Shifts below forecast', '$short', tone: short > 0 ? c.warn : null),
            ],
          ),
          for (var d = 0; d < 7; d++) ...[
            const SizedBox(height: 20),
            SectionLabel(_dayLabel(_week.add(Duration(days: d)))),
            const SizedBox(height: 8),
            TableCard(
              empty: 'No shifts.',
              columns: const ['Time', 'Riders booked', 'Expected orders', 'Suggested riders', 'Minimum', 'Who', ''],
              rows: [for (final s in byDay[_ymd(_week.add(Duration(days: d)))] ?? <Json>[]) _row(context, s, reload)],
            ),
          ],
        ],
      );
    },
  );

  DataRow _row(BuildContext context, Json s, Future<void> Function() reload) {
    final c = context.colors;
    final cancelled = s['status'] == 'cancelled';
    final over = DateTime.parse(s['ends_at'] as String).isBefore(DateTime.now());
    final suggested = s['suggested_riders'] as num?;
    final riders = asList(s['riders']);
    return DataRow(
      cells: [
        monoCell(context, '${_hm(s['starts_at'])} to ${_hm(s['ends_at'])}', color: cancelled ? c.muted : null),
        cancelled
            ? DataCell(StatusPill('Cancelled', color: c.muted))
            : monoCell(
                context,
                '${s['booked']} of ${s['slots']}',
                color: (s['booked'] as num) < (s['slots'] as num) ? c.warn : c.ok,
              ),
        monoCell(context, (s['expected_orders'] as num) > 0 ? '${s['expected_orders']}' : 'No history'),
        monoCell(
          context,
          suggested == null ? '—' : '$suggested',
          color: suggested != null && !cancelled && (s['slots'] as num) < suggested ? c.warn : null,
        ),
        monoCell(context, (s['hourly_minimum'] as num) > 0 ? '${rupees(s['hourly_minimum'] as num)}/h' : '—'),
        DataCell(
          SizedBox(
            width: 220,
            child: Text(
              riders.isEmpty
                  ? '—'
                  : riders
                        .map((r) {
                          final extra = switch (r['status']) {
                            'completed' => ' ✓${(r['topup'] as num? ?? 0) > 0 ? ' +${rupees(r['topup'] as num)}' : ''}',
                            'missed' => ' (missed)',
                            _ => r['online_s'] != null ? ' (${_mins(r['online_s'] as num)} online)' : '',
                          };
                          return '${r['name']}$extra';
                        })
                        .join(', '),
              style: context.text.bodySmall,
            ),
          ),
        ),
        DataCell(
          cancelled || over
              ? const SizedBox.shrink()
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Edit',
                      icon: const Icon(Icons.edit_outlined, size: 20),
                      onPressed: () async {
                        if (await _edit(context, s)) await reload();
                      },
                    ),
                    IconButton(
                      tooltip: 'Cancel shift',
                      icon: Icon(Icons.event_busy_outlined, size: 20, color: c.danger),
                      onPressed: () async {
                        final reason = await askText(
                          context,
                          'Cancel this shift?',
                          hint: 'Reason the riders will see (optional)',
                        );
                        if (reason == null || !context.mounted) return;
                        await attempt(context, () => api('ops_cancel_shift', {'p_shift': s['id'], 'p_reason': reason}));
                        await reload();
                      },
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  Future<bool> _edit(BuildContext context, Json? s) async {
    var day = s == null ? (_istNow.isAfter(_week) ? _istNow : _week) : _ist(s['starts_at']);
    day = DateTime(day.year, day.month, day.day);
    final start = TextEditingController(text: s == null ? '16:00' : _hm(s['starts_at']));
    final end = TextEditingController(text: s == null ? '20:00' : _hm(s['ends_at']));
    final slots = TextEditingController(text: '${s?['slots'] ?? 3}');
    final minimum = TextEditingController(text: s == null ? '90' : '${(s['hourly_minimum'] as num) / 100}');
    final days = [for (var d = 0; d < 14; d++) _week.add(Duration(days: d))];
    if (!days.contains(day)) days.insert(0, day);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: Text(s == null ? 'New shift' : 'Edit shift'),
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<DateTime>(
                  initialValue: day,
                  decoration: const InputDecoration(labelText: 'Day'),
                  items: [for (final d in days) DropdownMenuItem(value: d, child: Text(_dayLabel(d)))],
                  onChanged: (v) => setDialog(() => day = v!),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: start,
                        decoration: const InputDecoration(labelText: 'Starts (HH:MM)'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: end,
                        decoration: const InputDecoration(labelText: 'Ends (HH:MM)'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: slots,
                  decoration: const InputDecoration(labelText: 'Riders needed'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: minimum,
                  decoration: const InputDecoration(
                    labelText: 'Minimum pay per online hour (₹)',
                    helperText: '0 for no minimum',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !context.mounted) return false;
    final saved = await attempt(
      context,
      () => api('ops_save_shift', {
        'p': {
          'id': ?s?['id'],
          'store_id': _store,
          'date': _ymd(day),
          'start': start.text.trim(),
          'end': end.text.trim(),
          'slots': int.tryParse(slots.text.trim()),
          'hourly_minimum': paiseFrom(minimum.text) ?? 0,
        },
      }),
    );
    return saved != null;
  }
}

// Incentives -----------------------------------------------------------------------------------------------------------

class IncentivesPage extends StatelessWidget {
  const IncentivesPage({super.key});

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    every: const Duration(seconds: 30),
    load: () async => (asList(await api('ops_incentives')), asList(await api('list_stores'))),
    builder: (context, data, reload) {
      final (incentives, stores) = data;
      final c = context.colors;
      return PageFrame(
        title: 'Rider incentives',
        subtitle:
            'Per-delivery bonuses are added as each delivery finishes. Target bonuses are paid when the window ends '
            'to every rider who hit the target. Riders see live ones, with their progress, on their home screen.',
        actions: [
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(120, 44)),
            icon: const Icon(Icons.add_rounded),
            label: const Text('Incentive'),
            onPressed: () async {
              if (await _edit(context, stores, null)) await reload();
            },
          ),
        ],
        children: [
          TableCard(
            empty: 'No incentives yet.',
            columns: const ['Incentive', 'Store', 'When', 'Bonus', 'Status', 'Paid', 'Leaders', 'On', ''],
            rows: [
              for (final i in incentives)
                DataRow(
                  cells: [
                    DataCell(Text(i['name'] as String)),
                    DataCell(Text(i['store'] as String? ?? 'All stores')),
                    monoCell(
                      context,
                      '${DateFormat('d MMM').format(_ist(i['starts_at']))} ${_hm(i['starts_at'])} to '
                      '${DateFormat('d MMM').format(_ist(i['ends_at']))} ${_hm(i['ends_at'])}',
                    ),
                    DataCell(
                      Text(
                        i['kind'] == 'target'
                            ? '${rupees(i['amount'] as num)} for ${i['target_orders']} deliveries'
                            : '${rupees(i['amount'] as num)} per delivery',
                      ),
                    ),
                    DataCell(
                      StatusPill(
                        humanize(i['state'] as String),
                        color: switch (i['state']) {
                          'live' => c.ok,
                          'upcoming' => c.accent,
                          _ => c.muted,
                        },
                      ),
                    ),
                    monoCell(context, '${rupees(i['paid'] as num)} · ${i['riders_paid']} riders'),
                    DataCell(
                      Text(
                        i['leaders'] == null || asList(i['leaders']).isEmpty
                            ? '—'
                            : asList(i['leaders']).map((l) => '${l['name']} ${l['done']}').join(', '),
                        style: context.text.bodySmall,
                      ),
                    ),
                    DataCell(
                      Switch(
                        value: i['is_active'] == true,
                        onChanged: i['settled_at'] != null
                            ? null
                            : (v) async {
                                await attempt(
                                  context,
                                  () => api('ops_save_incentive', {
                                    'p': {'id': i['id'], 'is_active': v},
                                  }),
                                );
                                await reload();
                              },
                      ),
                    ),
                    DataCell(
                      i['settled_at'] != null
                          ? const SizedBox.shrink()
                          : TextButton(
                              onPressed: () async {
                                if (await _edit(context, stores, i)) await reload();
                              },
                              child: const Text('Edit'),
                            ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );

  Future<bool> _edit(BuildContext context, List<Json> stores, Json? i) async {
    final name = TextEditingController(text: i?['name'] as String? ?? '');
    var kind = i?['kind'] as String? ?? 'per_order';
    String store = i?['store_id'] as String? ?? '';
    final now = _istNow;
    var fromDay = i == null ? DateTime(now.year, now.month, now.day) : _ist(i['starts_at']);
    var toDay = i == null ? fromDay : _ist(i['ends_at']);
    fromDay = DateTime(fromDay.year, fromDay.month, fromDay.day);
    toDay = DateTime(toDay.year, toDay.month, toDay.day);
    final from = TextEditingController(text: i == null ? '18:00' : _hm(i['starts_at']));
    final to = TextEditingController(text: i == null ? '22:00' : _hm(i['ends_at']));
    final amount = TextEditingController(text: i == null ? '20' : '${(i['amount'] as num) / 100}');
    final target = TextEditingController(text: '${i?['target_orders'] ?? 20}');
    final days = [for (var d = -7; d < 35; d++) DateTime(now.year, now.month, now.day).add(Duration(days: d))];
    for (final d in [fromDay, toDay]) {
      if (!days.contains(d)) days.add(d);
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: Text(i == null ? 'New incentive' : 'Edit ${i['name']}'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: name,
                  decoration: const InputDecoration(labelText: 'Name riders see, e.g. Evening rush bonus'),
                ),
                const SizedBox(height: 10),
                if (i == null)
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'per_order', label: Text('Per delivery')),
                      ButtonSegment(value: 'target', label: Text('Delivery target')),
                    ],
                    selected: {kind},
                    onSelectionChanged: (v) => setDialog(() => kind = v.first),
                  ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: store,
                  decoration: const InputDecoration(labelText: 'Store'),
                  items: [
                    const DropdownMenuItem(value: '', child: Text('All stores')),
                    for (final s in stores)
                      DropdownMenuItem(value: s['id'] as String, child: Text('${s['code']} · ${s['name']}')),
                  ],
                  onChanged: (v) => store = v ?? '',
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<DateTime>(
                        initialValue: fromDay,
                        decoration: const InputDecoration(labelText: 'From'),
                        items: [for (final d in days) DropdownMenuItem(value: d, child: Text(_dayLabel(d)))],
                        onChanged: (v) => setDialog(() => fromDay = v!),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 90,
                      child: TextField(
                        controller: from,
                        decoration: const InputDecoration(labelText: 'HH:MM'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<DateTime>(
                        initialValue: toDay,
                        decoration: const InputDecoration(labelText: 'Until'),
                        items: [for (final d in days) DropdownMenuItem(value: d, child: Text(_dayLabel(d)))],
                        onChanged: (v) => setDialog(() => toDay = v!),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 90,
                      child: TextField(
                        controller: to,
                        decoration: const InputDecoration(labelText: 'HH:MM'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: amount,
                        decoration: InputDecoration(
                          labelText: kind == 'target' ? 'Bonus (₹)' : 'Bonus per delivery (₹)',
                        ),
                      ),
                    ),
                    if (kind == 'target') ...[
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: target,
                          decoration: const InputDecoration(labelText: 'Deliveries needed'),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !context.mounted) return false;
    final saved = await attempt(
      context,
      () => api('ops_save_incentive', {
        'p': {
          'id': ?i?['id'],
          'name': name.text.trim(),
          'kind': kind,
          'store_id': store.isEmpty ? null : store,
          'starts_at': _isoIst(fromDay, from.text.trim()),
          'ends_at': _isoIst(toDay, to.text.trim()),
          'amount': paiseFrom(amount.text),
          if (kind == 'target') 'target_orders': int.tryParse(target.text.trim()),
        },
      }),
    );
    return saved != null;
  }
}

// SOS desk -------------------------------------------------------------------------------------------------------------

class SosDeskPage extends StatefulWidget {
  const SosDeskPage({super.key});

  @override
  State<SosDeskPage> createState() => _SosDeskPageState();
}

class _SosDeskPageState extends State<SosDeskPage> {
  bool _all = false;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey(_all),
    every: const Duration(seconds: 5),
    load: () async => asList(await api('ops_incidents', {'p_open_only': !_all})),
    builder: (context, incidents, reload) {
      final c = context.colors;
      final open = incidents.where((i) => i['status'] != 'resolved').toList();
      return PageFrame(
        title: 'SOS desk',
        subtitle:
            'Alerts riders send from the SOS button, with their location. Pick one up so the rider knows help is '
            'coming, call them, then close it with what happened. Refreshes every 5 seconds.',
        actions: [
          FilterChip(
            label: const Text('Show closed alerts'),
            selected: _all,
            onSelected: (v) => setState(() => _all = v),
          ),
        ],
        children: [
          if (open.isEmpty)
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(color: c.ok.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(16)),
              child: Row(
                children: [
                  Icon(Icons.verified_user_outlined, color: c.ok),
                  const SizedBox(width: 12),
                  const Text('No open alerts. Every rider is fine.'),
                ],
              ),
            ),
          for (final i in incidents) ...[const SizedBox(height: 12), _IncidentCard(i: i, reload: reload)],
        ],
      );
    },
  );
}

class _IncidentCard extends StatelessWidget {
  const _IncidentCard({required this.i, required this.reload});
  final Json i;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = i['status'] as String;
    final tone = switch (status) {
      'open' => c.danger,
      'acknowledged' => c.warn,
      _ => c.muted,
    };
    final at = i['lat'] == null ? null : LatLng((i['lat'] as num).toDouble(), (i['lng'] as num).toDouble());
    return Container(
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: tone.withValues(alpha: status == 'resolved' ? 0.2 : 0.8),
          width: status == 'open' ? 2 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (at != null)
            SizedBox(
              width: 260,
              height: 190,
              child: FlutterMap(
                options: MapOptions(
                  initialCenter: at,
                  initialZoom: 15,
                  interactionOptions: const InteractionOptions(flags: InteractiveFlag.none),
                ),
                children: [
                  TileLayer(urlTemplate: mapTiles, userAgentPackageName: 'in.vestra.console'),
                  SimpleAttributionWidget(source: Text(mapCredit)),
                  MarkerLayer(
                    markers: [
                      Marker(
                        point: at,
                        width: 34,
                        height: 34,
                        child: _RiderDot(state: status == 'resolved' ? 'offline' : 'sos'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      StatusPill(switch (status) {
                        'open' => 'Needs someone',
                        'acknowledged' => 'Picked up',
                        _ => 'Closed',
                      }, color: tone),
                      const SizedBox(width: 8),
                      Text(_kind(i['kind']), style: context.text.titleMedium),
                      const Spacer(),
                      Text(
                        '${dayAndTime(i['created_at'])} · ${_ago(i['age_s'] as num)} ago',
                        style: context.text.bodySmall,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    '${i['rider']} · +${i['phone']} · ${i['store'] ?? ''}',
                    style: context.text.titleSmall,
                  ),
                  if (i['order_no'] != null) Text('On order ${i['order_no']}', style: context.text.bodySmall),
                  if (i['note'] != null) ...[
                    const SizedBox(height: 6),
                    Text('"${i['note']}"', style: context.text.bodyMedium),
                  ],
                  if (at != null)
                    SelectableText(
                      'Location: ${at.latitude.toStringAsFixed(5)}, ${at.longitude.toStringAsFixed(5)}',
                      style: mono(context, size: 12),
                    ),
                  const SizedBox(height: 6),
                  if (i['rider_safe_at'] != null)
                    Text(
                      'Rider marked themselves safe ${dayAndTime(i['rider_safe_at'])}.',
                      style: context.text.bodySmall?.copyWith(color: c.ok),
                    ),
                  if (i['acknowledged_by'] != null)
                    Text(
                      'Picked up by ${i['acknowledged_by']}, ${dayAndTime(i['acknowledged_at'])}.',
                      style: context.text.bodySmall,
                    ),
                  if (status == 'resolved')
                    Text('Closed by ${i['resolved_by']}: ${i['resolution']}', style: context.text.bodySmall),
                  if (status != 'resolved') ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        if (status == 'open')
                          FilledButton.icon(
                            style: FilledButton.styleFrom(backgroundColor: c.danger, minimumSize: const Size(0, 42)),
                            icon: const Icon(Icons.support_agent_rounded),
                            label: const Text('I\'m on it'),
                            onPressed: () async {
                              await attempt(context, () => api('ops_ack_incident', {'p_incident': i['id']}));
                              await reload();
                            },
                          ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: () async {
                            final note = await askText(
                              context,
                              'Close this alert',
                              hint: 'What happened and what was done',
                              multiline: true,
                            );
                            if (note == null || !context.mounted) return;
                            await attempt(
                              context,
                              () => api('ops_resolve_incident', {'p_incident': i['id'], 'p_note': note}),
                            );
                            await reload();
                          },
                          child: const Text('Close alert'),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// Own riders and 3PL riders -------------------------------------------------------------------------------------------

/// The two rider groups: riders Vestra hires, and riders a delivery partner (Shadowfax, Porter, ...) sends.
const riderFleets = {'own': 'Our riders', '3pl': '3PL riders'};

/// Tabs to switch between our own riders and 3PL riders, with how many are in each.
class FleetTabs extends StatelessWidget {
  const FleetTabs({
    super.key,
    required this.value,
    required this.onChanged,
    this.counts = const {},
    this.allowAll = false,
  });
  final String? value;
  final ValueChanged<String?> onChanged;
  final Map<String, int> counts;
  final bool allowAll;

  @override
  Widget build(BuildContext context) => SegmentedButton<String>(
    showSelectedIcon: false,
    segments: [
      if (allowAll) ButtonSegment(value: '', label: Text('All${counts[''] == null ? '' : ' ${counts['']}'}')),
      for (final f in riderFleets.entries)
        ButtonSegment(
          value: f.key,
          icon: Icon(f.key == 'own' ? Icons.badge_outlined : Icons.handshake_outlined),
          label: Text('${f.value}${counts[f.key] == null ? '' : ' ${counts[f.key]}'}'),
        ),
    ],
    selected: {value ?? ''},
    onSelectionChanged: (v) => onChanged(v.first == '' ? null : v.first),
  );
}

/// Partner name field that suggests partners already in use.
Widget _partnerField(TextEditingController ctl, List<String> partners) => Autocomplete<String>(
  initialValue: TextEditingValue(text: ctl.text),
  optionsBuilder: (v) => partners.where((p) => p.toLowerCase().contains(v.text.toLowerCase())),
  onSelected: (v) => ctl.text = v,
  fieldViewBuilder: (context, field, focus, _) => TextField(
    controller: field,
    focusNode: focus,
    onChanged: (v) => ctl.text = v,
    decoration: const InputDecoration(labelText: 'Delivery partner, e.g. Shadowfax'),
  ),
);

/// Adds a rider by phone number. Returns true when one was added or invited.
Future<bool> addRider(BuildContext context, {required String fleet, required List<String> partners}) async {
  final stores = asList(await api('list_stores'));
  if (!context.mounted) return false;
  final name = TextEditingController();
  final phone = TextEditingController();
  final vehicle = TextEditingController();
  final partner = TextEditingController(text: partners.length == 1 ? partners.first : '');
  var kind = fleet;
  var store = stores.firstOrNull?['code'] as String? ?? '';
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialog) => AlertDialog(
        title: const Text('Add a rider'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              FleetTabs(value: kind, onChanged: (v) => setDialog(() => kind = v ?? 'own')),
              const SizedBox(height: 6),
              Text(
                kind == 'own' ? 'Our riders book shifts, get the hourly minimum and earn incentives.' : '3PL riders get orders when none of our riders is free. The partner pays them; we pay the partner.',
                style: context.text.bodySmall,
              ),
              const SizedBox(height: 10),
              TextField(
                controller: name,
                decoration: const InputDecoration(labelText: 'Full name'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: phone,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(labelText: 'Mobile number', prefixText: '+91 '),
              ),
              const SizedBox(height: 10),
              if (kind == '3pl') ...[_partnerField(partner, partners), const SizedBox(height: 10)],
              DropdownButtonFormField<String>(
                initialValue: store,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Store'),
                items: [
                  for (final s in stores)
                    DropdownMenuItem(value: s['code'] as String, child: Text('${s['code']} · ${s['name']}')),
                ],
                onChanged: (v) => store = v ?? '',
              ),
              const SizedBox(height: 10),
              TextField(
                controller: vehicle,
                decoration: const InputDecoration(labelText: 'Bike number (optional)'),
              ),
              const SizedBox(height: 8),
              Text(
                'They sign in to the Partner app with this number and upload their documents for review.',
                style: context.text.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Add rider'),
          ),
        ],
      ),
    ),
  );
  if (ok != true || !context.mounted) return false;
  final res = await attempt(
    context,
    () => api('ops_add_rider', {
      'p_phone': phone.text,
      'p_name': name.text.trim(),
      'p_store_code': store,
      'p_fleet': kind,
      'p_partner': kind == '3pl' ? partner.text.trim() : null,
      'p_vehicle_no': vehicle.text.trim(),
    }),
  );
  if (res == null || !context.mounted) return false;
  showNote(
    context,
    asJson(res)['invited'] == true
        ? '${name.text.trim()} is added. They become a rider when they first sign in.'
        : '${name.text.trim()} is now a rider.',
  );
  return true;
}

/// Moves a rider between our own fleet and a 3PL partner.
Future<bool> moveRider(BuildContext context, Json rider, {required List<String> partners}) async {
  final toOwn = rider['fleet'] == '3pl';
  final partner = TextEditingController();
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(toOwn ? 'Make ${rider['name']} one of our riders?' : 'Move ${rider['name']} to a 3PL partner?'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              toOwn
                  ? 'They can book shifts and earn incentives from now on.'
                  : 'Their upcoming shift bookings are cancelled and they stop earning Vestra incentives.',
              style: context.text.bodyMedium,
            ),
            if (!toOwn) ...[const SizedBox(height: 12), _partnerField(partner, partners)],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(toOwn ? 'Make our rider' : 'Move to 3PL'),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return false;
  final res = await attempt(
    context,
    () => api('ops_set_rider_fleet', {
      'p_user': rider['user_id'],
      'p_fleet': toOwn ? 'own' : '3pl',
      'p_partner': toOwn ? null : partner.text.trim(),
    }),
  );
  return res != null;
}

/// One card per 3PL partner: riders, who's online, and deliveries and pay this week.
class PartnerSummary extends StatelessWidget {
  const PartnerSummary({super.key, required this.partners});
  final List<Json> partners;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 12,
    runSpacing: 12,
    children: [
      for (final p in partners)
        Container(
          width: 260,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.handshake_outlined, size: 18, color: context.colors.accent),
                  const SizedBox(width: 8),
                  Expanded(child: Text(p['partner'] as String, style: context.text.titleMedium)),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '${p['riders']} ${p['riders'] == 1 ? 'rider' : 'riders'} · ${p['approved']} approved · ${p['online']} online',
                style: context.text.bodySmall,
              ),
              const SizedBox(height: 4),
              Text(
                '${p['week_deliveries']} deliveries this week · ${rupees(p['week_pay'] as num)} to bill',
                style: context.text.bodyMedium,
              ),
            ],
          ),
        ),
    ],
  );
}

// Rider load and auto pause ------------------------------------------------------------------------------------------

/// Colour for a load factor against the pause and reopen lines.
Color _loadTone(BuildContext context, num f, num above, num below) =>
    f >= above ? context.colors.danger : (f > below ? context.colors.warn : context.colors.ok);

/// One card per store: orders waiting per free rider, whether the store is taking orders, and its auto pause switch.
class StoreLoadStrip extends StatelessWidget {
  const StoreLoadStrip({super.key, required this.loads, required this.reload});
  final List<Json> loads;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rules = loads.firstOrNull;
    final paused = loads.where((l) => l['paused_at'] != null).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (paused.isNotEmpty) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(color: c.warn.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(12)),
            child: Row(
              children: [
                Icon(Icons.pause_circle_filled_rounded, color: c.warn),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    paused
                        .map(
                          (l) =>
                              '${l['code']} is paused for new orders '
                              '(${l['pause_reason'] == 'no_riders' ? 'no rider online' : 'load ${_fmt(l['load_factor'])}'}, '
                              '${_ago(l['paused_s'] as num)})',
                        )
                        .join(' · '),
                    style: context.text.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                Text('Reopens by itself below ${_fmt(rules?['resume_below'])}', style: context.text.bodySmall),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        Wrap(
          spacing: 12,
          runSpacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final l in loads) _StoreLoadCard(l: l, reload: reload),
            if (rules != null)
              TextButton.icon(
                icon: const Icon(Icons.tune_rounded, size: 18),
                label: Text('Pause at ${_fmt(rules['pause_above'])} · reopen at ${_fmt(rules['resume_below'])}'),
                onPressed: () async {
                  if (await editLoadRules(context, rules)) await reload();
                },
              ),
          ],
        ),
      ],
    );
  }
}

String _fmt(dynamic v) {
  final t = (num.tryParse('$v') ?? 0).toStringAsFixed(2);
  return t.endsWith('0') ? t.substring(0, t.length - 1) : t;
}

class _StoreLoadCard extends StatelessWidget {
  const _StoreLoadCard({required this.l, required this.reload});
  final Json l;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final f = num.tryParse('${l['load_factor']}') ?? 0;
    final above = num.tryParse('${l['pause_above']}') ?? 1.5;
    final below = num.tryParse('${l['resume_below']}') ?? 1.2;
    final paused = l['paused_at'] != null;
    final tone = _loadTone(context, f, above, below);
    final status = !(l['hours_open'] as bool)
        ? ('Closed for the night', c.muted)
        : paused
        ? ('Paused · ${_ago(l['paused_s'] as num)}', c.danger)
        : l['high_s'] != null && l['auto_pause'] == true
        ? ('Pausing soon', c.warn)
        : ('Taking orders', c.ok);
    return Container(
      width: 300,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: paused ? c.danger : c.surface, width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text('${l['code']}', style: mono(context, size: 13))),
              StatusPill(status.$1, color: status.$2),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                _fmt(f),
                style: context.text.headlineMedium?.copyWith(color: tone, fontWeight: FontWeight.w700),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    'rider load · ${l['waiting']} waiting, ${l['free_riders']} free of ${l['online_riders']} online',
                    style: context.text.bodySmall,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (context, box) {
              final scale = above * 1.6;
              double at(num v) => (v / scale).clamp(0, 1) * box.maxWidth;
              return SizedBox(
                height: 14,
                child: Stack(
                  children: [
                    Positioned.fill(
                      top: 4,
                      bottom: 4,
                      child: DecoratedBox(
                        decoration: BoxDecoration(color: c.line, borderRadius: BorderRadius.circular(3)),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      top: 4,
                      bottom: 4,
                      width: at(f),
                      child: DecoratedBox(
                        decoration: BoxDecoration(color: tone, borderRadius: BorderRadius.circular(3)),
                      ),
                    ),
                    for (final (v, col) in [(below, c.ok), (above, c.danger)])
                      Positioned(
                        left: at(v) - 1,
                        top: 0,
                        bottom: 0,
                        width: 2,
                        child: ColoredBox(color: col),
                      ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  '${l['pauses_today']} ${l['pauses_today'] == 1 ? 'pause' : 'pauses'} today',
                  style: context.text.bodySmall,
                ),
              ),
              Text('Auto pause', style: context.text.bodySmall),
              Switch(
                value: l['auto_pause'] == true,
                onChanged: (on) async {
                  await attempt(context, () => api('ops_set_auto_pause', {'p_store': l['store_id'], 'p_on': on}));
                  await reload();
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The rider-load auto-pause rules for every store. Returns whether they were saved.
Future<bool> editLoadRules(BuildContext context, Json rules) async {
  final above = TextEditingController(text: _fmt(rules['pause_above']));
  final below = TextEditingController(text: _fmt(rules['resume_below']));
  final hold = TextEditingController(text: '${((rules['hold_s'] as num) / 60).round()}');
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Auto pause rules'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Rider load is orders waiting for a rider divided by free riders. A store stops taking new orders when '
              'its load stays at or above the pause line, and starts again when it drops to the reopen line.',
              style: context.text.bodySmall,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: above,
                    decoration: const InputDecoration(labelText: 'Pause at'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: below,
                    decoration: const InputDecoration(labelText: 'Reopen at'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: hold,
              decoration: const InputDecoration(labelText: 'Wait before acting (minutes)'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Save')),
      ],
    ),
  );
  if (ok != true || !context.mounted) return false;
  final res = await attempt(
    context,
    () => api('ops_set_load_rules', {
      'p_pause_above': num.tryParse(above.text.trim()),
      'p_resume_below': num.tryParse(below.text.trim()),
      'p_hold_seconds': ((num.tryParse(hold.text.trim()) ?? 2) * 60).round(),
    }),
  );
  return res != null;
}

// Rider cash -------------------------------------------------------------------

/// Cash each rider holds from pay-at-door orders, against their limit. Ops can record cash handed in to them.
class RiderCashPage extends StatelessWidget {
  const RiderCashPage({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    every: const Duration(seconds: 15),
    load: () async => asList(await api('ops_rider_cash')),
    builder: (context, riders, reload) {
      final c = context.colors;
      final held = riders.fold<num>(0, (s, r) => s + (r['held'] as num));
      final over = riders.where((r) => r['blocked'] == true).length;
      return PageFrame(
        title: 'Rider cash',
        subtitle:
            'Cash riders collected at the door and haven\'t deposited yet. Riders over their limit get no new orders '
            'until they deposit at their store or by UPI. Change the limits in Settings.',
        children: [
          Wrap(spacing: 12, runSpacing: 12, children: [
            SizedBox(width: 220, child: StatTile('Cash with riders', rupees(held))),
            SizedBox(width: 220, child: StatTile('Over their limit', '$over')),
          ]),
          const SizedBox(height: 16),
          TableCard(
            empty: 'No riders yet.',
            columns: const ['Rider', 'Phone', 'Store', 'Holds', 'Limit', 'Status', 'Deliveries', 'Last deposit', ''],
            rows: [
              for (final r in riders)
                DataRow(
                  cells: [
                    DataCell(Text(r['name'] as String)),
                    monoCell(context, r['phone'] as String? ?? ''),
                    monoCell(context, r['store'] as String? ?? ''),
                    monoCell(context, rupees(r['held'] as num)),
                    monoCell(context, rupees(r['limit'] as num)),
                    DataCell(
                      r['blocked'] == true
                          ? StatusPill('Over limit, no orders', color: c.danger)
                          : (r['held'] as num) > 0
                          ? StatusPill('Holding cash', color: c.warn)
                          : StatusPill('Clear', color: c.ok),
                    ),
                    DataCell(Text('${r['deliveries']}')),
                    DataCell(Text(r['last_deposit_at'] == null ? '—' : dayAndTime(r['last_deposit_at']))),
                    DataCell(
                      (r['held'] as num) <= 0
                          ? const SizedBox.shrink()
                          : OutlinedButton(
                              onPressed: () async {
                                final v = await askText(
                                  context,
                                  'Cash received from ${r['name']} (₹)',
                                  initial: ((r['held'] as num) / 100).toStringAsFixed(0),
                                );
                                final amount = double.tryParse(v?.trim() ?? '');
                                if (amount == null || !context.mounted) return;
                                await attempt(
                                  context,
                                  () => api('store_take_cash', {'p_rider': r['user_id'], 'p_amount': (amount * 100).round()}),
                                );
                                await reload();
                              },
                              child: const Text('Record deposit'),
                            ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}

// Rider skips --------------------------------------------------------------------------------------------------------

/// Today's skips per rider: who went over the free limit (no bonuses today, a fee per extra skip), the limit and fee
/// themselves, and a way to waive a rider's day.
class RiderSkipsPage extends StatelessWidget {
  const RiderSkipsPage({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
    every: const Duration(seconds: 15),
    load: () async => asJson(await api('ops_rider_skips')),
    builder: (context, d, reload) {
      final c = context.colors;
      final riders = asList(d['riders']);
      final limit = d['limit'] as num;
      final fee = d['fee'] as num;
      final skipped = riders.fold<num>(0, (s, r) => s + (r['skips'] as num));
      final over = riders.where((r) => r['over'] == true).length;
      final fees = riders.fold<num>(0, (s, r) => s + (r['fees'] as num));

      Future<void> setNumber(String key, String title, num current, {bool rupeesIn = false}) async {
        final v = await askText(context, title, initial: '${rupeesIn ? current / 100 : current}'.replaceAll(RegExp(r'\.0$'), ''));
        final n = num.tryParse(v?.trim() ?? '');
        if (n == null || !context.mounted) return;
        await attempt(context, () => api('ops_set_config', {'p_key': key, 'p_value': rupeesIn ? (n * 100).round() : n.round()}));
        await reload();
      }

      return PageFrame(
        title: 'Rider skips',
        subtitle:
            'Riders get $limit free skips a day. Past that they lose bonuses for the rest of the day'
            '${fee > 0 ? ' and pay ${rupees(fee)} for each extra skip' : ''}. Offers left to time out don\'t count. '
            'Counts reset at midnight.',
        actions: [
          OutlinedButton.icon(
            icon: const Icon(Icons.tune_rounded, size: 18),
            label: Text('Free skips a day: $limit'),
            onPressed: () => setNumber('rejection_limit', 'Free skips a day', limit),
          ),
          OutlinedButton.icon(
            icon: const Icon(Icons.currency_rupee_rounded, size: 18),
            label: Text(fee > 0 ? 'Fee per extra skip: ${rupees(fee)}' : 'Fee per extra skip: off'),
            onPressed: () => setNumber('rejection_fee', 'Fee per extra skip (₹, 0 turns it off)', fee, rupeesIn: true),
          ),
        ],
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              SizedBox(width: 200, child: StatTile('Skips today', '$skipped')),
              SizedBox(width: 200, child: StatTile('Over the limit', '$over', tone: over > 0 ? c.danger : null)),
              SizedBox(width: 200, child: StatTile('Skip fees today', rupees(fees))),
            ],
          ),
          const SizedBox(height: 16),
          TableCard(
            empty: 'No approved riders yet.',
            columns: const ['Rider', 'Phone', 'Store', 'Skips today', 'Status', 'Fees today', 'Skipped', 'Last skip', ''],
            rows: [
              for (final r in riders)
                DataRow(
                  cells: [
                    DataCell(Text(r['name'] as String)),
                    monoCell(context, r['phone'] as String? ?? ''),
                    monoCell(context, r['store'] as String? ?? ''),
                    monoCell(context, '${r['skips']} of $limit'),
                    DataCell(
                      r['over'] == true
                          ? StatusPill('Over, no bonuses today', color: c.danger)
                          : (r['skips'] as num) > 0
                          ? StatusPill('Within the limit', color: c.warn)
                          : (r['waived'] as num) > 0
                          ? StatusPill('Waived today', color: c.accent)
                          : StatusPill('No skips', color: c.ok),
                    ),
                    monoCell(context, rupees(r['fees'] as num)),
                    DataCell(
                      SizedBox(
                        width: 220,
                        child: Text(
                          [
                            for (final s in asList(r['skipped']))
                              '${s['order_no']}${s['waived'] == true ? ' (waived)' : ''}',
                          ].join(', '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: context.text.bodySmall,
                        ),
                      ),
                    ),
                    DataCell(Text(r['last_skip_at'] == null ? '—' : dayAndTime(r['last_skip_at']))),
                    DataCell(
                      (r['skips'] as num) == 0
                          ? const SizedBox.shrink()
                          : OutlinedButton(
                              onPressed: () async {
                                if (!await confirm(
                                  context,
                                  'Waive ${r['name']}\'s skips today?',
                                  'Their skip count goes back to 0, bonuses come back for today, and today\'s unpaid '
                                      'skip fees are removed.',
                                  yes: 'Waive',
                                )) {
                                  return;
                                }
                                if (!context.mounted) return;
                                await attempt(context, () => api('ops_waive_skips', {'p_rider': r['user_id']}));
                                await reload();
                              },
                              child: const Text('Waive today'),
                            ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}
