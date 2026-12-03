import 'dart:async';

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'bag.dart';

/// "2h 05m", "4:07": what's left until [to], counting down. "0:00" once it's passed.
String _left(dynamic to) {
  final d = (parseTime(to) ?? DateTime.now()).difference(DateTime.now());
  if (d.isNegative) return '0:00';
  if (d.inHours > 0) return '${d.inHours}h ${(d.inMinutes % 60).toString().padLeft(2, '0')}m';
  return '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
}

/// Rebuilds every second, for countdowns.
class _Ticking extends StatelessWidget {
  const _Ticking({required this.builder});
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) =>
      StreamBuilder<void>(stream: Stream.periodic(const Duration(seconds: 1)), builder: (context, _) => builder(context));
}

/// Home's "Sale drops" row: drops at the shopper's store that haven't ended. Hidden when there are none.
class DropsRail extends StatelessWidget {
  const DropsRail({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 30),
        load: () async => asList(await api('drops_live')),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, drops, _) => drops.isEmpty
            ? const SizedBox.shrink()
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 10), child: Text('Sale drops', style: context.text.titleLarge)),
                SizedBox(
                  height: 128,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: drops.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 12),
                    itemBuilder: (context, i) => _DropCard(drop: drops[i]),
                  ),
                ),
                const SizedBox(height: 8),
              ]),
      );
}

class _DropCard extends StatelessWidget {
  const _DropCard({required this.drop});
  final Json drop;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final d = drop;
    final items = asList(d['items']);
    final best = items.isEmpty ? 0 : items.map((i) => percentOff(i['drop_price'] as num, i['mrp'] as num)).reduce((a, b) => a > b ? a : b);
    return SizedBox(
      width: 260,
      child: Material(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DropScreen(drop: d))),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.bolt_rounded, color: c.accent),
                const SizedBox(width: 6),
                Expanded(child: Text(d['name'] as String, style: context.text.titleMedium, maxLines: 1, overflow: TextOverflow.ellipsis)),
              ]),
              const SizedBox(height: 6),
              if (best > 0) Text('Up to $best% off · ${items.length} piece${items.length == 1 ? '' : 's'}', style: context.text.bodySmall),
              if (d['state'] == 'upcoming' && app.passActive)
                Text('Pass early access', style: context.text.labelMedium?.copyWith(color: c.ok, fontWeight: FontWeight.w700)),
              const Spacer(),
              _Ticking(
                builder: (context) => Text(
                  switch (d['state']) {
                    'upcoming' => 'Starts in ${_left(d['starts_at'])}',
                    'paused' => 'Paused for a moment',
                    'ended' => 'Ended',
                    _ => (d['units_left'] as num? ?? 0) == 0 ? 'Sold out' : '${d['units_left']} left · ends in ${_left(d['ends_at'])}',
                  },
                  style: mono(context, weight: FontWeight.w700, color: c.accent),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// One drop: join the line, see your place, and when it's your turn, add drop pieces to the bag and check out before
/// your time runs out.
class DropScreen extends StatefulWidget {
  const DropScreen({super.key, required this.drop});
  final Json drop;

  @override
  State<DropScreen> createState() => _DropScreenState();
}

class _DropScreenState extends State<DropScreen> {
  Json? _last;
  DateTime _quietUntil = DateTime(0);

  Json get drop => widget.drop;

  // Too many checks in a minute (TOO_MANY_TRIES): the last answer stays on screen and the next two polls are skipped.
  Future<Json> _status() async {
    final last = _last;
    if (last != null && DateTime.now().isBefore(_quietUntil)) return last;
    try {
      return _last = asJson(await api('drop_status', {'p_drop': drop['id']}));
    } on ApiException catch (e) {
      if (e.code != 'TOO_MANY_TRIES' || last == null) rethrow;
      _quietUntil = DateTime.now().add(const Duration(seconds: 7));
      return last;
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(drop['name'] as String)),
        body: Live<Json>(
          every: const Duration(seconds: 3),
          topics: const {'drop'},
          load: _status,
          builder: (context, s, reload) => ListenableBuilder(
            listenable: app,
            builder: (context, _) => ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
              _Turn(drop: drop, status: s, reload: reload),
              const SizedBox(height: 16),
              for (final i in asList(drop['items'])) _DropItem(drop: drop, item: i, status: s),
            ]),
          ),
        ),
      );
}

