import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart' hide NotificationVisibility;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:vestra_core/vestra_core.dart';

import 'rider.dart';

// Delivery-flow pieces: the glowing card, the late siren, the earnings popup and the back-to-store slider.

/// A rounded card on the glowing Vestra backdrop. Text, icons and buttons inside turn light to read on it.
class GlowCard extends StatelessWidget {
  const GlowCard({super.key, required this.hue, required this.builder, this.margin = EdgeInsets.zero});
  final Color hue;
  final WidgetBuilder builder; // built under the card's light-text theme, so context.text reads white
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: margin,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: GlowBackdrop(
          palette: glowPalette(hue),
          child: Theme(
            data: theme.copyWith(
              textTheme: theme.textTheme.apply(bodyColor: Colors.white, displayColor: Colors.white),
              iconTheme: const IconThemeData(color: Colors.white),
              filledButtonTheme: FilledButtonThemeData(
                style: FilledButton.styleFrom(backgroundColor: Colors.white, foregroundColor: Color.lerp(hue, Colors.black, 0.25)),
              ),
              outlinedButtonTheme: OutlinedButtonThemeData(
                style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white54)),
              ),
            ),
            child: Padding(padding: const EdgeInsets.all(18), child: Builder(builder: builder)),
          ),
        ),
      ),
    );
  }
}

// Siren ------------------------------------------------------------------------

final _siren = AudioPlayer();
bool _sirenOn = false;

/// Past the time promised to the customer.
bool isLate(Json job) {
  final eta = DateTime.tryParse('${job['eta_at']}');
  return eta != null && DateTime.now().isAfter(eta);
}

/// Loops the siren while [on], stops it otherwise. Plays as an alarm, so it rings even with media volume down.
Future<void> siren(bool on) async {
  if (on == _sirenOn) return;
  _sirenOn = on;
  try {
    if (on) {
      await _siren.setAudioContext(AudioContext(
        android: const AudioContextAndroid(
          usageType: AndroidUsageType.alarm,
          contentType: AndroidContentType.sonification,
          audioFocus: AndroidAudioFocus.gainTransientMayDuck,
          stayAwake: true,
        ),
      ));
      await _siren.setReleaseMode(ReleaseMode.loop);
      await _siren.play(AssetSource('siren.wav'));
    } else {
      await _siren.stop();
    }
  } catch (_) {
    _sirenOn = false; // e.g. the browser blocked sound before a tap; the next refresh tries again
  }
}

// Staying online in the background ---------------------------------------------

final _android = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
String? _shown; // the online notification's text while the service runs
const _icon = NotificationIcon(metaDataName: 'in.vestra.vestra_partner.NOTIFICATION_ICON'); // drawable/ic_stat_vestra
bool _askedNotifications = false;

@pragma('vm:entry-point')
void _startKeepAlive() => FlutterForegroundTask.setTaskHandler(_KeepAlive());

/// Does no work itself: while the service runs, Android keeps the app's process alive, so the home screen keeps
/// refreshing (and sounding the siren) with the app in the background or the screen off.
class _KeepAlive extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationPressed() => FlutterForegroundTask.launchApp();
}

