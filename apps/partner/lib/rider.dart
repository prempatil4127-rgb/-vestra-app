import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vestra_core/vestra_core.dart';

import 'kyc.dart';
import 'rider_flow.dart';
import 'rider_ops.dart';
import 'package:vestra_scan/vestra_scan.dart';

Future<Json> _jobs() async => asJson(await api('rider_jobs'));

const _lostSignal = 'This order went to another rider because your app lost signal. Keep Vestra open on trips.';

final _reassignedOrders = <String, bool>{}; // asked once per order that left this rider's list

/// Whether [orderId] was moved to another rider because this rider's app went quiet (a `delivery_reassigned` message).
Future<bool> _reassigned(String orderId) async => _reassignedOrders[orderId] ??= asList(await api('my_notifications'))
    .any((n) => n['kind'] == 'delivery_reassigned' && (asJson(n['data'] ?? {})['order_ids'] as List? ?? const []).contains(orderId));

/// The error to show when [orderId] is no longer this rider's: the lost-signal reason when that's why, else [e] itself.
Future<ApiException> _whyGone(ApiException e, String orderId) async {
  if (e.code != 'JOB_NOT_FOUND' && e.code != 'OFFER_EXPIRED') return e;
  try {
    return await _reassigned(orderId) ? ApiException(e.code, _lostSignal) : e;
  } catch (_) {
    return e; // offline: the plain reason is still true
  }
}

// Location -------------------------------------------------------------------

bool _devBackend = false;
bool get devBackend => _devBackend;
Json? _home;
final _pickedAt = <String, DateTime>{};

/// The rider's position. Uses GPS; on the test backend without GPS it fakes a ride from the store
/// to the customer so the whole flow can be tried on a laptop.
Future<(double, double)?> riderPosition([Json? job]) async {
  try {
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) permission = await Geolocator.requestPermission();
    if (permission == LocationPermission.whileInUse || permission == LocationPermission.always) {
      final p = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 6)));
      return (p.latitude, p.longitude);
    }
  } catch (_) {
    // Fall through to the test position below.
  }
  if (!_devBackend) return null;
  (double, double) at(Json j) => ((j['lat'] as num).toDouble(), (j['lng'] as num).toDouble());
  if (job == null) return _home == null ? null : at(_home!);
  final store = at(asJson(job['store']));
  final drop = at(asJson(job['drop']));
  if (job['delivery_status'] == 'picked_up') {
    final started = _pickedAt.putIfAbsent(job['order_id'] as String, DateTime.now);
    final t = (DateTime.now().difference(started).inSeconds / 40).clamp(0.0, 1.0);
    return (store.$1 + (drop.$1 - store.$1) * t, store.$2 + (drop.$2 - store.$2) * t);
  }
  return job['delivery_status'] == 'arrived' ? drop : store;
}

Future<void> openDirections(double lat, double lng) =>
    launchUrl(Uri.parse('https://www.google.com/maps/dir/?api=1&destination=$lat,$lng&travelmode=driving'),
        mode: LaunchMode.externalApplication);

// Home -----------------------------------------------------------------------

class RiderHome extends StatefulWidget {
  const RiderHome({super.key, required this.me});
  final Json me;

  @override
  State<RiderHome> createState() => _RiderHomeState();
}

class _RiderHomeState extends State<RiderHome> {
  Timer? _ping;
  bool _onJob = false; // the pace _ping runs at: holding an offer or a job
  Json? _latest;
  AppLifecycleListener? _life;
  bool _visible = true;
  bool _offline = false;

  @override
  void initState() {
    super.initState();
    _devBackend = asJson(widget.me['settings'] ?? {})['env'] == 'dev';
    _life = AppLifecycleListener(
      onHide: () {
        _visible = false;
        if (_latest != null) _alarms(_latest!);
      },
      onShow: () {
        _visible = true;
        if (_latest != null) _alarms(_latest!);
      },
    );
  }

  @override
  void dispose() {
    _ping?.cancel();
    _life?.dispose();
    siren(false);
    orderAlert(null);
    stayOnline(const {}); // signed out: stop the background service
    super.dispose();
  }

  // A new order rings until it's accepted, skipped or gone: in the app with the siren, in the background with a
  // ringing notification. A late order rings only in the app.
  void _alarms(Json jobs) {
    final offer = jobs['offer'] == null ? null : asJson(jobs['offer']);
    unawaited(siren(_visible && (offer != null || asList(jobs['active']).any(isLate))));
    unawaited(orderAlert(_visible ? null : offer));
  }

  Future<Json> _load() async {
    final Json jobs;
    try {
      // Slower than this counts as no connection: an offer shown now could already be gone.
      jobs = await _jobs().timeout(const Duration(seconds: 8));
    } catch (_) {
      if (mounted && !_offline) setState(() => _offline = true);
      unawaited(siren(false));
      unawaited(orderAlert(null));
      rethrow;
    }
    if (mounted && _offline) setState(() => _offline = false);
    _latest = jobs;
    _alarms(jobs);
    _pace(jobs);
    unawaited(stayOnline(jobs));
    return jobs;
  }

