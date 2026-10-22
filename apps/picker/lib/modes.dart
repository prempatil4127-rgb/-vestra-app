import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

import 'stock.dart' show InventoryHub;

// Floor modes: the person picks what they're doing and the floor offers that kind of work. Orders still reach
// someone in another mode when nobody in picking mode is free, so switching mode never leaves a customer waiting.

const inventoryHue = Color(0xFF8EA2FF);

typedef FloorMode = (String id, String label, String hint, IconData icon, Color Function(VestraColors) hue);

final floorModes = <FloorMode>[
  ('picking', 'Picking', 'Customer orders', Icons.shopping_bag_rounded, (c) => c.accent),
  ('putaway', 'Putaway', 'Trucks and returns', Icons.local_shipping_rounded, (c) => c.drone),
  ('shelf', 'Shelf check', 'Bins to count', Icons.fact_check_rounded, (c) => c.ok),
  ('inventory', 'Inventory', 'Find, damage, extra', Icons.inventory_2_rounded, (_) => inventoryHue),
];

/// The four modes as big tiles, each with what's waiting in it.
class ModeSwitcher extends StatelessWidget {
  const ModeSwitcher({super.key, required this.me, required this.onMode});
  final Json me;
  final Future<void> Function(String mode) onMode;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final current = me['mode'] ?? 'picking';
    final waiting = asJson(me['waiting'] ?? {});
    return GridView.count(
      crossAxisCount: 2,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 10,
      crossAxisSpacing: 10,
      childAspectRatio: 1.55,
      children: [
        for (final m in floorModes)
          _ModeTile(mode: m, on: m.$1 == current, waiting: (waiting[m.$1] as num?)?.toInt() ?? 0, c: c, onTap: () => onMode(m.$1)),
      ],
    );
  }
}

class _ModeTile extends StatefulWidget {
  const _ModeTile({required this.mode, required this.on, required this.waiting, required this.c, required this.onTap});
  final FloorMode mode;
  final bool on;
  final int waiting;
  final VestraColors c;
  final VoidCallback onTap;

  @override
  State<_ModeTile> createState() => _ModeTileState();
}

class _ModeTileState extends State<_ModeTile> {
  bool _pop = false;

  @override
  Widget build(BuildContext context) {
    final _ModeTile(:mode, :on, :waiting, :c) = widget;
    final hue = mode.$5(c);
    return Semantics(
      button: true,
      selected: on,
      label: '${mode.$2} mode${waiting > 0 ? ', $waiting waiting' : ''}',
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: on
              ? LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [hue.withValues(alpha: 0.32), hue.withValues(alpha: 0.10)],
                )
              : null,
          color: on ? null : c.surface,
          border: Border.all(color: on ? hue : c.line, width: on ? 1.6 : 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: on
              ? null
              : () async {
                  HapticFeedback.selectionClick();
                  setState(() => _pop = true); // the icon jumps, then the mode's screen opens
                  await Future<void>.delayed(const Duration(milliseconds: 200));
                  if (mounted) setState(() => _pop = false);
                  widget.onTap();
                },
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    AnimatedScale(
                      scale: _pop ? 1.45 : 1,
                      duration: const Duration(milliseconds: 200),
                      curve: Curves.easeOutBack,
                      child: Icon(mode.$4, color: hue, size: 26),
                    ),
                    const Spacer(),
                    if (waiting > 0)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                        decoration: BoxDecoration(color: hue, borderRadius: BorderRadius.circular(99)),
                        child: Text(
                          '$waiting',
                          style: mono(context, size: 12, weight: FontWeight.w800, color: c.bg),
                        ),
                      )
                    else if (on)
                      Icon(Icons.check_circle_rounded, color: hue, size: 20),
                  ],
                ),
                const Spacer(),
                Text(mode.$2, style: context.text.titleMedium?.copyWith(color: on ? c.ink : c.ink.withValues(alpha: 0.85))),
                Text(mode.$3, style: context.text.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Inside a mode: what it's for, Stop at the top right, and that mode's work.
class ModeScreen extends StatelessWidget {
  const ModeScreen({super.key, required this.me, required this.onStop, required this.onScanBox, required this.onStartTask});
  final Json me;
  final VoidCallback onStop;
  final void Function(String code) onScanBox;
  final Future<void> Function(String task) onStartTask;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final m = floorModes.firstWhere((m) => m.$1 == me['mode']);
    final hue = m.$5(c);
    final boxes = (asJson(me['waiting'] ?? {})['putaway'] as num?)?.toInt() ?? 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: hue.withValues(alpha: 0.18), borderRadius: BorderRadius.circular(14)),
              child: Icon(m.$4, color: hue),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(m.$2, style: context.text.headlineSmall),
                  Text(m.$3, style: context.text.bodySmall?.copyWith(color: c.muted)),
                ],
              ),
            ),
            OutlinedButton.icon(
              onPressed: onStop,
              icon: const Icon(Icons.stop_circle_rounded, size: 20),
              label: Text('Stop ${m.$2.toLowerCase()}'),
              style: OutlinedButton.styleFrom(
                foregroundColor: c.danger,
                side: BorderSide(color: c.danger.withValues(alpha: 0.5)),
                minimumSize: const Size(0, 44),
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        switch (m.$1) {
          'picking' => ModePrompt(
            icon: m.$4,
            hue: hue,
            title: 'Finding orders…',
            body: 'Stay close. It rings here the moment an order comes in.',
          ),
          'putaway' => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ModePrompt(
                icon: Icons.view_week_rounded,
                hue: hue,
                laser: true,
                title: 'Scan the barcode on the box',
                body: boxes > 0
                    ? '$boxes waiting. Scan a piece in the box, or a return\'s order number or bag ID.'
                    : 'Nothing waiting right now. A truck or a rider return shows up here.',
              ),
              const SizedBox(height: 16),
              ScanField(hint: 'Scan or type the box barcode', onScan: onScanBox),
            ],
          ),
          'shelf' => ShelfList(onStart: onStartTask),
          _ => const InventoryHub(),
        },
      ],
    );
  }
}