/// Android: while the rider is online, a notification keeps the app running in the background and shows a new order.
/// Offline (or signed out) it stops, and Android may close the app as usual.
Future<void> stayOnline(Json jobs) async {
  if (!_android) return;
  final online = jobs['online'] == true;
  final offer = jobs['offer'] == null ? null : asJson(jobs['offer']);
  final active = asList(jobs['active']).firstOrNull;
  final (title, text) = offer != null
      ? ('New order ${offer['order_no']}', 'Tap to open Vestra and accept it.')
      : active != null
          ? ('Delivering ${active['order_no']}', 'You stay online until it\'s delivered.')
          : ('You\'re online', 'New orders ring here even when Vestra is in the background.');
  try {
    // Asked every refresh, not remembered: a rebuilt home screen can stop it while another starts it.
    final running = await FlutterForegroundTask.isRunningService;
    if (!online) {
      _shown = null;
      if (running) await FlutterForegroundTask.stopService();
      return;
    }
    if (running && '$title$text' == _shown) return;
    if (!running) {
      if (!_askedNotifications &&
          await FlutterForegroundTask.checkNotificationPermission() != NotificationPermission.granted) {
        _askedNotifications = true;
        await FlutterForegroundTask.requestNotificationPermission();
      }
      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: 'rider_online',
          channelName: 'Online for orders',
          channelDescription: 'Shows while you\'re online so new orders reach you with Vestra in the background.',
          onlyAlertOnce: true,
        ),
        iosNotificationOptions: const IOSNotificationOptions(showNotification: false),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.nothing(),
          allowWakeLock: true,
          allowWifiLock: true,
          // Not the plugin's stopWithTask: it stops the service as soon as the app is hidden. The manifest's
          // android:stopWithTask stops it only when the rider swipes Vestra away.
          allowAutoRestart: false,
        ),
      );
      final r = await FlutterForegroundTask.startService(
        serviceTypes: [ForegroundServiceTypes.location],
        notificationTitle: title,
        notificationText: text,
        notificationIcon: _icon,
        callback: _startKeepAlive,
      );
      if (r is ServiceRequestFailure) return; // e.g. location permission missing; the next refresh tries again
    } else {
      await FlutterForegroundTask.updateService(notificationTitle: title, notificationText: text, notificationIcon: _icon);
    }
    // Posted before notifications were allowed, Android drops it: keep re-posting until they are.
    final allowed = await FlutterForegroundTask.checkNotificationPermission() == NotificationPermission.granted;
    _shown = allowed ? '$title$text' : '';
  } catch (_) {
    // The next refresh tries again.
  }
}

// New-order alarm while the app is in the background ---------------------------

// Android won't let a background app start sound itself, so the siren rides on a notification. Its "insistent" flag
// makes Android loop the sound until we cancel it (or the rider opens the notification shade).
final _alerts = FlutterLocalNotificationsPlugin();
bool _alertsReady = false;
String? _alerting; // order_id of the offer the notification is ringing for
const _alertId = 1001;
const _flagInsistent = 4; // Notification.FLAG_INSISTENT

/// Rings for [offer] (a new order offered while the app is in the background) until it's null again.
Future<void> orderAlert(Json? offer) async {
  if (!_android) return;
  final id = offer?['order_id'] as String?;
  if (id == _alerting) return;
  _alerting = id;
  try {
    if (!_alertsReady) {
      await _alerts.initialize(settings: const InitializationSettings(android: AndroidInitializationSettings('ic_stat_vestra')));
      _alertsReady = true;
    }
    if (id == null) {
      await _alerts.cancel(id: _alertId);
      return;
    }
    await _alerts.show(
      id: _alertId,
      title: 'New order ${offer!['order_no']}',
      body: 'Tap to open Vestra and accept it. You earn ${rupees((asJson(offer['pay'])['base'] as num? ?? 0) + (asJson(offer['pay'])['distance'] as num? ?? 0))}.',
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          'new_orders',
          'New orders',
          channelDescription: 'Rings with a siren until you accept or the order goes to someone else.',
          importance: Importance.max,
          priority: Priority.max,
          sound: const RawResourceAndroidNotificationSound('siren'),
          audioAttributesUsage: AudioAttributesUsage.alarm,
          category: AndroidNotificationCategory.call,
          visibility: NotificationVisibility.public,
          ongoing: true,
          additionalFlags: Int32List.fromList([_flagInsistent]),
        ),
      ),
    );
  } catch (_) {
    _alerting = null; // the next refresh tries again
  }
}

/// Flashing red "running late" banner that buzzes the phone on every flash.
class LateBanner extends StatefulWidget {
  const LateBanner({super.key, required this.job});
  final Json job;

  @override
  State<LateBanner> createState() => _LateBannerState();
}

