import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:vestra_core/vestra_core.dart';

import 'floor.dart';

// The person's profile: who they are, ending the shift, and attendance by week and month (full, half or absent days,
// hours online), as the server works it out.

Color resultColour(BuildContext context, String? r) {
  final c = context.colors;
  return switch (r) {
    'full' => c.ok,
    'half' => c.warn,
    'absent' => c.danger,
    'today' => c.accent,
    _ => c.line,
  };
}

String resultLabel(String? r) => switch (r) {
  'full' => 'Full day',
  'half' => 'Half day',
  'absent' => 'Absent',
  'today' => 'Today, in progress',
  _ => 'No shift',
};

String _iso(DateTime d) => DateFormat('yyyy-MM-dd').format(d);

class ProfileTab extends StatefulWidget {
  const ProfileTab({super.key, required this.me, required this.onlineToday, required this.onShift});
  final Json me;
  final int onlineToday;
  final Future<void> Function(String action) onShift;

  @override
  State<ProfileTab> createState() => _ProfileTabState();
}

class _ProfileTabState extends State<ProfileTab> {
  bool _month = false;
  DateTime _anchor = DateTime.now();

  (DateTime, DateTime) get _range {
    final a = DateTime(_anchor.year, _anchor.month, _anchor.day);
    if (_month) return (DateTime(a.year, a.month, 1), DateTime(a.year, a.month + 1, 0));
    final monday = a.subtract(Duration(days: a.weekday - 1));
    return (monday, monday.add(const Duration(days: 6)));
  }

  void _move(int step) => setState(() {
    _anchor = _month ? DateTime(_anchor.year, _anchor.month + step, 1) : _anchor.add(Duration(days: 7 * step));
  });

