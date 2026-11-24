import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'alarm.dart';
import 'order.dart';
import 'modes.dart';
import 'profile.dart';
import 'stock.dart';
import 'tasks.dart';

// The floor app's frame: who's signed in, their shift, and the heartbeat that fills the 9-hour bar. The server decides
// everything (time credited, auto-break, full / half / absent); this only reports how long since the last touch and
// ticks the clock between beats.

const _beat = Duration(seconds: 30);

String hm(num seconds) {
  final m = (seconds / 60).floor();
  return m < 60 ? '${m}m' : '${m ~/ 60}h ${(m % 60).toString().padLeft(2, '0')}m';
}

String roleName(dynamic role) => switch (role) {
  'store_manager' => 'Store manager',
  'assistant_store_manager' => 'Assistant store manager',
  _ => 'Picker',
};

class FloorShell extends StatefulWidget {
  const FloorShell({super.key});

  @override
  State<FloorShell> createState() => _FloorShellState();
}

class _FloorShellState extends State<FloorShell> {
  Json? _me;
  Object? _error;
  DateTime _fetched = DateTime.now();
  DateTime _touched = DateTime.now();
  Timer? _beatTimer, _tick, _jobs;
  StreamSubscription<void>? _live;
  int _jobTicks = 0;
  int _tab = 0;
  bool _busy = false;
  bool _polling = false;
  Duration _skew = Duration.zero; // server clock minus this phone's

