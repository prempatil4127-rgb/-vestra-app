import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vestra_core/vestra_core.dart';

import 'rider.dart';

// Shifts, incentives and safety for riders.

String _hours(num seconds) {
  final m = (seconds / 60).floor();
  return m < 60 ? '$m min' : '${m ~/ 60} h ${m % 60} min';
}

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String _day(dynamic v) {
  final t = parseTime(v)!;
  final now = DateTime.now();
  final days = DateTime(t.year, t.month, t.day).difference(DateTime(now.year, now.month, now.day)).inDays;
  if (days == 0) return 'Today';
  if (days == 1) return 'Tomorrow';
  return '${_weekdays[t.weekday - 1]} ${t.day} ${_months[t.month - 1]}';
}

String _span(Json s) => '${clock(s['starts_at'])} to ${clock(s['ends_at'])}';

// Home card -------------------------------------------------------------------------------------------------------------

/// Today's shift, live incentives and any open alert, shown on the rider's home screen.
class RiderTodayCard extends StatelessWidget {
  const RiderTodayCard({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
    every: const Duration(seconds: 15),
    load: () async => asJson(await api('rider_today')),
    builder: (context, t, reload) {
      final c = context.colors;
      final shift = t['shift'] == null ? null : asJson(t['shift']);
      final next = t['next_shift'] == null ? null : asJson(t['next_shift']);
      final sos = t['sos'] == null ? null : asJson(t['sos']);
      final incentives = asList(t['incentives']);
      Future<void> openShifts() async {
        await Navigator.push(context, MaterialPageRoute(builder: (_) => const ShiftsScreen()));
        await reload();
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (sos != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Material(
                color: c.danger,
                borderRadius: BorderRadius.circular(16),
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () async {
                    await Navigator.push(context, MaterialPageRoute(builder: (_) => const SosScreen()));
                    await reload();
                  },
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      children: [
                        const Icon(Icons.sos_rounded, color: Colors.white, size: 28),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            sos['acknowledged_at'] == null
                                ? 'Your alert is sent. Vestra ops are being told now.'
                                : 'Vestra ops have your alert and are calling you.',
                            style: context.text.bodyMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w600),
                          ),
                        ),
                        const Icon(Icons.chevron_right_rounded, color: Colors.white),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (t['fleet'] == '3pl')
            _Panel(
              icon: Icons.handshake_outlined,
              title: 'Riding with ${t['partner'] ?? 'a delivery partner'}',
              body:
                  'You get Vestra orders when our own riders are busy. ${t['partner'] ?? 'Your partner'} pays you for '
                  'each delivery, so shifts and Vestra bonuses don\'t apply to you.',
            )
          else
            _Panel(
              icon: Icons.event_available_rounded,
              tone: shift != null ? c.ok : null,
              title: shift != null
                  ? 'On shift until ${clock(shift['ends_at'])}'
                  : next != null
                  ? 'Next shift: ${_day(next['starts_at'])}, ${_span(next)}'
                  : 'No shift booked',
              body: shift != null
                  ? 'Online ${_hours(shift['online_s'] as num)} so far. '
                        '${(shift['hourly_minimum'] as num) > 0 ? 'Minimum ${rupees(shift['hourly_minimum'] as num)} an hour if you stay online.' : ''}'
                  : '${t['open_shifts']} open shifts this week. On-shift riders get orders first.',
              action: 'Shifts',
              onAction: openShifts,
            ),
          for (final i in incentives) ...[const SizedBox(height: 10), _IncentiveTile(i: asJson(i))],
        ],
      );
    },
  );
}

class _Panel extends StatelessWidget {
  const _Panel({required this.icon, required this.title, required this.body, this.tone, this.action, this.onAction});
  final IconData icon;
  final String title;
  final String body;
  final Color? tone;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tone?.withValues(alpha: 0.10) ?? c.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Icon(icon, color: tone ?? c.muted),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: context.text.titleSmall),
                const SizedBox(height: 2),
                Text(body, style: context.text.bodySmall),
              ],
            ),
          ),
          if (action != null) TextButton(onPressed: onAction, child: Text(action!)),
        ],
      ),
    );
  }
}

class _IncentiveTile extends StatelessWidget {
  const _IncentiveTile({required this.i});
  final Json i;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final live = i['live'] == true;
    final target = i['target_orders'] as num?;
    final done = i['done'] as num;
    final amount = rupees(i['amount'] as num);
    final when = live
        ? 'until ${_day(i['ends_at']) == 'Today' ? clock(i['ends_at']) : '${_day(i['ends_at'])}, ${clock(i['ends_at'])}'}'
        : '${_day(i['starts_at'])}, ${clock(i['starts_at'])} to ${clock(i['ends_at'])}';
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.accent.withValues(alpha: live ? 0.10 : 0.05),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.local_fire_department_rounded, color: c.accent, size: 20),
              const SizedBox(width: 8),
              Expanded(child: Text(i['name'] as String, style: context.text.titleSmall)),
              if (live) StatusPill('Live', color: c.ok),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            target == null
                ? '+$amount on every delivery $when.${(i['earned'] as num) > 0 ? ' Earned ${rupees(i['earned'] as num)} so far.' : ''}'
                : '$amount when you finish $target deliveries, $when.',
            style: context.text.bodySmall,
          ),
          if (target != null) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(value: (done / target).clamp(0, 1).toDouble(), minHeight: 8),
            ),
            const SizedBox(height: 4),
            Text(
              done >= target ? 'Target reached. The bonus is paid when the window ends.' : '$done of $target done',
              style: mono(context, size: 12, color: done >= target ? c.ok : null),
            ),
          ],
        ],
      ),
    );
  }
}