  /// Pings every 5 s while holding an offer or a job (the shopper's map, and the rescue after 2 silent minutes), and
  /// every 30 s while waiting online, to save battery: dispatch only needs a ping in the last 2 minutes, and offers
  /// arrive by live updates and the 4 s refresh, not by pings. A switch pings straight away.
  void _pace(Json jobs) {
    final onJob = jobs['offer'] != null || asList(jobs['active']).isNotEmpty;
    if (_ping != null && onJob == _onJob) return;
    _onJob = onJob;
    _ping?.cancel();
    _ping = Timer.periodic(Duration(seconds: onJob ? 5 : 30), (_) => _sendLocation());
    unawaited(_sendLocation());
  }

  Future<void> _sendLocation() async {
    final jobs = _latest;
    if (jobs?['online'] != true) return;
    final active = asList(jobs!['active']).firstOrNull;
    final p = await riderPosition(active);
    if (p == null) return;
    try {
      await api('rider_ping', {'p_lat': p.$1, 'p_lng': p.$2, 'p_battery': await _batteryLevel()});
    } catch (_) {
      // The next ping will try again.
    }
  }

  /// Phone battery 0-100, or null when the phone won't say (the server then treats it as unknown).
  static Future<int?> _batteryLevel() async {
    try {
      return await Battery().batteryLevel;
    } catch (_) {
      return null;
    }
  }

  Future<void> _setOnline(bool on) async {
    final p = await riderPosition();
    // The battery goes with it: too low and the server says why (BATTERY_LOW), which the switch shows.
    await api('rider_set_online', {'p_online': on, 'p_lat': p?.$1, 'p_lng': p?.$2, if (on) 'p_battery': await _batteryLevel()});
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Wordmark(size: 22, suffix: 'rider'),
          actions: [
            const SosButton(),
            const UpdatesButton(),
            IconButton(
              tooltip: 'Cash',
              icon: const Icon(Icons.payments_outlined),
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CashScreen())),
            ),
            IconButton(
              tooltip: 'Profile',
              icon: const Icon(Icons.person_outline_rounded),
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ProfileScreen())),
            ),
          ],
        ),
        body: Live<Json>(
          every: const Duration(seconds: 4),
          topics: const {'delivery_offer', 'delivery', 'order'},
          load: _load,
          builder: (context, jobs, reload) {
            _latest = jobs;
            _home = jobs['home'] == null ? null : asJson(jobs['home']);
            final c = context.colors;
            if (jobs['kyc_status'] != 'approved') return const KycScreen();
            final online = jobs['online'] == true;
            final active = asList(jobs['active']);
            final today = asJson(jobs['today']);
            final returning = jobs['returning'] == true;
            final cash = asJson(jobs['cash'] ?? {});
            final cashBlocked = cash['blocked'] == true;
            final skips = asJson(jobs['skips'] ?? {});
            final locked = active.isNotEmpty || jobs['offer'] != null;
            return RefreshIndicator(
              onRefresh: reload,
              child: ListView(padding: const EdgeInsets.all(16), children: [
                for (final job in active)
                  if (isLate(job)) LateBanner(job: job),
                if (_offline) ...[const NoSignal(), const SizedBox(height: 12)],
                if (jobs['battery_locked'] == true) ...[
                  _BatteryLock(charge: jobs['online_battery'] as num? ?? 20, midTrip: active.isNotEmpty),
                  const SizedBox(height: 12),
                ],
                if (jobs['offer'] != null && !_offline)
                  _OfferCard(
                    key: ValueKey(asJson(jobs['offer'])['order_id']),
                    offer: asJson(jobs['offer']),
                    skips: skips,
                    reload: reload,
                    addToTrip: active.isNotEmpty,
                  ),
                if (active.length > 1)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text('Your trip: ${active.length} drops. Pick up every bag before you leave.',
                        style: context.text.titleSmall),
                  ),
                for (final (n, job) in active.indexed)
                  Card(
                    margin: const EdgeInsets.only(bottom: 10),
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                      leading: active.length > 1
                          ? CircleAvatar(child: Text('${n + 1}', style: mono(context, weight: FontWeight.w800)))
                          : null,
                      title: Text(active.length > 1 ? 'Drop ${n + 1} · ${job['order_no']}' : job['order_no'] as String,
                          style: mono(context, size: 16, weight: FontWeight.w700)),
                      subtitle: Text(job['together_with'] == null
                          ? _jobLine(job)
                          : '${_jobLine(job)}\nSame customer and address as ${job['together_with']}: pick up both bags.'),
                      trailing: FilledButton(
                        style: FilledButton.styleFrom(minimumSize: const Size(90, 44)),
                        onPressed: () => _open(context, job['order_id'] as String, reload),
                        child: const Text('Open'),
                      ),
                    ),
                  ),
                GlowCard(
                  hue: !online ? c.muted : returning ? c.drone : c.ok,
                  builder: (context) => Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(online ? 'You\'re online' : 'You\'re offline',
                            style: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
                        const SizedBox(height: 2),
                        Text(
                          active.length > 1
                              ? 'Locked to your ${active.length} drops until they\'re delivered.'
                              : active.isNotEmpty
                                  ? 'Locked to ${active.first['order_no']} until it\'s delivered.'
                                  : jobs['offer'] != null
                                      ? 'Answer the new order first.'
                                      : cashBlocked
                                          ? 'Deposit your cash to get new orders.'
                                          : returning
                                              ? 'Head back to ${_home?['name'] ?? 'your store'} for your next order.'
                                              : online
                                                  ? 'Orders near ${_home?['name'] ?? 'your store'} come to you.'
                                                  : 'Go online to get orders.',
                          style: context.text.bodySmall,
                        ),
                      ]),
                    ),
                    if (locked)
                      Tooltip(
                        message: 'You can go offline once this order is delivered',
                        child: Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(shape: BoxShape.circle, color: Colors.white.withValues(alpha: 0.18)),
                          child: const Icon(Icons.lock_rounded),
                        ),
                      )
                    else
                      Transform.scale(
                        scale: 1.2,
                        child: Switch(
                          value: online,
                          onChanged: (v) async {
                            await attempt(context, () => _setOnline(v));
                            await reload();
                          },
                        ),
                      ),
                  ]),
                ),
                if (skips['over'] == true) ...[const SizedBox(height: 12), SkipLimitCard(skips: skips)],
                if (cashBlocked) ...[
                  const SizedBox(height: 12),
                  CashLimitCard(cash: cash, reload: reload),
                ],
                if (returning && _home != null) ...[
                  const SizedBox(height: 12),
                  BackToStore(home: _home!, maxM: jobs['back_at_store_m'] as num? ?? 200, reload: reload),
                ],
                const SizedBox(height: 12),
                RiderTodayCard(today: today, rating: riderRating(jobs['rating'])),
                const BusyMapCard(key: ValueKey('busy-map')), // keyed: keeps its map while cards above it come and go
                if (online && !returning && !cashBlocked && jobs['offer'] == null && active.isEmpty)
                  const Padding(
                    padding: EdgeInsets.only(top: 40),
                    child: MessagePanel(
                      icon: Icons.two_wheeler_rounded,
                      title: 'Waiting for orders',
                      body: 'Stay near the store. A new order shows here with a sound.',
                    ),
                  ),
              ]),
            );
          },
        ),
      );

  static String _jobLine(Json job) => switch ((job['delivery_status'], job['status'])) {
        ('assigned', 'packed') => 'Packed and ready at the counter',
        ('assigned', _) when job['mode'] == 'drone' => 'Drone delivery: meet it at the pad',
        ('assigned', _) => 'Store is packing it',
        ('picked_up', _) => 'On the way to ${asJson(job['drop'])['society'] ?? 'the customer'}',
        ('arrived', _) => 'At the customer\'s door',
        _ => humanize(job['status'] as String),
      };

  Future<void> _open(BuildContext context, String orderId, Future<void> Function() reload) async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => JobScreen(orderId: orderId)));
    await reload();
  }
}