  @override
  void initState() {
    super.initState();
    _load('floor_me');
    _beatTimer = Timer.periodic(_beat, (_) => _load('floor_beat', {'p_idle_s': DateTime.now().difference(_touched).inSeconds}));
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _me?['state'] == 'online') setState(() {});
    });
    // While online, check every few seconds for an order: it should ring within seconds of being offered.
    // With instant updates on, every other check is skipped: an event brings the change at once.
    _jobs = Timer.periodic(const Duration(seconds: 4), (_) {
      if (_me?['state'] != 'online' || (liveConnected && (_jobTicks++).isOdd)) return;
      _checkJobs();
    });
    _live = onLive({'pick', 'floor_task', 'substitute', 'order'}, _checkJobs);
  }

  Future<void> _checkJobs() async {
    if (_polling) return;
    _polling = true;
    await _load(_me?['state'] == 'online' ? 'floor_jobs' : 'floor_me');
    _polling = false;
  }

  @override
  void dispose() {
    _beatTimer?.cancel();
    _tick?.cancel();
    _jobs?.cancel();
    _live?.cancel();
    ring(false);
    super.dispose();
  }

  Future<void> _load(String fn, [Json? args]) async {
    try {
      final me = asJson(await api(fn, args));
      if (!mounted) return;
      final was = _me;
      _setMe(me);
      final autoBreaks = (asJson(me['shift'] ?? {})['auto_breaks'] as num?) ?? 0;
      final before = (asJson(was?['shift'] ?? {})['auto_breaks'] as num?) ?? 0;
      if (was?['state'] == 'online' && me['state'] == 'break' && autoBreaks > before) {
        showNote(
          context,
          'No activity for ${hm(asJson(me['rules'])['auto_break_s'] as num)}: you\'re on break. Tap Back online to continue.',
        );
      }
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  void _setMe(Json me) {
    if (!mounted) return;
    final offered = asJson(me['next_task'] ?? {})['id'];
    if (offered != null && offered != asJson(_me?['next_task'] ?? {})['id']) alertOnce();
    setState(() {
      _me = me;
      _error = null;
      _fetched = DateTime.now();
      if (me['server_now'] != null) _skew = DateTime.parse('${me['server_now']}').difference(DateTime.now());
    });
    ring(asJson(me['order'] ?? {})['status'] == 'confirmed');
  }

  Future<void> _start(String order) async {
    _touched = DateTime.now();
    final me = await attempt(context, () async => asJson(await api('floor_start', {'p_order': order})));
    if (me != null) {
      _setMe(me);
    } else {
      await _load('floor_jobs'); // e.g. it went to someone else
    }
  }

  Future<void> _setMode(String mode) async {
    _touched = DateTime.now();
    final me = await attempt(context, () async => asJson(await api('floor_set_mode', {'p_mode': mode})));
    if (me == null || !mounted) return;
    _setMe(me);
  }

  /// Putaway: what's on the box finds its job and starts it.
  Future<void> _scanBox(String code) async {
    _touched = DateTime.now();
    final me = await attempt(context, () async => asJson(await api('floor_putaway_scan', {'p_code': code})));
    if (me != null) _setMe(me);
  }

  Future<void> _startTask(String task) async {
    _touched = DateTime.now();
    final me = await attempt(context, () async => asJson(await api('floor_task_start', {'p_task': task})));
    if (me != null) {
      _setMe(me);
    } else {
      await _load('floor_me'); // e.g. someone else took it
    }
  }

  Future<void> _shift(String action) async {
    setState(() => _busy = true);
    _touched = DateTime.now();
    final me = await attempt(context, () async => asJson(await api('floor_shift', {'p_action': action})));
    if (!mounted) return;
    setState(() => _busy = false);
    if (me != null) _setMe(me);
  }

  /// Online seconds today, counting up between beats while online.
  int get _onlineToday {
    final me = _me!;
    final base = (asJson(me['today'])['online_s'] as num).toInt();
    if (me['state'] != 'online') return base;
    return base + math.min(DateTime.now().difference(_fetched).inSeconds, _beat.inSeconds + 5);
  }

  @override
  Widget build(BuildContext context) {
    final me = _me;
    if (me == null) {
      if (_error != null && '$_error'.contains('NOT_ALLOWED')) return const _NotOnTeam();
      return Scaffold(
        body: _error == null
            ? const Loader()
            : MessagePanel(
                icon: Icons.wifi_off_rounded,
                title: 'Can\'t reach Vestra',
                body: '$_error',
                action: 'Try again',
                onAction: () => _load('floor_me'),
              ),
      );
    }
    final order = me['order'] == null ? null : asJson(me['order']);
    final task = me['task'] == null ? null : asJson(me['task']);
    // Android's Back closed the app mid-pick, losing the scans while the pick timer kept running. Back now steps to
    // the Floor tab, and does nothing while an order or task is in hand there.
    return PopScope(
      canPop: _tab == 0 && order == null && task == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_tab != 0 && order == null) {
          setState(() => _tab = 0);
        } else {
          showNote(context, order != null ? 'Finish this order first.' : 'Finish or hand back this task first.');
        }
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _touched = DateTime.now(),
        child: Scaffold(
          body: SafeArea(
            child: Column(
              children: [
                ShiftBar(me: me, onlineToday: _onlineToday),
                Expanded(
                  child: switch (order?['status']) {
                    'confirmed' => NewOrderView(order: order!, skew: _skew, onStart: () => _start('${order['id']}')),
                    'picking' => PickingView(key: ValueKey(order!['id']), order: order, skew: _skew, onMe: _setMe),
                    _ => IndexedStack(
                      index: _tab,
                      children: [
                        task != null
                            ? TaskView(key: ValueKey(task['id']), task: task, onMe: _setMe)
                            : _HomeTab(
                                me: me,
                                busy: _busy,
                                onShift: _shift,
                                onStartTask: _startTask,
                                onMode: _setMode,
                                onScanBox: _scanBox,
                              ),
                        const StockTab(),
                        ProfileTab(me: me, onlineToday: _onlineToday, onShift: _shift),
                      ],
                    ),
                  },
                ),
              ],
            ),
          ),
          bottomNavigationBar: order != null
              ? null
              : NavigationBar(
                  selectedIndex: _tab,
                  onDestinationSelected: (i) => setState(() => _tab = i),
                  destinations: const [
                    NavigationDestination(icon: Icon(Icons.bolt_outlined), selectedIcon: Icon(Icons.bolt_rounded), label: 'Floor'),
                    NavigationDestination(icon: Icon(Icons.shelves), label: 'Stock'),
                    NavigationDestination(
                      icon: Icon(Icons.person_outline_rounded),
                      selectedIcon: Icon(Icons.person_rounded),
                      label: 'Profile',
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

/// The 9-hour bar: online time today against the full day, with the half-day mark, and the shift state.
class ShiftBar extends StatelessWidget {
  const ShiftBar({super.key, required this.me, required this.onlineToday});
  final Json me;
  final int onlineToday;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rules = asJson(me['rules']);
    final full = (rules['full_s'] as num).toInt();
    final half = (rules['half_s'] as num).toInt();
    final frac = (onlineToday / full).clamp(0.0, 1.0);
    final state = me['state'] as String;
    final (label, colour) = switch (state) {
      'online' => ('Online', c.ok),
      'break' => ('On break', c.warn),
      _ => ('Off shift', c.muted),
    };
    final left = full - onlineToday;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(bottom: BorderSide(color: c.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Wordmark(size: 20, suffix: 'picker'),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(color: colour.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(99)),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(color: colour, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      label,
                      style: context.text.labelLarge?.copyWith(color: colour, fontWeight: FontWeight.w700),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(hm(onlineToday), style: mono(context, size: 22, weight: FontWeight.w800)),
              Text('  of ${hm(full)}', style: context.text.bodyMedium?.copyWith(color: c.muted)),
              const Spacer(),
              Text(
                left > 0 ? '${hm(left)} to a full day' : 'Full day done',
                style: context.text.bodySmall?.copyWith(color: left > 0 ? c.muted : c.ok),
              ),
            ],
          ),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (context, box) {
              final w = box.maxWidth;
              return SizedBox(
                height: 14,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(7)),
                    ),
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 600),
                      width: w * frac,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(7),
                        gradient: LinearGradient(colors: frac >= 1 ? [c.ok, c.ok] : [c.accent, Color.lerp(c.accent, c.drone, 0.6)!]),
                      ),
                    ),
                    Positioned(
                      left: w * half / full - 1,
                      top: -3,
                      bottom: -3,
                      child: Container(width: 2, color: c.muted),
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Text('0h', style: context.text.labelSmall?.copyWith(color: c.muted)),
              const Spacer(flex: 1),
              Text('Half day ${hm(half)}', style: context.text.labelSmall?.copyWith(color: c.muted)),
              const Spacer(flex: 1),
              Text(hm(full), style: context.text.labelSmall?.copyWith(color: c.muted)),
            ],
          ),
        ],
      ),
    );
  }
}