/// A big animated icon with a title under it: what this screen is waiting for.
class ModePrompt extends StatelessWidget {
  const ModePrompt({super.key, required this.icon, required this.hue, required this.title, required this.body, this.laser = false});
  final IconData icon;
  final Color hue;
  final String title, body;
  final bool laser;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Beacon(icon: icon, hue: hue, laser: laser),
      Text(title, style: context.text.titleLarge, textAlign: TextAlign.center),
      const SizedBox(height: 4),
      Text(
        body,
        style: context.text.bodyMedium?.copyWith(color: context.colors.muted),
        textAlign: TextAlign.center,
      ),
    ],
  );
}

/// An icon that springs in with rings pulsing out of it; [laser] sweeps a scan line over it.
class Beacon extends StatefulWidget {
  const Beacon({super.key, required this.icon, required this.hue, this.laser = false});
  final IconData icon;
  final Color hue;
  final bool laser;

  @override
  State<Beacon> createState() => _BeaconState();
}

class _BeaconState extends State<Beacon> with SingleTickerProviderStateMixin {
  late final _t = AnimationController(vsync: this, duration: const Duration(milliseconds: 2400))..repeat();

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const core = 96.0, box = 200.0;
    final hue = widget.hue;
    final icon = TweenAnimationBuilder<double>(
      tween: Tween(begin: 0.3, end: 1),
      duration: const Duration(milliseconds: 900),
      curve: Curves.elasticOut,
      builder: (context, s, child) => Transform.scale(scale: s, child: child),
      child: Container(
        width: core,
        height: core,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(colors: [hue.withValues(alpha: 0.38), hue.withValues(alpha: 0.12)]),
          border: Border.all(color: hue.withValues(alpha: 0.6), width: 1.5),
        ),
        child: Icon(widget.icon, color: hue, size: 46),
      ),
    );
    return SizedBox(
      height: box,
      child: AnimatedBuilder(
        animation: _t,
        child: icon,
        builder: (context, icon) => Stack(
          alignment: Alignment.center,
          children: [
            for (final p in [for (var k = 0; k < 3; k++) (_t.value + k / 3) % 1])
              Container(
                width: core + (box - core) * p,
                height: core + (box - core) * p,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: hue.withValues(alpha: 0.5 * (1 - p)), width: 2),
                ),
              ),
            icon!,
            if (widget.laser)
              Positioned(
                top: (box - core) / 2 + 22 + (core - 44) * (0.5 - 0.5 * math.cos(_t.value * 4 * math.pi)),
                child: Container(
                  width: core - 20,
                  height: 3,
                  decoration: BoxDecoration(
                    color: hue,
                    borderRadius: BorderRadius.circular(2),
                    boxShadow: [BoxShadow(color: hue.withValues(alpha: 0.9), blurRadius: 12, spreadRadius: 1)],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Why a bin is on the shelf-check list, as a coloured tag.
(String, Color) binTag(VestraColors c, dynamic reason) => switch (reason) {
  'not_on_shelf' => ('PNA bin', c.danger),
  'slow' => ('Slow bin', c.warn),
  'excess' => ('Excess bin', c.drone),
  _ => ('Due today', c.muted),
};

/// Shelf check: every bin waiting to be counted, worst first. Tap one to count it.
class ShelfList extends StatelessWidget {
  const ShelfList({super.key, required this.onStart});
  final Future<void> Function(String task) onStart;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Live<List<Json>>(
      every: const Duration(seconds: 15),
      load: () async => asList(await api('floor_shelf_list')),
      builder: (context, bins, _) {
        if (bins.isEmpty) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Column(
              children: [
                Icon(Icons.verified_rounded, color: c.ok, size: 40),
                const SizedBox(height: 8),
                Text('Every bin is checked', style: context.text.titleMedium),
                Text('New PNA, slow and excess bins show up here.', style: context.text.bodySmall),
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('${bins.length} bin${bins.length == 1 ? '' : 's'} to check', style: context.text.titleMedium),
            const SizedBox(height: 8),
            for (final b in bins) _BinRow(bin: b, onStart: onStart),
          ],
        );
      },
    );
  }
}

class _BinRow extends StatelessWidget {
  const _BinRow({required this.bin, required this.onStart});
  final Json bin;
  final Future<void> Function(String task) onStart;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (tag, hue) = binTag(c, bin['reason']);
    final taken = bin['taken_by'] as String?;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border(left: BorderSide(color: hue, width: 4)),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(14, 6, 10, 6),
        title: Row(
          children: [
            Text('${bin['shelf']}', style: mono(context, size: 20, weight: FontWeight.w800)),
            const SizedBox(width: 10),
            StatusPill(tag, color: hue),
            if (bin['recount'] == true) ...[const SizedBox(width: 6), StatusPill('Recount', color: c.accent)],
          ],
        ),
        subtitle: Text(
          taken != null ? '$taken is counting it' : (bin['note'] as String? ?? 'Count every piece on this bin'),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: taken != null
            ? Icon(Icons.lock_clock_rounded, color: c.muted)
            : FilledButton(
                onPressed: () => onStart('${bin['task_id']}'),
                style: FilledButton.styleFrom(minimumSize: const Size(72, 44), backgroundColor: hue, foregroundColor: c.bg),
                child: Text(bin['mine'] == true ? 'Open' : 'Count'),
              ),
      ),
    );
  }
}