class _OfferCard extends StatefulWidget {
  const _OfferCard({super.key, required this.offer, required this.skips, required this.reload, this.addToTrip = false});
  final Json offer;
  final Json skips;
  final Future<void> Function() reload;

  /// Offered while the rider already has an order: it joins the same trip.
  final bool addToTrip;

  @override
  State<_OfferCard> createState() => _OfferCardState();
}

class _OfferCardState extends State<_OfferCard> {
  late int _left = (widget.offer['expires_in'] as num).toInt();
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    SystemSound.play(SystemSoundType.alert);
    HapticFeedback.heavyImpact();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_left <= 0) return;
      setState(() => _left--);
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final o = widget.offer;
    final pay = asJson(o['pay']);
    final drone = o['mode'] == 'drone';
    return GlowCard(
      hue: drone ? c.drone : c.accent,
      margin: const EdgeInsets.only(bottom: 14),
      builder: (context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const Icon(Icons.notifications_active_rounded),
          const SizedBox(width: 8),
          Text(widget.addToTrip ? 'Add to your trip' : 'New order', style: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
          const Spacer(),
          Text('${_left}s',
              style: mono(context, size: 20, weight: FontWeight.w800, color: _left <= 5 ? const Color(0xFFFFD1D1) : Colors.white)),
        ]),
        const SizedBox(height: 8),
        LinearProgressIndicator(
          value: (_left / 20).clamp(0, 1),
          minHeight: 5,
          color: Colors.white,
          backgroundColor: Colors.white24,
          borderRadius: BorderRadius.circular(4),
        ),
        const SizedBox(height: 12),
        _Line(icon: drone ? Icons.flight_land_rounded : Icons.storefront_rounded, text: 'Pick up: ${o['pickup']}'),
        _Line(icon: Icons.home_outlined, text: 'Drop: ${o['drop']} · ${pay['km']} km'),
        _Line(icon: Icons.shopping_bag_outlined, text: '${o['items']} item${o['items'] == 1 ? '' : 's'}${o['try_at_door'] == true ? ' · try at the door' : ''}'),
        _Line(icon: Icons.currency_rupee_rounded, text: 'You earn ${rupees((pay['base'] as num) + (pay['distance'] as num))}'),
        const SizedBox(height: 4),
        Text(
            widget.addToTrip
                ? 'Same store, drop near your other order. Take both bags in one trip.'
                : 'Once you accept, you stay online until it\'s delivered.',
            style: context.text.bodySmall),
        if (widget.skips['limit'] != null)
          Text('Skips today: ${widget.skips['today']} of ${widget.skips['limit']} free', style: context.text.bodySmall),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(
            child: BusyButton(
              outlined: true,
              onPressed: () async {
                final s = widget.skips;
                final next = ((s['today'] as num?) ?? 0) + 1;
                final fee = (s['fee'] as num?) ?? 0;
                if (s['limit'] != null &&
                    next > (s['limit'] as num) &&
                    !await confirm(
                      this.context, // not the glow card's: its white text would make the dialog unreadable
                      'Skip this order?',
                      'This is skip $next today and only ${s['limit']} are free. You lose today\'s bonuses'
                          '${fee > 0 ? ' and ${rupees(fee)} comes off your earnings' : ''}. It resets at midnight.',
                      yes: 'Skip anyway',
                      no: 'Keep the order',
                    )) {
                  return;
                }
                await api('rider_decline', {'p_order': o['order_id']});
                await widget.reload();
              },
              child: const Text('Skip'),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            flex: 2,
            child: BusyButton(
              onPressed: _left <= 0
                  ? null
                  : () async {
                      try {
                        await api('rider_accept', {'p_order': o['order_id']});
                      } on ApiException catch (e) {
                        if (e.code != 'BATCH_FULL' && e.code != 'OFFER_EXPIRED') rethrow;
                        final why = await _whyGone(e, o['order_id'] as String);
                        if (mounted) showError(this.context, why); // before the refresh, which may take this card away
                        await widget.reload();
                        return;
                      }
                      await widget.reload();
                      // A trip with more than one drop stays on this list, where every drop shows.
                      if (context.mounted && !widget.addToTrip) {
                        await Navigator.push(context, MaterialPageRoute(builder: (_) => JobScreen(orderId: o['order_id'] as String)));
                        await widget.reload();
                      }
                    },
              child: const Text('Accept'),
            ),
          ),
        ]),
      ]),
    );
  }
}