class _LateBannerState extends State<LateBanner> with SingleTickerProviderStateMixin {
  late final _flash = AnimationController(vsync: this, duration: const Duration(milliseconds: 650))
    ..addStatusListener((s) {
      if (s == AnimationStatus.completed) HapticFeedback.vibrate();
    });

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _flash.value = 0;
      _flash.stop();
    } else if (!_flash.isAnimating) {
      _flash.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _flash.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final mins = DateTime.now().difference(DateTime.parse('${widget.job['eta_at']}')).inMinutes;
    return Semantics(
      liveRegion: true,
      child: AnimatedBuilder(
        animation: _flash,
        builder: (context, child) => Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Color.lerp(c.danger, const Color(0xFF6E0016), _flash.value),
            borderRadius: BorderRadius.circular(18),
            boxShadow: [BoxShadow(color: c.danger.withValues(alpha: 0.55 * (1 - _flash.value)), blurRadius: 26, spreadRadius: 2)],
          ),
          child: child,
        ),
        child: Row(children: [
          const Icon(Icons.campaign_rounded, color: Colors.white, size: 32),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Running late · ${widget.job['order_no']}',
                  style: context.text.titleMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w800)),
              Text('${mins < 1 ? 'Just past' : '$mins min past'} the time promised to the customer. Deliver it as soon as you safely can.',
                  style: context.text.bodySmall?.copyWith(color: Colors.white.withValues(alpha: 0.85))),
            ]),
          ),
        ]),
      ),
    );
  }
}

// Earnings popup -------------------------------------------------------------

/// "Nice job! You earned ₹X" after a delivery. The amount is the order's pay (per order + distance).
Future<void> showEarned(BuildContext context, Json job) {
  final c = context.colors;
  final pay = asJson(job['pay']);
  final base = (pay['base'] as num?) ?? 0;
  final distance = (pay['distance'] as num?) ?? 0;
  HapticFeedback.mediumImpact();
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => Dialog(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      child: GlowCard(
        hue: c.ok,
        builder: (context) => Column(mainAxisSize: MainAxisSize.min, children: [
          TweenAnimationBuilder<double>(
            tween: Tween(begin: 0.4, end: 1),
            duration: const Duration(milliseconds: 600),
            curve: Curves.elasticOut,
            builder: (context, s, child) => Transform.scale(scale: s, child: child),
            child: const Icon(Icons.celebration_rounded, size: 64),
          ),
          const SizedBox(height: 10),
          Text('Nice job!', style: context.text.headlineMedium?.copyWith(fontWeight: FontWeight.w800)),
          Text('${job['order_no']} is delivered.', style: context.text.bodyMedium),
          const SizedBox(height: 18),
          Text('You earned', style: context.text.labelLarge),
          TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: (base + distance).toDouble()),
            duration: const Duration(milliseconds: 900),
            curve: Curves.easeOutCubic,
            builder: (context, v, _) => Text(rupees(v.round()), style: mono(context, size: 44, weight: FontWeight.w800, color: Colors.white)),
          ),
          Text('${rupees(base)} per order + ${rupees(distance)} for ${pay['km'] ?? 0} km', style: context.text.bodySmall),
          const SizedBox(height: 22),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.storefront_rounded),
              label: const Text('Head back to the store'),
            ),
          ),
        ]),
      ),
    ),
  );
}

// Back to store --------------------------------------------------------------

/// After a delivery: grey and locked until the rider is within [maxM] metres of their store, then a green slider.
/// New orders only come once they slide it.
class BackToStore extends StatefulWidget {
  const BackToStore({super.key, required this.home, required this.maxM, required this.reload});
  final Json home;
  final num maxM;
  final Future<void> Function() reload;

  @override
  State<BackToStore> createState() => _BackToStoreState();
}