class _HomeTab extends StatelessWidget {
  const _HomeTab({
    required this.me,
    required this.busy,
    required this.onShift,
    required this.onStartTask,
    required this.onMode,
    required this.onScanBox,
  });
  final Json me;
  final bool busy;
  final Future<void> Function(String action) onShift;
  final Future<void> Function(String task) onStartTask;
  final Future<void> Function(String mode) onMode;
  final void Function(String code) onScanBox;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final state = me['state'] as String;
    final shift = asJson(me['shift'] ?? {});
    final today = asJson(me['today']);
    final mode = me['mode'] ?? 'idle';
    // Online in a mode: that mode's screen. Online and idle: pick a mode. The server keeps the mode, so it survives
    // a restart, and a break returns to the same screen.
    final inMode = state == 'online' && mode != 'idle';
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 320),
          switchInCurve: Curves.easeOutCubic,
          transitionBuilder: (child, a) => FadeTransition(
            opacity: a,
            child: ScaleTransition(scale: Tween(begin: 0.96, end: 1.0).animate(a), child: child),
          ),
          child: inMode
              ? ModeScreen(key: ValueKey(mode), me: me, onStop: () => onMode('idle'), onScanBox: onScanBox, onStartTask: onStartTask)
              : Column(key: const ValueKey('home'), crossAxisAlignment: CrossAxisAlignment.stretch, children: _home(context, state, shift)),
        ),
        if (me['next_task'] != null && mode != 'shelf') ...[
          const SizedBox(height: 16),
          NextTaskCard(task: asJson(me['next_task']), onStart: () => onStartTask('${asJson(me['next_task'])['id']}')),
        ],
        if (inMode) ...[
          const SizedBox(height: 16),
          OutlinedButton.icon(
            onPressed: busy ? null : () => onShift('break'),
            icon: const Icon(Icons.free_breakfast_outlined),
            label: const Text('Take a break'),
          ),
        ],
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(child: StatTile('Breaks today', hm(today['break_s'] as num))),
            const SizedBox(width: 10),
            Expanded(
              child: StatTile(
                'Auto-breaks',
                '${shift['auto_breaks'] ?? 0}',
                tone: ((shift['auto_breaks'] as num?) ?? 0) > 0 ? c.warn : null,
              ),
            ),
          ],
        ),
      ],
    );
  }

  List<Widget> _home(BuildContext context, String state, Json shift) {
    final c = context.colors;
    return [
      Text('Hi, ${'${me['name'] ?? 'there'}'.split(' ').first}', style: context.text.headlineSmall),
      Text(
        '${asJson(me['store'])['name']} · ${roleName(me['role'])} · ${me['staff_code'] ?? ''}',
        style: context.text.bodySmall?.copyWith(color: c.muted),
      ),
      const SizedBox(height: 16),
      switch (state) {
        'online' => _StateCard(
          colour: c.ok,
          icon: Icons.radio_button_checked_rounded,
          title: 'You\'re online',
          body: me['busy'] == true
              ? 'Finish the order in progress.'
              : 'Pick what you\'re on below. An order still rings here if every picker is busy.',
          pulse: true,
          primary: null,
          secondary: ('Take a break', busy ? null : () => onShift('break')),
        ),
        'break' => _StateCard(
          colour: c.warn,
          icon: Icons.free_breakfast_rounded,
          title: 'On break',
          body: 'Since ${clock(shift['break_since'])}. Break time doesn\'t fill your day.',
          primary: ('Back online', busy ? null : () => onShift('online')),
        ),
        _ => _StateCard(
          colour: c.accent,
          icon: Icons.play_arrow_rounded,
          title: 'Start your shift',
          body: 'Your 9 hours fill while you\'re online. 5 minutes with no task and no touch puts you on break.',
          primary: ('Go online', busy ? null : () => onShift('online')),
        ),
      },
      if (state == 'online') ...[
        const SizedBox(height: 20),
        Text('What are you on?', style: context.text.titleMedium),
        const SizedBox(height: 10),
        ModeSwitcher(me: me, onMode: onMode),
      ],
    ];
  }
}