/// The phone's battery ran low: the rider is offline (or will be after this trip) until it's charged.
class _BatteryLock extends StatelessWidget {
  const _BatteryLock({required this.charge, required this.midTrip});
  final num charge;
  final bool midTrip;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: c.warn.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(16)),
      child: Row(children: [
        Icon(Icons.battery_alert_rounded, color: c.warn, size: 30),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Battery low: charge to $charge% to go online', style: context.text.titleSmall),
            Text(
              midTrip
                  ? "Finish this trip, then you'll go offline until you charge to $charge%."
                  : 'No new orders until then. Plug in your phone.',
              style: context.text.bodySmall,
            ),
          ]),
        ),
      ]),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(children: [
          Icon(icon, size: 18, color: IconTheme.of(context).color?.withValues(alpha: 0.8)),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: context.text.bodyMedium)),
        ]),
      );
}

// Job ------------------------------------------------------------------------

/// One delivery, step by step: store -> bag scan -> customer -> try-on -> payment -> delivery code.
class JobScreen extends StatelessWidget {
  const JobScreen({super.key, required this.orderId});
  final String orderId;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Delivery')),
        body: Live<Json>(
          every: const Duration(seconds: 3),
          topics: const {'delivery_offer', 'delivery', 'order'},
          load: () async {
            final jobs = await _jobs();
            // Gone from the list: delivered, or moved to another rider while this app was quiet.
            final gone = !asList(jobs['active']).any((j) => j['order_id'] == orderId);
            return {...jobs, 'reassigned': gone && await _reassigned(orderId)};
          },
          builder: (context, jobs, reload) {
            final job = asList(jobs['active']).where((j) => j['order_id'] == orderId).firstOrNull;
            if (job == null && jobs['reassigned'] == true) {
              return MessagePanel(
                icon: Icons.signal_cellular_connected_no_internet_4_bar_rounded,
                title: 'Order moved',
                body: _lostSignal,
                action: 'Back to home',
                onAction: () => Navigator.pop(context),
              );
            }
            if (job == null) {
              return MessagePanel(
                icon: Icons.check_circle_outline_rounded,
                title: 'Delivery complete',
                body: 'Nice work. Head back to the store for your next order.',
                action: 'Back to home',
                onAction: () => Navigator.pop(context),
              );
            }
            return ListView(padding: const EdgeInsets.all(16), children: [
              if (isLate(job)) LateBanner(job: job),
              GlowCard(
                hue: job['mode'] == 'drone' ? context.colors.drone : context.colors.accent,
                builder: (context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    Text(job['order_no'] as String, style: mono(context, size: 20, weight: FontWeight.w800, color: Colors.white)),
                    const SizedBox(width: 10),
                    if (job['mode'] == 'drone') const StatusPill('Drone', color: Colors.white),
                    if (job['try_at_door'] == true) const StatusPill('Try at the door', color: Colors.white),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Call the customer (masked number)',
                      color: Colors.white,
                      style: IconButton.styleFrom(side: const BorderSide(color: Colors.white54)),
                      icon: const Icon(Icons.call_outlined),
                      onPressed: () async {
                        final message = await attempt(context, () => connectCall(orderId));
                        if (message != null && context.mounted) showNote(context, message);
                      },
                    ),
                  ]),
                  if (job['mode'] != 'drone') ...[const SizedBox(height: 14), _Progress(at: _stepOf(job))],
                  if (job['collect'] != null) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(12)),
                      child: Row(children: [
                        const Icon(Icons.swap_horiz_rounded, color: Colors.white),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text('Exchange: take back the old piece, ${job['collect']}. Bring it to the store.',
                              style: context.text.bodyMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w700)),
                        ),
                      ]),
                    ),
                  ],
                ]),
              ),
              const SizedBox(height: 14),
              _JobStep(job: job, reload: reload),
              const SizedBox(height: 20),
              const SectionLabel('In the bag'),
              const SizedBox(height: 6),
              for (final i in asList(job['items']))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(children: [
                    SizedBox(width: 40, height: 48, child: ProductSwatch(hex: i['colour_hex'] as String?, category: i['category'] as String?, radius: 8)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                          '${i['title']}\n${i['size'] == 'Free' ? i['colour'] : 'Size ${i['size']} · ${i['colour']}'} · Qty ${i['qty']}'
                          '${(i['returned_qty'] as num) > 0 ? ' · ${i['returned_qty']} handed back, bring to the store' : ''}',
                          style: context.text.bodyMedium),
                    ),
                  ]),
                ),
            ]);
          },
        ),
      );
}