/// Where the shopper stands: not in line, waiting, their turn, or the sale not on.
class _Turn extends StatelessWidget {
  const _Turn({required this.drop, required this.status, required this.reload});
  final Json drop;
  final Json status;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = status;
    Widget join(String label) => BusyButton(
          onPressed: () async {
            await attempt(context, () => api('drop_join', {'p_drop': drop['id']}));
            await reload();
          },
          child: Text(label),
        );
    final (String title, String body, Widget? action) = switch ((s['state'], s['status'])) {
      // Vestra Pass holders may join the line before the start, so they're first in when it opens.
      ('upcoming', 'waiting') => (
          "You're in line early · #${s['position']}",
          'Pass early access. Keep this page open: you go in first when the sale starts.',
          null
        ),
      ('upcoming', _) when app.passActive => (
          'Starts soon · Pass early access',
          'With your Vestra Pass you can join the line before the start and go in first.',
          join('Join early')
        ),
      ('upcoming', _) => ('Starts soon', 'Come back when it starts. The line opens then.', null),
      ('ended', _) => ('This sale has ended', 'Watch home for the next drop.', null),
      ('paused', 'admitted') => ('Paused for a moment', 'Your turn is kept. You get your full time again when it starts.', null),
      ('paused', _) => ('Paused for a moment', 'Your place in line is kept.', null),
      (_, 'waiting') => (
          'You\'re #${s['position']} in line · ${(s['eta_s'] as num? ?? 0) < 60 ? 'under a minute' : 'about ${((s['eta_s'] as num) / 60).ceil()} min'}',
          'Keep this page open. It\'s your turn soon.',
          null
        ),
      (_, 'admitted') => (
          'It\'s your turn',
          'Add up to ${(s['limit'] as num) - (s['bought'] as num)} piece${(s['limit'] as num) - (s['bought'] as num) == 1 ? '' : 's'} and check out before the time runs out.',
          FilledButton(
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BagScreen())),
            child: Text('Go to bag · ${app.bagCount}'),
          ),
        ),
      (_, 'window_over') => ('Your turn ran out', 'Join again to get back in line.', join('Join again')),
      _ => (
          (s['units_left'] as num? ?? 0) == 0 ? 'Sold out' : '${s['units_left']} left',
          'Join the line. When it\'s your turn you get a few minutes to check out.',
          join('Join the queue')
        ),
    };
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(title, style: context.text.titleLarge),
        if (s['status'] == 'admitted' && s['window_ends_at'] != null)
          _Ticking(
            builder: (context) => Text('${_left(s['window_ends_at'])} left to check out',
                style: mono(context, size: 18, weight: FontWeight.w800, color: c.accent)),
          ),
        const SizedBox(height: 4),
        Text(body, style: context.text.bodyMedium?.copyWith(color: c.muted)),
        if (action != null) ...[const SizedBox(height: 12), action],
      ]),
    );
  }
}

class _DropItem extends StatelessWidget {
  const _DropItem({required this.drop, required this.item, required this.status});
  final Json drop;
  final Json item;
  final Json status;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final i = item;
    final room = (status['limit'] as num) - (status['bought'] as num) - app.dropSkus.fold<int>(0, (n, sku) => n + app.qtyOf(sku));
    final canAdd = status['status'] == 'admitted' && status['state'] == 'live' && (i['units_left'] as num) > 0 && room > 0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(children: [
        SizedBox(
          width: 72,
          height: 88,
          child: ProductSwatch(hex: i['colour_hex'] as String?, image: i['image'] as String?, radius: 12),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(i['brand'] as String? ?? '', style: context.text.labelMedium?.copyWith(color: c.accent)),
            Text(i['title'] as String, style: context.text.titleSmall, maxLines: 2, overflow: TextOverflow.ellipsis),
            Text(i['size'] == 'Free' ? i['colour'] as String : 'Size ${i['size']} · ${i['colour']}', style: context.text.bodySmall),
            const SizedBox(height: 4),
            Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text(rupees(i['drop_price'] as num), style: mono(context, weight: FontWeight.w800)),
              Text(rupees(i['mrp'] as num),
                  style: mono(context, size: 12, color: c.muted).copyWith(decoration: TextDecoration.lineThrough)),
              Text((i['units_left'] as num) == 0 ? 'Sold out' : '${i['units_left']} left', style: context.text.bodySmall),
            ]),
          ]),
        ),
        if (app.qtyOf(i['sku_id'] as String) > 0 && app.dropSkus.contains(i['sku_id']))
          Text('${app.qtyOf(i['sku_id'] as String)} in bag', style: context.text.labelMedium)
        else
          FilledButton.tonal(
            onPressed: canAdd ? () => app.addDropPiece(drop['id'] as String, i) : null,
            child: const Text('Add'),
          ),
      ]),
    );
  }
}