class _StateCard extends StatefulWidget {
  const _StateCard({
    required this.colour,
    required this.icon,
    required this.title,
    required this.body,
    this.primary,
    this.secondary,
    this.pulse = false,
  });
  final Color colour;
  final IconData icon;
  final String title, body;
  final (String, VoidCallback?)? primary, secondary;
  final bool pulse;

  @override
  State<_StateCard> createState() => _StateCardState();
}

class _StateCardState extends State<_StateCard> with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));

  @override
  void initState() {
    super.initState();
    if (widget.pulse) _pulse.repeat();
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [widget.colour.withValues(alpha: 0.22), c.surface],
        ),
        border: Border.all(color: widget.colour.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              AnimatedBuilder(
                animation: _pulse,
                builder: (context, child) => Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: widget.colour.withValues(alpha: 0.18),
                    boxShadow: widget.pulse
                        ? [
                            BoxShadow(
                              color: widget.colour.withValues(alpha: 0.5 * (1 - _pulse.value)),
                              blurRadius: 4,
                              spreadRadius: 14 * _pulse.value,
                            ),
                          ]
                        : null,
                  ),
                  child: child,
                ),
                child: Icon(widget.icon, color: widget.colour, size: 26),
              ),
              const SizedBox(width: 14),
              Expanded(child: Text(widget.title, style: context.text.headlineSmall)),
            ],
          ),
          const SizedBox(height: 12),
          Text(widget.body, style: context.text.bodyMedium?.copyWith(color: c.muted)),
          if (widget.primary != null) ...[
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              height: 56,
              child: FilledButton(
                onPressed: widget.primary!.$2,
                style: FilledButton.styleFrom(backgroundColor: widget.colour, foregroundColor: c.bg, textStyle: context.text.titleMedium),
                child: Text(widget.primary!.$1),
              ),
            ),
          ],
          if (widget.secondary != null) ...[
            const SizedBox(height: 14),
            OutlinedButton.icon(
              onPressed: widget.secondary!.$2,
              icon: const Icon(Icons.free_breakfast_outlined),
              label: Text(widget.secondary!.$1),
            ),
          ],
        ],
      ),
    );
  }
}

class _NotOnTeam extends StatelessWidget {
  const _NotOnTeam();

  @override
  Widget build(BuildContext context) => const Scaffold(
    body: MessagePanel(
      icon: Icons.lock_outline_rounded,
      title: 'This app is for Vestra store teams',
      body: 'Your number isn\'t on a store team. Ask your store manager to add you, then sign in again.',
      action: 'Sign out',
      onAction: signOut,
    ),
  );
}