int _stepOf(Json job) => switch ((job['delivery_status'], job['status'])) {
      ('assigned', 'packed') => 1,
      ('assigned', _) => 0,
      ('picked_up', _) => 2,
      _ => 3,
    };

/// Store → bag → customer → hand over, lit up to the current step.
class _Progress extends StatelessWidget {
  const _Progress({required this.at});
  final int at;
  static const _steps = ['Store', 'Bag', 'Customer', 'Hand over'];

  @override
  Widget build(BuildContext context) => Row(children: [
        for (var i = 0; i < _steps.length; i++)
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(right: i == _steps.length - 1 ? 0 : 6),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 400),
                  height: 5,
                  decoration: BoxDecoration(
                    color: i <= at ? Colors.white : Colors.white24,
                    borderRadius: BorderRadius.circular(3),
                    boxShadow: i == at ? const [BoxShadow(color: Colors.white54, blurRadius: 8)] : null,
                  ),
                ),
                const SizedBox(height: 6),
                Text(_steps[i],
                    style: context.text.labelSmall?.copyWith(
                        color: Colors.white.withValues(alpha: i == at ? 1 : 0.6), fontWeight: i == at ? FontWeight.w800 : null)),
              ]),
            ),
          ),
      ]);
}

class _JobStep extends StatelessWidget {
  const _JobStep({required this.job, required this.reload});
  final Json job;
  final Future<void> Function() reload;

  Future<void> _call(String fn, [Json? extra]) async {
    try {
      await api(fn, {'p_order': job['order_id'], ...?extra});
    } on ApiException catch (e) {
      // Already moved on (the app marks "arrived" by itself near the door): just show where it is now.
      if (e.code == 'BAD_STATUS' && fn == 'rider_arrived') return reload();
      final why = await _whyGone(e, job['order_id'] as String);
      if (why.code == 'JOB_NOT_FOUND') await reload(); // no longer ours: the screen says why
      throw why;
    }
    await reload();
  }

