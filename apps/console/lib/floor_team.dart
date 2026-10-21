import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:vestra_core/vestra_core.dart';

import 'store_scope.dart';

// Floor team: every store's pickers, assistant managers and managers with their attendance (full, half or absent days
// by online hours) and PPT for a date range, and a per-person, per-day CSV for payroll. The server gives every store;
// this page narrows.

const _results = {'full': 'Full day', 'half': 'Half day', 'absent': 'Absent', 'today': 'Today (open)', 'none': 'No shift'};
const _roles = {'store_staff': 'Picker', 'assistant_store_manager': 'Assistant manager', 'store_manager': 'Store manager'};

String _hours(dynamic s) => ((s as num) / 3600).toStringAsFixed(1);

class FloorTeamPage extends StatefulWidget {
  const FloorTeamPage({super.key});

  @override
  State<FloorTeamPage> createState() => _FloorTeamPageState();
}

class _FloorTeamPageState extends State<FloorTeamPage> {
  final _f = DateFormat('yyyy-MM-dd');
  String _scope = 'india';
  String? _pick;
  late DateTimeRange _range = () {
    final now = DateTime.now();
    return DateTimeRange(start: DateTime(now.year, now.month), end: DateTime(now.year, now.month, now.day));
  }();

  @override
  Widget build(BuildContext context) => Live<Json>(
    key: ValueKey(_range),
    load: () async => asJson(await api('ops_floor_report', {'p_from': _f.format(_range.start), 'p_to': _f.format(_range.end)})),
    builder: (context, d, reload) {
      final c = context.colors;
      final (options, pick, stores) = narrowStores(asList(d['stores']), _scope, _pick);
      final people = [
        for (final p in asList(d['people']))
          if (stores.containsKey(p['store_id'])) p,
      ];
      int count(Json p, String r) => asList(p['days']).where((x) => x['result'] == r).length;
      String n(dynamic v, [String unit = '']) => v == null ? '' : '$v$unit';

      return PageFrame(
        title: 'Floor team',
        subtitle:
            '${_scope == 'india' ? 'All of India' : options[pick] ?? ''} · ${DateFormat('d MMM').format(_range.start)} – '
            '${DateFormat('d MMM yyyy').format(_range.end)}. A full day is 9 hours online, a half day 4.5. PPT is out of 100: '
            'half speed against the pick timer, half orders on time, with missed orders counted as late.',
        actions: [
          OutlinedButton.icon(
            onPressed: () async {
              final r = await showDateRangePicker(
                context: context,
                firstDate: DateTime(2026),
                lastDate: DateTime.now(),
                initialDateRange: _range,
              );
              if (r != null) setState(() => _range = r);
            },
            icon: const Icon(Icons.date_range_rounded, size: 18),
            label: const Text('Dates'),
          ),
          OutlinedButton.icon(
            onPressed: () => saveCsv('vestra-floor-team-${_f.format(_range.start)}-${_f.format(_range.end)}.csv', [
              [
                'Day',
                'Store',
                'Staff code',
                'Name',
                'Role',
                'Online (h)',
                'Break (h)',
                'Attendance',
                'Orders',
                'Pieces',
                'Sec per piece',
                'On time %',
                'Missed',
                'Not available',
                'PPT',
              ],
              for (final p in people)
                for (final day in asList(p['days']))
                  [
                    day['day'],
                    p['store_code'],
                    p['code'],
                    p['name'],
                    _roles[p['role']] ?? p['role'],
                    _hours(day['online_s']),
                    _hours(day['break_s']),
                    _results[day['result']],
                    asJson(day['ppt'])['orders'],
                    asJson(day['ppt'])['pieces'],
                    asJson(day['ppt'])['sec_per_piece'],
                    asJson(day['ppt'])['on_time_pct'],
                    asJson(day['ppt'])['misses'],
                    asJson(day['ppt'])['pna'],
                    asJson(day['ppt'])['score'],
                  ],
            ]),
            icon: const Icon(Icons.download_rounded, size: 18),
            label: const Text('Payroll CSV'),
          ),
        ],
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: scopePickers(
              _scope,
              pick,
              options,
              (s, p) => setState(() {
                _scope = s;
                _pick = p;
              }),
            ),
          ),
          const SizedBox(height: 16),
          TableCard(
            empty: 'Nobody on a store floor team here yet.',
            columns: const ['Person', 'Store', 'Role', 'Online (h)', 'Full', 'Half', 'Absent', 'Orders', 'Sec / piece', 'On time', 'PPT'],
            rows: [
              for (final p in people)
                DataRow(
                  cells: [
                    DataCell(Text('${p['code'] ?? ''} · ${p['name'] ?? ''}')),
                    DataCell(Text('${p['store_code']}')),
                    DataCell(Text(_roles[p['role']] ?? '${p['role']}')),
                    DataCell(Text(_hours(asJson(p['ppt'])['online_s']))),
                    DataCell(Text('${count(p, 'full')}')),
                    DataCell(Text('${count(p, 'half')}', style: TextStyle(color: count(p, 'half') > 0 ? c.warn : null))),
                    DataCell(Text('${count(p, 'absent')}', style: TextStyle(color: count(p, 'absent') > 0 ? c.danger : null))),
                    DataCell(Text('${asJson(p['ppt'])['orders']}')),
                    DataCell(Text(n(asJson(p['ppt'])['sec_per_piece'], 's'))),
                    DataCell(Text(n(asJson(p['ppt'])['on_time_pct'], '%'))),
                    DataCell(Text(n(asJson(p['ppt'])['score']), style: mono(context, weight: FontWeight.w800))),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}