class _BackToStoreState extends State<BackToStore> {
  double? _away;
  double _drag = 0;
  bool _busy = false;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _check();
    _tick = Timer.periodic(const Duration(seconds: 4), (_) => _check());
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    final p = await riderPosition();
    if (p == null || !mounted) return;
    final h = widget.home;
    setState(() => _away = Geolocator.distanceBetween(p.$1, p.$2, (h['lat'] as num).toDouble(), (h['lng'] as num).toDouble()));
  }

  Future<void> _confirm() async {
    setState(() => _busy = true);
    HapticFeedback.mediumImpact();
    final p = await riderPosition();
    if (!mounted) return;
    await attempt(context, () => api('rider_back_at_store', {'p_lat': p?.$1, 'p_lng': p?.$2}));
    await widget.reload();
    if (mounted) {
      setState(() {
        _busy = false;
        _drag = 0;
      });
    }
  }

  static String _metres(double m) => m < 1000 ? '${m.round()} m' : '${(m / 1000).toStringAsFixed(1)} km';

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final near = _away != null && _away! <= widget.maxM;
    final label = near
        ? 'Slide when you\'re back at the store'
        : _away == null
            ? 'Finding where you are…'
            : '${_metres(_away!)} away · unlocks within ${widget.maxM} m';
    return GlowCard(
      hue: near ? c.ok : c.drone,
      margin: const EdgeInsets.only(bottom: 14),
      builder: (context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const Icon(Icons.storefront_rounded, size: 28),
          const SizedBox(width: 10),
          Expanded(child: Text('Head back to ${widget.home['name']}', style: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800))),
        ]),
        const SizedBox(height: 4),
        Text('New orders start once you\'re back at the store.', style: context.text.bodySmall),
        const SizedBox(height: 14),
        LayoutBuilder(builder: (context, box) {
          const knob = 56.0;
          final end = box.maxWidth - knob - 8;
          final canDrag = near && !_busy;
          return Semantics(
            button: true,
            enabled: near,
            label: near ? 'Back at store' : label,
            onTap: canDrag ? _confirm : null,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 350),
              height: 64,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(32),
                color: near ? null : Colors.white.withValues(alpha: 0.14),
                gradient: near ? LinearGradient(colors: [c.ok, Color.lerp(c.ok, Colors.white, 0.3)!]) : null,
                border: Border.all(color: Colors.white.withValues(alpha: near ? 0.6 : 0.25)),
                boxShadow: near ? [BoxShadow(color: c.ok.withValues(alpha: 0.6), blurRadius: 22)] : null,
              ),
              child: Stack(alignment: Alignment.centerLeft, children: [
                Padding(
                  padding: const EdgeInsets.only(left: knob + 12, right: 12),
                  child: Center(
                    child: Text(label,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        style: context.text.labelLarge?.copyWith(color: Colors.white.withValues(alpha: near ? 1 : 0.75))),
                  ),
                ),
                AnimatedPositioned(
                  duration: Duration(milliseconds: _drag == 0 ? 250 : 0),
                  left: 4 + _drag,
                  child: GestureDetector(
                    onHorizontalDragUpdate: canDrag ? (d) => setState(() => _drag = (_drag + d.delta.dx).clamp(0, end)) : null,
                    onHorizontalDragEnd: canDrag
                        ? (_) {
                            if (_drag > end * 0.85) {
                              setState(() => _drag = end);
                              _confirm();
                            } else {
                              setState(() => _drag = 0);
                            }
                          }
                        : null,
                    child: Container(
                      width: knob,
                      height: knob,
                      decoration: BoxDecoration(shape: BoxShape.circle, color: near ? Colors.white : Colors.white.withValues(alpha: 0.2)),
                      child: _busy
                          ? Padding(padding: const EdgeInsets.all(16), child: CircularProgressIndicator(strokeWidth: 3, color: c.ok))
                          : Icon(near ? Icons.keyboard_double_arrow_right_rounded : Icons.lock_outline_rounded,
                              color: near ? c.ok : Colors.white70, size: 30),
                    ),
                  ),
                ),
              ]),
            ),
          );
        }),
      ]),
    );
  }
}

// Cash ------------------------------------------------------------------------

String _limitLine(Json cash) => 'You hold ${rupees(cash['held'] as num? ?? 0)} · limit ${rupees(cash['limit'] as num? ?? 0)}';

/// On the home screen while the rider holds more cash than their limit: no new orders until they deposit.
class CashLimitCard extends StatelessWidget {
  const CashLimitCard({super.key, required this.cash, required this.reload});
  final Json cash;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) => GlowCard(
        hue: context.colors.danger,
        builder: (context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            const Icon(Icons.account_balance_wallet_rounded, size: 28),
            const SizedBox(width: 10),
            Expanded(child: Text('Cash limit reached', style: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800))),
          ]),
          const SizedBox(height: 4),
          Text('${_limitLine(cash)}. Deposit at the store or by UPI to get new orders.', style: context.text.bodySmall),
          const SizedBox(height: 14),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
            onPressed: () async {
              await Navigator.push(context, MaterialPageRoute(builder: (_) => const CashScreen()));
              await reload();
            },
            icon: const Icon(Icons.payments_rounded),
            label: const Text('Deposit cash'),
          ),
        ]),
      );
}