// Shifts --------------------------------------------------------------------------------------------------------------

class ShiftsScreen extends StatelessWidget {
  const ShiftsScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Shifts')),
    body: Live<Json>(
      load: () async => asJson(await api('rider_shifts')),
      builder: (context, data, reload) {
        final upcoming = asList(data['upcoming']);
        final past = asList(data['past']);
        final c = context.colors;
        final byDay = <String, List<Json>>{};
        for (final s in upcoming) {
          byDay.putIfAbsent(_day(s['starts_at']), () => []).add(asJson(s));
        }
        Future<void> run(String fn, Json s) async {
          await attempt(context, () => api(fn, {'p_shift': s['id']}));
          await reload();
        }

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              'Book the hours you\'ll ride. On-shift riders get orders first, and if you stay online for the whole '
              'shift you\'re paid at least its hourly minimum.',
              style: context.text.bodySmall?.copyWith(color: c.muted),
            ),
            if (upcoming.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 40),
                child: MessagePanel(
                  icon: Icons.event_busy_rounded,
                  title: 'No shifts published yet',
                  body: 'Check back later today.',
                ),
              ),
            for (final e in byDay.entries) ...[
              const SizedBox(height: 18),
              SectionLabel(e.key),
              const SizedBox(height: 6),
              for (final s in e.value) _ShiftTile(s: s, run: run),
            ],
            if (past.isNotEmpty) ...[
              const SizedBox(height: 24),
              const SectionLabel('Your recent shifts'),
              for (final s in past)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('${_day(s['starts_at'])}, ${_span(s)}'),
                  subtitle: Text(
                    s['mine']['status'] == 'completed'
                        ? 'Online ${_hours(s['mine']['online_s'] as num)} · orders paid ${rupees(s['mine']['earned'] as num)}'
                        : 'Online ${_hours(s['mine']['online_s'] as num)}, under 80% of the shift, so no minimum',
                  ),
                  trailing: (s['mine']['topup'] as num? ?? 0) > 0
                      ? Text(
                          '+${rupees(s['mine']['topup'] as num)}',
                          style: mono(context, weight: FontWeight.w700, color: c.ok),
                        )
                      : StatusPill(
                          humanize(s['mine']['status'] as String),
                          color: s['mine']['status'] == 'completed' ? c.ok : c.warn,
                        ),
                ),
            ],
          ],
        );
      },
    ),
  );
}

class _ShiftTile extends StatelessWidget {
  const _ShiftTile({required this.s, required this.run});
  final Json s;
  final Future<void> Function(String fn, Json s) run;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final mine = s['mine'] == null ? null : asJson(s['mine'])['status'];
    final booked = mine == 'booked';
    final full = (s['booked'] as num) >= (s['slots'] as num);
    final cancelled = s['status'] == 'cancelled';
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
      decoration: BoxDecoration(
        color: booked ? c.ok.withValues(alpha: 0.10) : c.surface,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_span(s), style: context.text.titleSmall),
                Text(
                  cancelled
                      ? 'Cancelled by the store'
                      : '${s['hours']} h · ${(s['hourly_minimum'] as num) > 0 ? 'min ${rupees(s['hourly_minimum'] as num)}/h · ' : ''}'
                            '${s['booked']} of ${s['slots']} riders',
                  style: context.text.bodySmall?.copyWith(color: cancelled ? c.danger : null),
                ),
              ],
            ),
          ),
          if (cancelled)
            const SizedBox.shrink()
          else if (booked)
            OutlinedButton(onPressed: () => run('rider_cancel_shift', s), child: const Text('Cancel'))
          else
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(84, 40)),
              onPressed: full ? null : () => run('rider_book_shift', s),
              child: Text(full ? 'Full' : 'Book'),
            ),
        ],
      ),
    );
  }
}

// SOS -----------------------------------------------------------------------------------------------------------------

/// Always in the rider's top bar.
class SosButton extends StatelessWidget {
  const SosButton({super.key});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: context.colors.danger,
        foregroundColor: Colors.white,
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        textStyle: const TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1),
      ),
      child: const Text('SOS'),
      onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SosScreen())),
    ),
  );
}

const _sosKinds = <String, (String, IconData)>{
  'accident': ('Accident', Icons.car_crash_rounded),
  'vehicle': ('Bike broke down', Icons.two_wheeler_rounded),
  'harassment': ('Threat or harassment', Icons.front_hand_rounded),
  'other': ('Something else', Icons.help_outline_rounded),
};

class SosScreen extends StatefulWidget {
  const SosScreen({super.key});

  @override
  State<SosScreen> createState() => _SosScreenState();
}