  Future<void> _endShift() async {
    final me = widget.me;
    final rules = asJson(me['rules']);
    final online = widget.onlineToday;
    final verdict = online >= (rules['full_s'] as num)
        ? 'a full day'
        : online >= (rules['half_s'] as num)
        ? 'a half day'
        : 'absent (loss of pay)';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('End your shift?'),
        content: Text(
          'You\'ve filled ${hm(online)} of ${hm(rules['full_s'] as num)} today. If you don\'t come back today, it counts as $verdict.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Keep working')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('End shift')),
        ],
      ),
    );
    if (ok == true) await widget.onShift('sign_out');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final me = widget.me;
    final (from, to) = _range;
    final name = '${me['name'] ?? 'No name'}';
    final initials = name.split(' ').where((w) => w.isNotEmpty).take(2).map((w) => w[0].toUpperCase()).join();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            CircleAvatar(
              radius: 30,
              backgroundColor: c.accent,
              child: Text(
                initials,
                style: context.text.titleLarge?.copyWith(color: c.onAccent, fontWeight: FontWeight.w800),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name, style: context.text.titleLarge),
                  Text('${me['staff_code'] ?? ''} · ${roleName(me['role'])}', style: mono(context, size: 13, color: c.muted)),
                  Text('${asJson(me['store'])['name']}', style: context.text.bodySmall?.copyWith(color: c.muted)),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        const _PptCard(),
        const SizedBox(height: 24),
        Text('Attendance', style: context.text.titleMedium),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Week')),
                  ButtonSegment(value: true, label: Text('Month')),
                ],
                selected: {_month},
                onSelectionChanged: (s) => setState(() {
                  _month = s.first;
                  _anchor = DateTime.now();
                }),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            IconButton(
              tooltip: _month ? 'Previous month' : 'Previous week',
              onPressed: () => _move(-1),
              icon: const Icon(Icons.chevron_left_rounded),
            ),
            Expanded(
              child: Text(
                _month ? DateFormat('MMMM yyyy').format(from) : '${DateFormat('d MMM').format(from)} – ${DateFormat('d MMM').format(to)}',
                textAlign: TextAlign.center,
                style: context.text.titleMedium,
              ),
            ),
            IconButton(
              tooltip: _month ? 'Next month' : 'Next week',
              onPressed: to.isBefore(DateTime.now()) ? () => _move(1) : null,
              icon: const Icon(Icons.chevron_right_rounded),
            ),
          ],
        ),
        Live<Json>(
          key: ValueKey('${_iso(from)}|${_iso(to)}|${me['state']}|${(asJson(me['today'])['online_s'] as num) ~/ 300}'),
          load: () async => asJson(await api('floor_attendance', {'p_from': _iso(from), 'p_to': _iso(to)})),
          builder: (context, a, _) {
            final days = asList(a['days']);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: StatTile('Online', hm(a['online_s'] as num))),
                    const SizedBox(width: 8),
                    Expanded(child: StatTile('Full', '${a['full']}', tone: c.ok)),
                    const SizedBox(width: 8),
                    Expanded(child: StatTile('Half', '${a['half']}', tone: (a['half'] as num) > 0 ? c.warn : null)),
                    const SizedBox(width: 8),
                    Expanded(child: StatTile('Absent', '${a['absent']}', tone: (a['absent'] as num) > 0 ? c.danger : null)),
                  ],
                ),
                const SizedBox(height: 14),
                if (_month)
                  _MonthGrid(days: days, first: from)
                else
                  _WeekBars(days: days, fullS: (asJson(me['rules'])['full_s'] as num).toInt()),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 14,
                  runSpacing: 6,
                  children: [
                    for (final r in ['full', 'half', 'absent', 'today', 'none'])
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(color: resultColour(context, r), borderRadius: BorderRadius.circular(3)),
                          ),
                          const SizedBox(width: 6),
                          Text(resultLabel(r), style: context.text.bodySmall),
                        ],
                      ),
                  ],
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 24),
        if (me['state'] != 'off')
          OutlinedButton.icon(
            onPressed: _endShift,
            style: OutlinedButton.styleFrom(foregroundColor: c.danger, minimumSize: const Size.fromHeight(50)),
            icon: const Icon(Icons.logout_rounded),
            label: const Text('End shift'),
          ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: me['state'] == 'off' ? signOut : null,
          child: Text(me['state'] == 'off' ? 'Sign out of this phone' : 'End your shift before signing out'),
        ),
      ],
    );
  }
}

/// PPT, picking performance: the score out of 100 (half speed against the pick timer, half orders on time, with missed
/// orders counted as late) and what it's made of, for today, this week or this month.
class _PptCard extends StatefulWidget {
  const _PptCard();

  @override
  State<_PptCard> createState() => _PptCardState();
}