/// Cash in hand, the rider's limit, deposit by UPI or at the store, and the history.
class CashScreen extends StatelessWidget {
  const CashScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Cash')),
        body: Live<Json>(
          every: const Duration(seconds: 5),
          load: () async => asJson(await api('rider_cash_summary')),
          builder: (context, cash, reload) {
            final c = context.colors;
            final held = cash['held'] as num;
            final limit = cash['limit'] as num;
            final blocked = cash['blocked'] == true;
            final store = asJson(cash['store'] ?? {});
            return ListView(padding: const EdgeInsets.all(16), children: [
              GlowCard(
                hue: blocked ? c.danger : held > 0 ? c.drone : c.ok,
                builder: (context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Cash in hand', style: context.text.labelLarge),
                  Text(rupees(held), style: mono(context, size: 42, weight: FontWeight.w800, color: Colors.white)),
                  const SizedBox(height: 10),
                  LinearProgressIndicator(
                    value: limit == 0 ? 1 : (held / limit).clamp(0, 1).toDouble(),
                    minHeight: 6,
                    color: Colors.white,
                    backgroundColor: Colors.white24,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    blocked
                        ? 'Over your ${rupees(limit)} limit. You won\'t get new orders until you deposit.'
                        : 'You can hold up to ${rupees(limit)}. Over that, new orders stop until you deposit.',
                    style: context.text.bodySmall,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    cash['new_rider'] == true
                        ? 'New rider limit for your first ${cash['new_rider_deliveries']} deliveries '
                            '(${cash['deliveries']} done). It goes up to ${rupees(cash['limit_regular'] as num)} after.'
                        : 'Experienced rider limit.',
                    style: context.text.bodySmall?.copyWith(color: Colors.white70),
                  ),
                ]),
              ),
              const SizedBox(height: 14),
              if (held > 0) ...[
                BusyButton(
                  onPressed: () async {
                    if (devBackend) {
                      await api('dev_rider_deposit');
                    } else if (context.mounted) {
                      await _depositQr(context);
                    }
                    await reload();
                  },
                  child: Text(devBackend ? 'Simulate UPI deposit of ${rupees(held)} (test)' : 'Deposit ${rupees(held)} by UPI'),
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(18), border: Border.all(color: c.line)),
                  child: Row(children: [
                    Icon(Icons.storefront_rounded, color: c.accent),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(cash['at_store'] == true
                          ? 'The floor team at ${store['name'] ?? 'your store'} has been told you\'re here. Hand your cash '
                              'to whoever comes; it shows here as soon as they count it.'
                          : 'Or hand it in at ${store['name'] ?? 'your store'}: once you\'re there, tap below and the floor '
                              'team comes to count it.'),
                    ),
                  ]),
                ),
                if (cash['at_store'] != true) ...[
                  const SizedBox(height: 10),
                  BusyButton(
                    outlined: true,
                    onPressed: () async {
                      final p = await riderPosition();
                      if (!context.mounted) return;
                      await attempt(context, () => api('rider_back_at_store', {'p_lat': p?.$1, 'p_lng': p?.$2}));
                      await reload();
                    },
                    child: const Text('I\'m at the store: hand in cash'),
                  ),
                ],
              ],
              const SizedBox(height: 20),
              const SectionLabel('History'),
              if (asList(cash['recent']).isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text('Cash you collect and deposit shows here.', style: context.text.bodySmall),
                ),
              for (final r in asList(cash['recent']))
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    r['kind'] == 'collected' ? Icons.south_west_rounded : Icons.north_east_rounded,
                    color: r['kind'] == 'collected' ? c.warn : c.ok,
                  ),
                  title: Text(switch (r['kind']) {
                    'collected' => 'Collected · ${r['order_no']}',
                    'deposit_store' => 'Deposited at the store',
                    _ => r['status'] == 'pending' ? 'UPI deposit (waiting)' : 'Deposited by UPI',
                  }),
                  subtitle: Text(dayAndTime(r['at'])),
                  trailing: Text('${r['kind'] == 'collected' ? '+' : '−'}${rupees(r['amount'] as num)}',
                      style: mono(context, weight: FontWeight.w700)),
                ),
            ]);
          },
        ),
      );

  static Future<void> _depositQr(BuildContext context) async {
    final r = await Supabase.instance.client.functions.invoke('rider-deposit-qr');
    final data = asJson(r.data);
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Pay ${rupees(data['amount'] as num)} to Vestra'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Image.network(data['image_url'] as String, width: 260, height: 260),
          const SizedBox(height: 8),
          const Text('Scan with any UPI app. Your cash updates once the payment lands.'),
        ]),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
      ),
    );
  }
}