  @override
  Widget build(BuildContext context) {
    final status = job['status'] as String;
    final ds = job['delivery_status'] as String;
    final drone = job['mode'] == 'drone';
    final store = asJson(job['store']);
    final drop = asJson(job['drop']);

    if (job['final_total'] != null) return _Handover(job: job, reload: reload);

    if (drone) {
      return switch (status) {
        'arrived' => _StepCard(
            title: 'The drone has landed',
            body: 'Collect the bag from the ${drop['pad_society']} pad and take it to the customer.',
            action: BusyButton(onPressed: () => _call('rider_finalize', {'p_returned': []}), child: const Text('I have the bag')),
          ),
        'out_for_delivery' => _StepCard(title: 'Drone in the air', body: 'Wait at the ${drop['pad_society']} pad. This updates when it lands.'),
        _ => _StepCard(title: 'Head to the drone pad', body: '${drop['pad_society']}. The store is packing the order.'),
      };
    }

    if (ds == 'assigned' && status != 'packed') {
      return _withMap(_RouteMap(job: job, to: store, label: '${store['name']}', icon: Icons.storefront_rounded), _StepCard(
        title: 'Go to ${store['name']}',
        body: '${store['address']}\nThe team is packing it now.',
        action: BusyButton(
          outlined: true,
          onPressed: () => openDirections((store['lat'] as num).toDouble(), (store['lng'] as num).toDouble()),
          child: const Text('Directions'),
        ),
      ));
    }
    if (ds == 'assigned') {
      return _StepCard(
        title: 'Scan the bag',
        body: 'Scan the QR code on the bag label to confirm it\'s ${job['order_no']}.',
        action: ScanField(
          hint: 'Scan the bag label',
          onScan: (code) => attempt(context, () => _call('rider_pickup', {'p_code': code})),
        ),
      );
    }
    if (ds == 'picked_up') {
      final address = [
        drop['flat'],
        if (drop['tower'] != null) 'Tower ${drop['tower']}',
        if (drop['floor'] != null) 'Floor ${drop['floor']}',
        drop['society'],
        drop['landmark'],
      ].whereType<String>().where((s) => s.isNotEmpty).join(', ');
      final customer = asJson(job['customer']);
      // In a gated society: its rules, and the way goes to its main gate until the rider has reached a gate.
      final soc = job['society_info'] == null ? null : asJson(job['society_info']);
      final gate = job['main_gate'] == null || job['gate_at'] != null ? null : asJson(job['main_gate']);
      final to = gate ?? drop;
      return _withMap(
          _RouteMap(
              job: job,
              to: to,
              label: gate == null ? '${customer['name']}' : '${gate['name'] ?? 'Main gate'}',
              icon: gate == null ? Icons.home_rounded : Icons.door_front_door_rounded), _StepCard(
        title: 'Deliver to ${customer['name']}',
        body: '$address\nPhone ending ${customer['phone_last4']} · calls go through a masked number.',
        action: Column(children: [
          if (soc != null) ...[
            _SocietyRules(society: soc),
            const SizedBox(height: 12),
          ],
          BusyButton(
            outlined: true,
            onPressed: () => openDirections((to['lat'] as num).toDouble(), (to['lng'] as num).toDouble()),
            child: Text(gate == null ? 'Directions' : 'Directions to ${gate['name'] ?? 'the main gate'}'),
          ),
          const SizedBox(height: 10),
          BusyButton(
            onPressed: () async {
              final p = await riderPosition({...job, 'delivery_status': 'arrived'});
              await _call('rider_arrived', {'p_lat': p?.$1, 'p_lng': p?.$2});
            },
            child: const Text('I\'ve arrived'),
          ),
        ]),
      ));
    }
    if (status == 'arrived' && job['try_at_door'] == true) {
      return _StepCard(
        title: 'Hand over the bag for try-on',
        body: 'The customer has up to ${job['tryon_minutes'] ?? 10} minutes. Wait at the door.',
        action: BusyButton(onPressed: () => _call('rider_start_tryon'), child: const Text('Start try-on')),
      );
    }
    if (status == 'trying_on') return _TryOn(job: job, reload: reload);
    return _StepCard(
      title: 'You\'re at the door',
      body: 'Hand over the bag, then settle the bill.',
      action: BusyButton(onPressed: () => _call('rider_finalize', {'p_returned': []}), child: const Text('Continue')),
    );
  }
}

/// How to get into a gated society, before the rider arrives: its name and rule, and the note ops left.
class _SocietyRules extends StatelessWidget {
  const _SocietyRules({required this.society});
  final Json society;

  static const _rules = {'riders_inside': 'Riders go inside', 'meet_at_gate': 'Meet at the gate', 'security_call': 'Security calls'};

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final note = society['rules_note'] as String?;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: c.tint, borderRadius: BorderRadius.circular(14)),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.apartment_rounded, color: c.accent),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${society['name']} · ${_rules[society['rules']] ?? 'Riders go inside'}',
                style: context.text.titleSmall?.copyWith(fontWeight: FontWeight.w800)),
            if (note != null && note.isNotEmpty) Text(note, style: context.text.bodyMedium),
          ]),
        ),
      ]),
    );
  }
}

Widget _withMap(Widget map, Widget step) => Column(mainAxisSize: MainAxisSize.min, children: [map, const SizedBox(height: 12), step]);

/// The way to the next stop: the rider's dot, the stop's pin and a line between them. The dot moves every few seconds.
class _RouteMap extends StatefulWidget {
  const _RouteMap({required this.job, required this.to, required this.label, required this.icon});
  final Json job;
  final Json to;
  final String label;
  final IconData icon;

  @override
  State<_RouteMap> createState() => _RouteMapState();
}

class _RouteMapState extends State<_RouteMap> {
  LatLng? _me;
  Timer? _tick;
  final _roads = RoadPlanner(); // the way by road to the stop, with its time and distance

  LatLng get _stop => LatLng((widget.to['lat'] as num).toDouble(), (widget.to['lng'] as num).toDouble());

  @override
  void initState() {
    super.initState();
    _roads.addListener(_changed);
    _locate();
    _tick = Timer.periodic(const Duration(seconds: 8), (_) => _locate());
  }

  @override
  void dispose() {
    _tick?.cancel();
    _roads.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _locate() async {
    final p = await riderPosition(widget.job);
    if (!mounted || p == null) return;
    setState(() => _me = LatLng(p.$1, p.$2));
    _roads.plan([_me!, _stop]);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final stop = _stop;
    final me = _me;
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: SizedBox(
        height: 220,
        // 3D on phones, flat on the web.
        child: VestraMap(
          app: 'in.vestra.partner',
          pins: [
            MapPin(stop, icon: widget.icon, color: c.accent, label: widget.label),
            if (me != null) MapPin(me, color: c.accent, label: 'You', vehicle: true),
          ],
          route: [?me, stop],
          road: _roads.route,
          routeColor: c.accent.withValues(alpha: 0.8),
          routeWidth: 4,
        ),
      ),
    );
  }
}

