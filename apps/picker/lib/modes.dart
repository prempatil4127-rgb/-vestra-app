import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';

// Floor modes: the person picks what they're doing and the floor offers that kind of work. Orders still reach
// someone in another mode when nobody in picking mode is free, so switching mode never leaves a customer waiting.

typedef FloorMode = (String id, String label, String hint, IconData icon, Color Function(VestraColors) hue);

final floorModes = <FloorMode>[
  ('picking', 'Picking', 'Customer orders', Icons.shopping_bag_rounded, (c) => c.accent),
  ('putaway', 'Putaway', 'Trucks and returns', Icons.local_shipping_rounded, (c) => c.drone),
  ('shelf', 'Shelf check', 'Bins to count', Icons.fact_check_rounded, (c) => c.ok),
  ('inventory', 'Inventory', 'Find, damage, extra', Icons.inventory_2_rounded, (_) => const Color(0xFF8EA2FF)),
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

class _ModeTile extends StatelessWidget {
  const _ModeTile({required this.mode, required this.on, required this.waiting, required this.c, required this.onTap});
  final FloorMode mode;
  final bool on;
  final int waiting;
  final VestraColors c;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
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
              : () {
                  HapticFeedback.selectionClick();
                  onTap();
                },
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(mode.$4, color: hue, size: 26),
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