class _PptCardState extends State<_PptCard> {
  String _period = 'today';

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Live<Json>(
      every: const Duration(minutes: 1),
      load: () async => asJson(await api('floor_ppt')),
      builder: (context, all, _) {
        final p = asJson(all[_period]);
        final score = p['score'] as num?;
        final tone = score == null ? c.muted : (score >= 80 ? c.ok : (score >= 60 ? c.warn : c.danger));
        String n(dynamic v, [String unit = '']) => v == null ? '—' : '$v$unit';
        return Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(22)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text('PPT', style: context.text.titleMedium),
                  const Spacer(),
                  SegmentedButton<String>(
                    showSelectedIcon: false,
                    style: const ButtonStyle(visualDensity: VisualDensity.compact),
                    segments: const [
                      ButtonSegment(value: 'today', label: Text('Today')),
                      ButtonSegment(value: 'week', label: Text('Week')),
                      ButtonSegment(value: 'month', label: Text('Month')),
                    ],
                    selected: {_period},
                    onSelectionChanged: (s) => setState(() => _period = s.first),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  SizedBox(
                    width: 92,
                    height: 92,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        CircularProgressIndicator(
                          value: (score ?? 0) / 100,
                          strokeWidth: 8,
                          color: tone,
                          backgroundColor: c.bg,
                          strokeCap: StrokeCap.round,
                        ),
                        Center(
                          child: Text(
                            n(score),
                            style: mono(context, size: 30, weight: FontWeight.w800, color: tone),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      score == null
                          ? 'No orders picked yet. Your score starts with your first order.'
                          : 'Half is speed against the pick timer (${p['speed'] ?? 0}), half is orders on time (${p['on_time_pct']}%). '
                                'A missed order counts as late.',
                      style: context.text.bodySmall?.copyWith(color: c.muted),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(child: StatTile('Sec / piece', n(p['sec_per_piece'], 's'))),
                  const SizedBox(width: 8),
                  Expanded(child: StatTile('On time', n(p['on_time_pct'], '%'))),
                  const SizedBox(width: 8),
                  Expanded(child: StatTile('Pieces / hr', n(p['pieces_per_hour']))),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '${p['orders']} orders · ${p['pieces']} pieces · ${p['misses']} missed · ${p['pna']} not available',
                style: context.text.bodySmall?.copyWith(color: (p['misses'] as num) > 0 ? c.warn : c.muted),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Seven days, each a bar of online hours against the full day, coloured by the day's result.
class _WeekBars extends StatelessWidget {
  const _WeekBars({required this.days, required this.fullS});
  final List<Json> days;
  final int fullS;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      height: 190,
      padding: const EdgeInsets.fromLTRB(10, 14, 10, 10),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (final d in days)
            Expanded(
              child: Tooltip(
                message: '${resultLabel(d['result'] as String?)} · ${hm(d['online_s'] as num)} online',
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Text(d['result'] == 'none' ? '' : hm(d['online_s'] as num), style: context.text.labelSmall?.copyWith(color: c.muted)),
                    const SizedBox(height: 4),
                    Container(
                      height: 110 * ((d['online_s'] as num) / fullS).clamp(0.04, 1.0),
                      margin: const EdgeInsets.symmetric(horizontal: 6),
                      decoration: BoxDecoration(
                        color: resultColour(context, d['result'] as String?),
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(DateFormat('E').format(DateTime.parse('${d['day']}')).substring(0, 2), style: context.text.labelMedium),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A month as a calendar, Monday first, each day coloured by its result.
class _MonthGrid extends StatelessWidget {
  const _MonthGrid({required this.days, required this.first});
  final List<Json> days;
  final DateTime first;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final lead = first.weekday - 1;
    final today = DateTime.now();
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(
        children: [
          Row(
            children: [
              for (final d in ['Mo', 'Tu', 'We', 'Th', 'Fr', 'Sa', 'Su'])
                Expanded(
                  child: Text(
                    d,
                    textAlign: TextAlign.center,
                    style: context.text.labelSmall?.copyWith(color: c.muted),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          GridView.count(
            crossAxisCount: 7,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 6,
            crossAxisSpacing: 6,
            children: [
              for (var i = 0; i < lead; i++) const SizedBox.shrink(),
              for (final d in days)
                Builder(
                  builder: (context) {
                    final date = DateTime.parse('${d['day']}');
                    final future = date.isAfter(today);
                    final r = d['result'] as String?;
                    final colour = future ? c.bg : resultColour(context, r);
                    return Tooltip(
                      message: '${DateFormat('d MMM').format(date)} · ${resultLabel(r)} · ${hm(d['online_s'] as num)} online',
                      child: Container(
                        decoration: BoxDecoration(
                          color: r == 'none' || future ? c.bg : colour.withValues(alpha: 0.85),
                          borderRadius: BorderRadius.circular(8),
                          border: date.year == today.year && date.month == today.month && date.day == today.day
                              ? Border.all(color: c.ink, width: 1.5)
                              : null,
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          '${date.day}',
                          style: context.text.labelMedium?.copyWith(
                            color: r == 'none' || future ? c.muted : c.bg,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }
}