class _StepCard extends StatelessWidget {
  const _StepCard({required this.title, required this.body, this.action});
  final String title;
  final String body;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: context.colors.surface,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: context.colors.accent.withValues(alpha: 0.22)),
          boxShadow: [BoxShadow(color: context.colors.accent.withValues(alpha: 0.12), blurRadius: 28, offset: const Offset(0, 10))],
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(title, style: context.text.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
          const SizedBox(height: 6),
          Text(body, style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
          if (action != null) ...[const SizedBox(height: 16), action!],
        ]),
      );
}

class _TryOn extends StatefulWidget {
  const _TryOn({required this.job, required this.reload});
  final Json job;
  final Future<void> Function() reload;

  @override
  State<_TryOn> createState() => _TryOnState();
}

class _TryOnState extends State<_TryOn> {
  final Map<String, int> _returned = {};
  final _opened = DateTime.now();
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // The end comes from the server, so reopening the app doesn't restart the clock.
    final ends = parseTime(widget.job['tryon_ends_at']) ??
        _opened.add(Duration(minutes: (widget.job['tryon_minutes'] as num? ?? 10).toInt()));
    final left = ends.difference(DateTime.now());
    final items = asList(widget.job['items']);
    final kept = items.fold<num>(0, (s, i) => s + (i['unit_price'] as num) * ((i['qty'] as num) - (_returned[i['id']] ?? 0)));
    return _StepCard(
      title: 'Try-on in progress',
      body: left.isNegative
          ? 'Time\'s up. Politely ask the customer to decide.'
          : '${left.inMinutes}:${(left.inSeconds % 60).toString().padLeft(2, '0')} left. Mark anything they hand back.',
      action: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // The customer marked on their own phone what goes back; the rider checks the pieces, then confirms.
        if (widget.job['door_choice'] case final List choice) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: c.accent.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(12)),
            child: Row(children: [
              Icon(Icons.phone_android_rounded, color: c.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  choice.isEmpty
                      ? 'The customer is keeping everything.'
                      : 'The customer is sending back ${choice.fold<num>(0, (n, r) => n + (r['qty'] as num))} piece(s).',
                  style: context.text.bodyMedium,
                ),
              ),
              TextButton(
                onPressed: () => setState(() => _returned
                  ..clear()
                  ..addAll({for (final r in choice) r['order_item_id'] as String: (r['qty'] as num).toInt()})),
                child: const Text('Use it'),
              ),
            ]),
          ),
          const SizedBox(height: 8),
        ],
        for (final i in items)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(children: [
              Expanded(
                child: Text('${i['title']} · ${i['size'] == 'Free' ? i['colour'] : i['size']}', style: context.text.bodyMedium),
              ),
              if (i['no_returns'] == true)
                Text('No returns', style: context.text.bodySmall?.copyWith(color: c.muted))
              else ...[
                Text('Returned', style: context.text.bodySmall),
                IconButton(
                  tooltip: 'One less returned',
                  icon: const Icon(Icons.remove_circle_outline_rounded),
                  onPressed: (_returned[i['id']] ?? 0) == 0 ? null : () => setState(() => _returned[i['id'] as String] = _returned[i['id']]! - 1),
                ),
                Text('${_returned[i['id']] ?? 0}', style: mono(context, weight: FontWeight.w700, color: (_returned[i['id']] ?? 0) > 0 ? c.warn : c.ink)),
                IconButton(
                  tooltip: 'One more returned',
                  icon: const Icon(Icons.add_circle_outline_rounded),
                  onPressed: (_returned[i['id']] ?? 0) >= (i['qty'] as num) ? null : () => setState(() => _returned[i['id'] as String] = (_returned[i['id']] ?? 0) + 1),
                ),
              ],
            ]),
          ),
        const Divider(height: 20),
        Text('Customer keeps items worth ${rupees(kept)}', style: context.text.titleSmall),
        const SizedBox(height: 12),
        BusyButton(
          onPressed: () async {
            await api('rider_finalize', {
              'p_order': widget.job['order_id'],
              'p_returned': [for (final e in _returned.entries) if (e.value > 0) {'order_item_id': e.key, 'qty': e.value}],
            });
            await widget.reload();
          },
          child: const Text('Settle the bill'),
        ),
      ]),
    );
  }
}

class _Handover extends StatefulWidget {
  const _Handover({required this.job, required this.reload});
  final Json job;
  final Future<void> Function() reload;

  @override
  State<_Handover> createState() => _HandoverState();
}