class _SosScreenState extends State<SosScreen> {
  final _note = TextEditingController();
  bool _sending = false;

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _send(String kind, Future<void> Function() reload) async {
    setState(() => _sending = true);
    // Never hold up an alert for GPS: without a fix in 4 seconds, the server uses the last known location.
    final p = await riderPosition().timeout(const Duration(seconds: 4), onTimeout: () => null).catchError((_) => null);
    if (!mounted) return;
    await attempt(
      context,
      () => api('rider_sos', {
        'p_kind': kind,
        'p_lat': p?.$1,
        'p_lng': p?.$2,
        'p_note': _note.text.trim().isEmpty ? null : _note.text.trim(),
      }),
    );
    if (mounted) setState(() => _sending = false);
    await reload();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Safety')),
    body: Live<Json>(
      every: const Duration(seconds: 5),
      load: () async => asJson(await api('rider_today')),
      builder: (context, t, reload) {
        final c = context.colors;
        final sos = t['sos'] == null ? null : asJson(t['sos']);
        final call112 = OutlinedButton.icon(
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52), foregroundColor: c.danger),
          icon: const Icon(Icons.local_police_outlined),
          label: const Text('Call 112 (police, ambulance)'),
          onPressed: () => launchUrl(Uri.parse('tel:112')),
        );
        if (sos != null) {
          final acked = sos['acknowledged_at'] != null;
          return ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Icon(acked ? Icons.support_agent_rounded : Icons.sos_rounded, size: 64, color: c.danger),
              const SizedBox(height: 12),
              Text(
                acked ? 'Help is on the way' : 'Alert sent',
                textAlign: TextAlign.center,
                style: context.text.headlineSmall,
              ),
              const SizedBox(height: 6),
              Text(
                acked
                    ? 'Vestra ops have your alert and are calling you. Keep your phone with you.'
                    : 'Vestra ops and your store lead have your location. Someone will call you shortly.',
                textAlign: TextAlign.center,
                style: context.text.bodyMedium?.copyWith(color: c.muted),
              ),
              const SizedBox(height: 24),
              call112,
              const SizedBox(height: 10),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                onPressed: () => _send('sos', reload),
                child: const Text('Send my location again'),
              ),
              const SizedBox(height: 10),
              TextButton(
                onPressed: sos['rider_safe_at'] != null
                    ? null
                    : () async {
                        await attempt(context, () => api('rider_mark_safe'));
                        await reload();
                      },
                child: Text(sos['rider_safe_at'] != null ? 'You told us you\'re safe' : 'I\'m safe now'),
              ),
            ],
          );
        }
        return ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Text('Need help right now?', style: context.text.headlineSmall),
            const SizedBox(height: 4),
            Text(
              'Hold the red button. Vestra ops and your store lead get your location straight away.',
              style: context.text.bodyMedium?.copyWith(color: c.muted),
            ),
            const SizedBox(height: 20),
            Center(
              child: GestureDetector(
                onLongPress: _sending ? null : () => _send('sos', reload),
                child: Container(
                  width: 180,
                  height: 180,
                  decoration: BoxDecoration(
                    color: c.danger,
                    shape: BoxShape.circle,
                    boxShadow: [BoxShadow(color: c.danger.withValues(alpha: 0.35), blurRadius: 30, spreadRadius: 6)],
                  ),
                  alignment: Alignment.center,
                  child: _sending
                      ? const CircularProgressIndicator(color: Colors.white)
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text(
                              'SOS',
                              style: TextStyle(color: Colors.white, fontSize: 40, fontWeight: FontWeight.w800),
                            ),
                            Text('Hold to send', style: context.text.bodySmall?.copyWith(color: Colors.white)),
                          ],
                        ),
                ),
              ),
            ),
            const SizedBox(height: 24),
            const SectionLabel('Or tell us what happened'),
            const SizedBox(height: 8),
            for (final k in _sosKinds.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(50),
                    alignment: Alignment.centerLeft,
                  ),
                  icon: Icon(k.value.$2),
                  label: Text(k.value.$1),
                  onPressed: _sending ? null : () => _send(k.key, reload),
                ),
              ),
            const SizedBox(height: 4),
            TextField(
              controller: _note,
              maxLength: 300,
              decoration: const InputDecoration(hintText: 'Add a note (optional), e.g. where you are'),
            ),
            const SizedBox(height: 8),
            call112,
          ],
        );
      },
    ),
  );
}

/// Shift minimums and target bonuses, for the earnings screen.
class BonusList extends StatelessWidget {
  const BonusList({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
    load: () async => asJson(await api('rider_today')),
    builder: (context, t, _) {
      final bonuses = asList(t['bonuses']);
      if (bonuses.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 20),
          const SectionLabel('Bonuses and shift minimums'),
          for (final b in bonuses)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(b['note'] as String? ?? 'Bonus'),
              subtitle: Text(dayAndTime(b['at'])),
              trailing: Text(
                '+${rupees(b['amount'] as num)}',
                style: mono(context, weight: FontWeight.w700, color: context.colors.ok),
              ),
            ),
        ],
      );
    },
  );
}