// No internet and skips -----------------------------------------------------------

/// Shown while the rider app can't reach Vestra (no internet, or too slow): the Vestra logo pulses with signal rings,
/// and new orders are hidden until the connection is back.
class NoSignal extends StatefulWidget {
  const NoSignal({super.key});

  @override
  State<NoSignal> createState() => _NoSignalState();
}

class _NoSignalState extends State<NoSignal> with SingleTickerProviderStateMixin {
  late final _wave = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _wave.stop();
    } else if (!_wave.isAnimating) {
      _wave.repeat();
    }
  }

  @override
  void dispose() {
    _wave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      liveRegion: true,
      label: 'No internet. New orders are paused.',
      child: Container(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(22), border: Border.all(color: c.line)),
        child: Column(children: [
          SizedBox(
            height: 150,
            child: AnimatedBuilder(
              animation: _wave,
              builder: (context, _) => Stack(alignment: Alignment.center, children: [
                for (var i = 0; i < 3; i++)
                  Builder(builder: (context) {
                    final t = (_wave.value + i / 3) % 1;
                    return Container(
                      width: 64 + 76 * t,
                      height: 64 + 76 * t,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: c.accent.withValues(alpha: 0.5 * (1 - t)), width: 2),
                      ),
                    );
                  }),
                Transform.scale(
                  scale: 1 + 0.06 * (1 - (2 * _wave.value - 1).abs()),
                  child: Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(colors: [c.accent, Color.lerp(c.accent, const Color(0xFF14081A), 0.4)!]),
                      boxShadow: [BoxShadow(color: c.accent.withValues(alpha: 0.4), blurRadius: 18)],
                    ),
                    alignment: Alignment.center,
                    child: const Text('v.',
                        style: TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.w900, height: 1)),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 34,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 48),
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(color: c.danger, shape: BoxShape.circle, border: Border.all(color: c.surface, width: 2)),
                        child: const Icon(Icons.wifi_off_rounded, size: 14, color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ]),
            ),
          ),
          Text('No internet', style: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
          const SizedBox(height: 4),
          Text(
            'New orders are paused until you\'re back online. We keep trying every few seconds.',
            textAlign: TextAlign.center,
            style: context.text.bodySmall,
          ),
        ]),
      ),
    );
  }
}

/// On the home screen once the rider has skipped more orders today than are free.
class SkipLimitCard extends StatelessWidget {
  const SkipLimitCard({super.key, required this.skips});
  final Json skips;

  @override
  Widget build(BuildContext context) {
    final fee = (skips['fee'] as num?) ?? 0;
    return GlowCard(
      hue: context.colors.danger,
      builder: (context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.do_not_disturb_on_rounded, size: 26),
          const SizedBox(width: 10),
          Expanded(child: Text('Over today\'s skip limit', style: context.text.titleLarge?.copyWith(fontWeight: FontWeight.w800))),
        ]),
        const SizedBox(height: 6),
        Text(
          'You skipped ${skips['today']} orders today and ${skips['limit']} are free. No bonuses for the rest of today'
          '${fee > 0 ? ', and each skip now costs ${rupees(fee)}' : ''}. It resets at midnight.',
          style: context.text.bodySmall,
        ),
      ]),
    );
  }
}