class _HandoverState extends State<_Handover> {
  final _otp = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _otp.dispose();
    super.dispose();
  }

  Future<void> _complete() async {
    if (_otp.text.length != 4) {
      setState(() => _error = 'Enter the 4-digit code from the customer.');
      return;
    }
    final r = asJson(await api('rider_complete', {'p_order': widget.job['order_id'], 'p_otp': _otp.text}));
    if (r['ok'] == true) {
      if (!mounted) return;
      final nav = Navigator.of(context); // this card goes away when the screen next refreshes
      await showEarned(context, widget.job);
      nav.pop();
      return;
    }
    _otp.clear();
    setState(() => _error = 'Wrong code. ${r['attempts_left']} tries left.');
  }

  @override
  Widget build(BuildContext context) {
    final j = widget.job;
    final due = (j['amount_due'] as num?) ?? 0;
    final paid = j['door_payment'] == 'captured';
    if (j['payment_method'] == 'pay_at_door' && due > 0 && !paid) {
      return _StepCard(
        title: 'Collect ${rupees(due)}',
        body: 'UPI: ask the customer to scan the QR code. This screen moves on by itself when the payment lands. '
            'Cash: count it, then tap "Paid in cash".',
        action: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _devBackend
              ? BusyButton(
                  onPressed: () async {
                    await api('dev_pay_door', {'p_order': j['order_id']});
                    await widget.reload();
                  },
                  child: const Text('Simulate UPI payment (test)'),
                )
              : BusyButton(onPressed: () => _showQr(context), child: const Text('Show UPI QR code')),
          const SizedBox(height: 10),
          BusyButton(
            outlined: true,
            onPressed: () async {
              if (!await confirm(context, 'Paid in cash?', 'Only tap Yes once you have ${rupees(due)} in your hand. '
                  'It adds to the cash you hold until you deposit it.', yes: 'Yes, I have it')) {
                return;
              }
              await api('rider_take_cash', {'p_order': j['order_id']});
              await widget.reload();
            },
            child: Text('Paid in cash · ${rupees(due)}'),
          ),
        ]),
      );
    }
    final refund = j['payment_method'] == 'online' ? (j['total'] as num) - (j['final_total'] as num) : 0;
    return _StepCard(
      title: 'Get the delivery code',
      body: [
        if (paid) 'Payment received.',
        if (refund > 0) '${rupees(refund)} for returned items goes back to the customer automatically.',
        'Ask for the 4-digit code shown in their app.',
      ].join(' '),
      action: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        TextField(
          key: const Key('otp'),
          controller: _otp,
          keyboardType: TextInputType.number,
          textAlign: TextAlign.center,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
          style: mono(context, size: 28, weight: FontWeight.w700).copyWith(letterSpacing: 14),
          decoration: InputDecoration(hintText: '••••', errorText: _error),
          onSubmitted: (_) => attempt(context, _complete),
        ),
        const SizedBox(height: 12),
        BusyButton(onPressed: _complete, child: const Text('Complete delivery')),
      ]),
    );
  }

  Future<void> _showQr(BuildContext context) async {
    final r = await Supabase.instance.client.functions.invoke('razorpay-qr', body: {'order_id': widget.job['order_id']});
    final data = asJson(r.data);
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Pay ${rupees(data['amount'] as num)}'),
        content: Image.network(data['image_url'] as String, width: 260, height: 260),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
      ),
    );
  }
}

// Earnings -------------------------------------------------------------------

class EarningsScreen extends StatelessWidget {
  const EarningsScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Earnings')),
        body: Live<Json>(
          load: () async => {...asJson(await api('rider_earnings_summary')), 'tickets': asJson(await api('my_charges'))},
          builder: (context, e, reload) => ListView(padding: const EdgeInsets.all(16), children: [
            Row(children: [
              Expanded(child: StatTile('Today', rupees(e['today'] as num))),
              const SizedBox(width: 12),
              Expanded(child: StatTile('Last 7 days', rupees(e['week'] as num))),
            ]),
            const SizedBox(height: 12),
            StatTile('Next weekly payout', rupees(e['unpaid'] as num)),
            const BonusList(),
            const SizedBox(height: 20),
            const SectionLabel('Recent deliveries'),
            for (final r in asList(e['recent']))
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(r['order_no'] as String, style: mono(context)),
                subtitle: Text(dayAndTime(r['at'])),
                trailing: Text(rupees(r['amount'] as num), style: mono(context, weight: FontWeight.w700)),
              ),
            if (asList(asJson(e['tickets'])['tickets']).isNotEmpty) ...[
              const SizedBox(height: 20),
              const SectionLabel('Tickets about you'),
              const SizedBox(height: 8),
              MyTicketsList(data: asJson(e['tickets']), onChanged: reload),
            ],
            // Ticket deductions are penalties too; they're listed above with their tickets, not here.
            if (asList(e['fees']).any((f) => !isTicketEarning(f['note']))) ...[
              const SizedBox(height: 20),
              const SectionLabel('Skip fees'),
              for (final f in asList(e['fees']).where((f) => !isTicketEarning(f['note'])))
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(f['note'] as String? ?? 'Skip fee'),
                  subtitle: Text(dayAndTime(f['at'])),
                  trailing: Text('−${rupees(f['amount'] as num)}',
                      style: mono(context, weight: FontWeight.w700, color: context.colors.danger)),
                ),
            ],
          ]),
        ),
      );
}
