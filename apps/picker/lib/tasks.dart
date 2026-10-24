import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

// Store work on the floor: rider returns, brand shipments, putaway and counts. The server keeps the task queue in step
// with the work, so each view does the work through the store's own functions and then refreshes; a finished task
// simply disappears. [onMe] takes the refreshed state.

IconData taskIcon(dynamic kind) => switch (kind) {
  'cash' => Icons.payments_rounded,
  'return' => Icons.assignment_return_rounded,
  'receiving' => Icons.local_shipping_rounded,
  'putaway' => Icons.move_to_inbox_rounded,
  _ => Icons.fact_check_rounded,
};

const _grades = {'resell': 'Resell', 'refresh': 'Steam & resell', 'back_to_brand': 'Back to brand', 'write_off': 'Write off'};

String _what(Json i) => '${i['title']} · ${i['size'] == 'Free' ? '' : '${i['size']} · '}${i['colour']}';

bool _matches(Json i, String code) {
  final c = code.trim().toUpperCase();
  return c == '${i['barcode'] ?? ''}'.toUpperCase() || c == '${i['sku_code']}'.toUpperCase();
}

/// The task on offer to a free person.
class NextTaskCard extends StatelessWidget {
  const NextTaskCard({super.key, required this.task, required this.onStart});
  final Json task;
  final VoidCallback? onStart;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: c.accent.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: c.accent.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(14)),
            child: Icon(taskIcon(task['kind']), color: c.accent, size: 26),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'NEXT TASK',
                  style: context.text.labelSmall?.copyWith(color: c.accent, letterSpacing: 1.5, fontWeight: FontWeight.w800),
                ),
                Text('${task['title']}', style: context.text.titleMedium),
                Text('${task['detail'] ?? ''}', style: context.text.bodySmall?.copyWith(color: c.muted)),
              ],
            ),
          ),
          const SizedBox(width: 10),
          FilledButton(onPressed: onStart, child: const Text('Start')),
        ],
      ),
    );
  }
}

/// The task in hand, full screen.
class TaskView extends StatelessWidget {
  const TaskView({super.key, required this.task, required this.onMe});
  final Json task;
  final void Function(Json me) onMe;

  Future<void> _release(BuildContext context) async {
    final me = await attempt(context, () async => asJson(await api('floor_task_release', {'p_task': task['id']})));
    if (me != null) onMe(me);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
          child: Row(
            children: [
              Icon(taskIcon(task['kind']), color: c.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Text('${task['title']}', style: context.text.titleLarge, overflow: TextOverflow.ellipsis),
              ),
              TextButton(onPressed: () => _release(context), child: const Text('Hand back')),
            ],
          ),
        ),
        Expanded(
          child: switch (task['kind']) {
            'cash' => _Cash(task: task, onMe: onMe),
            'putaway' => _Putaway(task: task, onMe: onMe),
            'count' => _Count(task: task, onMe: onMe),
            'receiving' => _Receive(task: task, onMe: onMe),
            _ => _Return(task: task, onMe: onMe),
          },
        ),
      ],
    );
  }
}

Future<void> _refresh(BuildContext context, void Function(Json) onMe) async {
  final me = await attempt(context, () async => asJson(await api('floor_me')));
  if (me != null) onMe(me);
}

/// Putaway: the item, how many are waiting, the bin the planogram picks; scan the bin and put them there.
class _Putaway extends StatefulWidget {
  const _Putaway({required this.task, required this.onMe});
  final Json task;
  final void Function(Json) onMe;

  @override
  State<_Putaway> createState() => _PutawayState();
}

class _PutawayState extends State<_Putaway> {
  late Future<Json?> _item = _load();
  int _qty = 0;

  Future<Json?> _load() async {
    final rows = asList(await api('store_stock', {'p_query': widget.task['code']}));
    final i = rows.where((r) => r['sku_id'] == widget.task['ref_id']).firstOrNull;
    if (i != null) {
      final waiting = asList(i['locations']).where((l) => l['code'] == 'RECEIVING').fold<num>(0, (n, l) => n + (l['qty'] as num)).toInt();
      final room = (i['putaway_room'] as num?)?.toInt();
      _qty = room != null && room < waiting ? room : waiting;
    }
    return i;
  }

  Future<void> _put(String bin) async {
    final ok = await attempt(
      context,
      () => api('store_putaway', {'p_sku': widget.task['ref_id'], 'p_shelf': bin.trim().toUpperCase(), 'p_qty': _qty}),
    );
    if (ok == null || !mounted) return;
    HapticFeedback.mediumImpact();
    showNote(context, '$_qty put on ${bin.trim().toUpperCase()}.');
    setState(() => _item = _load());
    await _refresh(context, widget.onMe);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Json?>(
    future: _item,
    builder: (context, snap) {
      if (snap.connectionState != ConnectionState.done) return const Loader();
      final i = snap.data;
      if (i == null) return const MessagePanel(icon: Icons.check_circle_outline_rounded, title: 'Nothing left to put away', body: '');
      final c = context.colors;
      final to = i['putaway_to'] == null || i['putaway_to'] == 'NONE' ? i['pick_face'] : i['putaway_to'];
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Container(
            height: 64,
            padding: const EdgeInsets.symmetric(horizontal: 18),
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), color: c.accent),
            child: Text(
              to == null ? 'Any shelf' : 'PUT ON  $to',
              style: mono(context, size: 24, weight: FontWeight.w800, color: c.onAccent),
            ),
          ),
          const SizedBox(height: 12),
          _ItemHero(item: i, trailing: '$_qty', trailingLabel: 'to put away'),
          const SizedBox(height: 12),
          Row(
            children: [
              IconButton(
                tooltip: 'One less',
                onPressed: _qty > 1 ? () => setState(() => _qty--) : null,
                icon: const Icon(Icons.remove_rounded),
              ),
              Text('$_qty pieces', style: mono(context, size: 18, weight: FontWeight.w800)),
              IconButton(tooltip: 'One more', onPressed: () => setState(() => _qty++), icon: const Icon(Icons.add_rounded)),
            ],
          ),
          // No tap-to-put button: scanning the bin label is what proves the pieces went on the right shelf.
          ScanField(hint: to == null ? 'Scan the bin you put them on' : 'Scan $to\'s label', onScan: _put),
        ],
      );
    },
  );
}

/// A blind cycle count: scan every piece on the shelf, then hand it in.
class _Count extends StatefulWidget {
  const _Count({required this.task, required this.onMe});
  final Json task;
  final void Function(Json) onMe;

  @override
  State<_Count> createState() => _CountState();
}

class _CountState extends State<_Count> {
  late final Future<Json> _count = api('floor_count_start', {'p_task': widget.task['ref_id']}).then(asJson);
  final Map<String, int> _n = {};
  String? _flash;

  Future<void> _scan(List<Json> items, String code) async {
    final hit = items.where((i) => _matches(i, code)).firstOrNull;
    if (hit == null) return _notHere(code);
    HapticFeedback.selectionClick();
    setState(() {
      _n[hit['sku_id'] as String] = (_n[hit['sku_id']] ?? 0) + 1;
      _flash = '${_what(hit)}: ${_n[hit['sku_id']]}';
    });
  }

  /// A piece that doesn't belong on this bin isn't counted. A known item can go to the manager to add as excess here.
  Future<void> _notHere(String code) async {
    HapticFeedback.heavyImpact();
    final found = await attempt(context, () async => asList(await api('store_stock', {'p_query': code})));
    if (!mounted) return;
    final item = found?.where((i) => _matches(i, code)).firstOrNull;
    final home = [
      for (final l in asList(item?['locations'] ?? []))
        if (l['kind'] != 'packed') '${l['code']}',
    ];
    final c = context.colors;
    final shelf = '${widget.task['code']}';
    var qty = 1;
    final ask = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setQty) => AlertDialog(
          icon: Icon(Icons.warning_amber_rounded, color: c.warn, size: 40),
          title: Text(item == null ? 'Unknown barcode' : 'Not on $shelf'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(code, style: mono(context, size: 18, weight: FontWeight.w800)),
              if (item != null) Text('${_what(item)}${home.isEmpty ? '' : '\nBelongs on ${home.join(', ')}'}', textAlign: TextAlign.center),
              const SizedBox(height: 12),
              Text(
                item == null ? 'This EAN isn\'t an item this store stocks. Put the piece aside and tell your manager.' : 'This EAN doesn\'t belong in this bin, so it isn\'t counted. Ask your manager to add it here as excess, or put it aside.',
                textAlign: TextAlign.center,
                style: context.text.bodyMedium?.copyWith(color: c.muted),
              ),
              if (item != null) ...[
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton.outlined(
                      onPressed: qty > 1 ? () => setQty(() => qty--) : null,
                      icon: const Icon(Icons.remove_rounded),
                      tooltip: 'One fewer',
                    ),
                    SizedBox(
                      width: 72,
                      child: Text(
                        '$qty pc',
                        textAlign: TextAlign.center,
                        style: mono(context, size: 20, weight: FontWeight.w800),
                      ),
                    ),
                    IconButton.outlined(
                      onPressed: qty < 50 ? () => setQty(() => qty++) : null,
                      icon: const Icon(Icons.add_rounded),
                      tooltip: 'One more',
                    ),
                  ],
                ),
              ],
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Put aside')),
            if (item != null) FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Ask manager to add')),
          ],
        ),
      ),
    );
    if (ask != true || item == null || !mounted) return;
    final r = await attempt(
      context,
      () async => asJson(
        await api('floor_excess_request', {
          'p_sku': item['sku_id'],
          'p_shelf': shelf,
          'p_qty': qty,
          'p_note': 'Found while counting $shelf',
        }),
      ),
    );
    if (r != null && mounted) showNote(context, 'Sent to your manager as ${r['code']}. Keep the piece on $shelf.');
  }

  Future<void> _submit(List<Json> items) async {
    final r = await attempt(
      context,
      () async => asJson(
        await api('floor_count_submit', {
          'p_task': widget.task['ref_id'],
          'p_counts': [
            for (final i in items) {'sku_id': i['sku_id'], 'qty': _n[i['sku_id']] ?? 0},
          ],
        }),
      ),
    );
    if (r == null || !mounted) return;
    final lines = asList(r['lines']);
    if (lines.isEmpty) {
      HapticFeedback.mediumImpact();
      showNote(context, 'Shelf counted. It matches.');
    } else {
      // The count was blind; now show what the system expected, so a gap makes sense instead of confusing.
      await showDialog<void>(
        context: context,
        builder: (context) {
          final c = context.colors;
          return AlertDialog(
            icon: Icon(Icons.compare_arrows_rounded, color: c.warn, size: 36),
            title: const Text('Not quite what the system expects'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final l in lines)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Expanded(child: Text('${l['title']} · ${l['size']}', maxLines: 2, overflow: TextOverflow.ellipsis)),
                        Text(
                          '${l['expected']}',
                          style: mono(context, size: 16, weight: FontWeight.w800, color: c.muted),
                        ),
                        Icon(Icons.arrow_right_alt_rounded, color: c.muted),
                        Text(
                          '${l['counted']}',
                          style: mono(context, size: 16, weight: FontWeight.w800, color: c.warn),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 8),
                Text(
                  r['status'] == 'recount'
                      ? 'System on the left, your count on the right. Someone else recounts this bin, so nothing is lost if a piece was hiding.'
                      : 'The recount differs too, so it goes to your manager to approve.',
                  style: context.text.bodySmall,
                ),
              ],
            ),
            actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
          );
        },
      );
    }
    if (mounted) widget.onMe(asJson(r['me']));
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Json>(
    future: _count,
    builder: (context, snap) {
      if (snap.hasError) return MessagePanel(icon: Icons.block_rounded, title: 'Can\'t count this shelf', body: '${snap.error}');
      final t = snap.data;
      if (t == null) return const Loader();
      final items = asList(t['items']);
      final c = context.colors;
      final expected = items.fold<int>(0, (n, i) => n + ((i['expected'] as num?) ?? 0).toInt());
      final scanned = _n.values.fold<int>(0, (n, v) => n + v);
      final done = expected > 0 && scanned >= expected;
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // Shelf and progress: how far through the shelf you are.
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              gradient: LinearGradient(colors: [(done ? c.ok : c.accent).withValues(alpha: 0.28), c.surface]),
              border: Border.all(color: (done ? c.ok : c.accent).withValues(alpha: 0.5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text('${t['shelf']}', style: mono(context, size: 30, weight: FontWeight.w800)),
                    const Spacer(),
                    Text(
                      '$scanned',
                      style: mono(context, size: 30, weight: FontWeight.w800, color: done ? c.ok : c.ink),
                    ),
                    Text(
                      ' / $expected',
                      style: mono(context, size: 20, weight: FontWeight.w700, color: c.muted),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: expected == 0 ? 0 : (scanned / expected).clamp(0.0, 1.0),
                    minHeight: 10,
                    backgroundColor: c.bg,
                    color: done ? c.ok : c.accent,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  done
                      ? 'Every expected piece is scanned. Hand it in.'
                      : 'Scan every piece on this shelf. Each item shows how many should be here.',
                  style: context.text.bodySmall,
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          ScanField(hint: 'Scan each piece', onScan: (code) => _scan(items, code)),
          if (_flash != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_flash!)),
          const SizedBox(height: 12),
          for (final i in items)
            Builder(
              builder: (context) {
                final want = ((i['expected'] as num?) ?? 0).toInt();
                final got = _n[i['sku_id']] ?? 0;
                final hue = got == want && want > 0
                    ? c.ok
                    : got > want
                    ? c.warn
                    : c.accent;
                return _Line(
                  item: i,
                  trailing: Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        '$got',
                        style: mono(context, size: 24, weight: FontWeight.w800, color: hue),
                      ),
                      Text(
                        '/$want',
                        style: mono(context, size: 15, weight: FontWeight.w700, color: c.muted),
                      ),
                    ],
                  ),
                  below: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: want == 0 ? (got > 0 ? 1 : 0) : (got / want).clamp(0.0, 1.0),
                      minHeight: 6,
                      backgroundColor: c.bg,
                      color: hue,
                    ),
                  ),
                );
              },
            ),
          const SizedBox(height: 8),
          Text('Items you didn\'t find count as none.', style: context.text.bodySmall?.copyWith(color: c.muted)),
          const SizedBox(height: 10),
          BusyButton(onPressed: () => _submit(items), child: const Text('Hand in the count')),
        ],
      );
    },
  );
}

/// Receiving a brand shipment: scan each piece, mark damaged ones, take it in.
class _Receive extends StatefulWidget {
  const _Receive({required this.task, required this.onMe});
  final Json task;
  final void Function(Json) onMe;

  @override
  State<_Receive> createState() => _ReceiveState();
}

class _ReceiveState extends State<_Receive> {
  late Future<(Json?, Json?)> _ship = _load();
  final Map<String, int> _got = {}, _bad = {};
  final _code = TextEditingController();
  String? _flash, _seal;
  bool? _sealOk; // null while the server checks it

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  /// The shipment to count; or, for a truck not let in yet, the truck at the gate (it's counted once it's in).
  Future<(Json?, Json?)> _load() async {
    final s = asList(await api('store_pending_shipments')).where((s) => s['id'] == widget.task['ref_id']).firstOrNull;
    if (s != null) return (s, null);
    return (null, asList(await api('store_inbound_radar')).where((t) => t['id'] == widget.task['ref_id']).firstOrNull);
  }

  /// Asks the server whether the scanned seal is this truck's: yes or no, never the seal itself.
  Future<void> _checkSeal(String v) async {
    setState(() {
      _seal = v.trim();
      _sealOk = null;
    });
    try {
      final ok = await api('picker_check_seal', {'p_shipment': widget.task['ref_id'], 'p_seal': v.trim()}) == true;
      if (!mounted) return;
      ok ? HapticFeedback.mediumImpact() : HapticFeedback.heavyImpact();
      setState(() => _sealOk = ok);
    } catch (e) {
      if (!mounted) return;
      showError(context, e);
      setState(() {
        _seal = null;
        _sealOk = null;
      });
    }
  }

  Future<void> _gateIn() async {
    try {
      await api('picker_gate_in_truck', {'p_shipment': widget.task['ref_id'], 'p_gating_code': _code.text.trim(), 'p_seal_barcode': _seal});
    } on ApiException catch (e) {
      // A wrong seal or code stops the picker with a warning they can't miss, then clears what was wrong.
      final (title, fix) = switch (e.code) {
        'SEAL_MISMATCH' => ('Wrong seal number', 'Scan the correct seal on this truck\'s lock to let it in.'),
        'INVALID_GATING_CODE' => ('Wrong gate code', 'Ask the driver for the gate code again and type it in.'),
        _ => ('Can\'t let this truck in', ''),
      };
      if (!mounted) return;
      HapticFeedback.heavyImpact();
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          icon: Icon(Icons.gpp_bad_rounded, color: context.colors.danger, size: 44),
          title: Text(title),
          content: Text([e.message, fix].where((s) => s.isNotEmpty).join('\n\n'), textAlign: TextAlign.center),
          actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
        ),
      );
      if (!mounted) return;
      setState(() {
        if (e.code == 'SEAL_MISMATCH') {
          _seal = null;
          _sealOk = null;
        }
        if (e.code == 'INVALID_GATING_CODE') _code.clear();
      });
      return;
    } catch (e) {
      if (mounted) showError(context, e);
      return;
    }
    if (!mounted) return;
    HapticFeedback.mediumImpact();
    showNote(context, 'Truck let in. Now count the pieces as you unpack.');
    setState(() => _ship = _load());
  }

  /// A sealed truck: the driver's gate code and an unbroken seal, scanned from the lock, let it in.
  Widget _gate(Json t) {
    final c = context.colors;
    final here = t['gating_status'] == 'arrived';
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(18)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.local_shipping_rounded, color: c.drone, size: 28),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text('${t['truck_plate']}', style: mono(context, size: 20, weight: FontWeight.w800)),
                  ),
                  StatusPill(here ? 'At the gate' : '${t['eta_minutes'] ?? '?'} min away', color: here ? c.ok : c.accent),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '${t['brand']} · ${asList(t['items']).fold<num>(0, (n, i) => n + (i['qty_expected'] as num))} pieces · '
                'driver ${t['driver_name']}',
                style: context.text.bodyMedium?.copyWith(color: c.muted),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        Text('1. Ask the driver for the gate code', style: context.text.titleSmall),
        const SizedBox(height: 8),
        TextField(
          controller: _code,
          keyboardType: TextInputType.number,
          maxLength: 6,
          style: mono(context, size: 24, weight: FontWeight.w800),
          decoration: const InputDecoration(hintText: '6-digit code', counterText: ''),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 14),
        Text('2. Scan the seal on the truck\'s lock', style: context.text.titleSmall),
        const SizedBox(height: 8),
        if (_seal == null)
          ScanField(hint: 'Scan the seal', onScan: _checkSeal)
        else
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: _SealMark(key: ValueKey('$_seal|$_sealOk'), ok: _sealOk),
            title: Text(_seal!, style: mono(context, size: 16, weight: FontWeight.w700)),
            subtitle: Text(
              switch (_sealOk) {
                null => 'Checking the seal…',
                true => 'Seal matches this truck.',
                false => 'Wrong seal. Scan the correct seal on this truck\'s lock.',
              },
              style: TextStyle(
                color: switch (_sealOk) {
                  true => c.ok,
                  false => c.danger,
                  null => c.muted,
                },
                fontWeight: FontWeight.w600,
              ),
            ),
            trailing: TextButton(
              onPressed: () => setState(() {
                _seal = null;
                _sealOk = null;
              }),
              child: const Text('Scan again'),
            ),
          ),
        const SizedBox(height: 8),
        Text('If the seal is broken, don\'t let the truck in. Call your manager.', style: context.text.bodySmall),
        const SizedBox(height: 14),
        // Grey until the gate code is typed and the server has said this seal is the truck's own.
        BusyButton(onPressed: _code.text.trim().length == 6 && _sealOk == true ? _gateIn : null, child: const Text('Let the truck in')),
      ],
    );
  }

  void _scan(List<Json> items, String code) {
    final i = items.where((i) => _matches(i, code)).firstOrNull;
    setState(() {
      if (i == null) {
        _flash = 'That isn\'t on this shipment.';
        HapticFeedback.heavyImpact();
      } else {
        _got[i['sku_id'] as String] = (_got[i['sku_id']] ?? 0) + 1;
        _flash = '${_what(i)}: ${_got[i['sku_id']]} of ${i['qty_expected']}';
        HapticFeedback.selectionClick();
      }
    });
  }

  Future<void> _take(List<Json> items) async {
    final r = await attempt(
      context,
      () => api('store_receive_shipment', {
        'p_shipment': widget.task['ref_id'],
        'p_items': [
          for (final i in items) {'sku_id': i['sku_id'], 'received': _got[i['sku_id']] ?? 0, 'damaged': _bad[i['sku_id']] ?? 0},
        ],
      }),
    );
    if (r == null || !mounted) return;
    showNote(context, 'Received. The pieces wait in Receiving for putaway.');
    await _refresh(context, widget.onMe);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<(Json?, Json?)>(
    future: _ship,
    builder: (context, snap) {
      if (snap.connectionState != ConnectionState.done) return const Loader();
      if (snap.hasError) return Text('${snap.error}');
      final (s, truck) = snap.data!;
      if (s == null && truck != null) return _gate(truck);
      if (s == null) return const MessagePanel(icon: Icons.check_circle_outline_rounded, title: 'Already received', body: '');
      final items = asList(s['items']);
      final c = context.colors;
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            '${s['brand']} · ${items.fold<num>(0, (n, i) => n + (i['qty_expected'] as num))} pieces expected',
            style: context.text.bodyMedium?.copyWith(color: c.muted),
          ),
          const SizedBox(height: 10),
          ScanField(hint: 'Scan each piece as you unpack', onScan: (code) => _scan(items, code)),
          if (_flash != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_flash!)),
          const SizedBox(height: 12),
          for (final i in items)
            _Line(
              item: i,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('${_got[i['sku_id']] ?? 0}/${i['qty_expected']}', style: mono(context, size: 16, weight: FontWeight.w800)),
                  IconButton(
                    tooltip: 'One damaged',
                    onPressed: () => setState(() => _bad[i['sku_id'] as String] = (_bad[i['sku_id']] ?? 0) + 1),
                    icon: Icon(Icons.broken_image_outlined, color: (_bad[i['sku_id']] ?? 0) > 0 ? c.danger : c.muted),
                  ),
                  if ((_bad[i['sku_id']] ?? 0) > 0) Text('${_bad[i['sku_id']]}', style: mono(context, color: c.danger)),
                ],
              ),
            ),
          const SizedBox(height: 10),
          BusyButton(
            // Nothing counted means nothing to take in.
            onPressed: items.every((i) => (_got[i['sku_id']] ?? 0) == 0) ? null : () => _take(items),
            child: const Text('Take in the shipment'),
          ),
        ],
      );
    },
  );
}

/// Cash from a rider back at the store, counted blind: the picker isn't told the amount, so the count is a real check.
class _Cash extends StatefulWidget {
  const _Cash({required this.task, required this.onMe});
  final Json task;
  final void Function(Json) onMe;

  @override
  State<_Cash> createState() => _CashState();
}

class _CashState extends State<_Cash> {
  final _amount = TextEditingController();

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    final rs = double.tryParse(_amount.text.trim());
    if (rs == null || rs <= 0) {
      showNote(context, 'Enter the rupees you counted.');
      return;
    }
    final r = await attempt(
      context,
      () async => asJson(await api('floor_cash_collect', {'p_task': widget.task['id'], 'p_amount': (rs * 100).round()})),
    );
    if (r == null || !mounted) return;
    final short = r['short'] as num;
    HapticFeedback.mediumImpact();
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(
          short > 0 ? Icons.report_rounded : Icons.check_circle_rounded,
          size: 40,
          color: short > 0 ? context.colors.danger : context.colors.ok,
        ),
        title: Text(short > 0 ? '${rupees(short)} short' : '${rupees(r['collected'] as num)} collected'),
        content: Text(
          short > 0
              ? '${rupees(r['collected'] as num)} recorded. The rider still holds ${rupees(short)}, and your managers have been told.'
              : 'It matches. Put it in the cash box.',
        ),
        actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
      ),
    );
    widget.onMe(asJson(r['me']));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text('${widget.task['detail']}', style: context.text.bodyMedium?.copyWith(color: c.muted)),
        const SizedBox(height: 16),
        TextField(
          controller: _amount,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}'))],
          style: mono(context, size: 32, weight: FontWeight.w800),
          decoration: const InputDecoration(prefixText: '₹ ', labelText: 'Cash you counted'),
          onSubmitted: (_) => _confirm(),
        ),
        const SizedBox(height: 8),
        Text(
          'Count notes and coins with the rider watching. Only what you count is taken off what they hold.',
          style: context.text.bodySmall?.copyWith(color: c.muted),
        ),
        const SizedBox(height: 16),
        BusyButton(onPressed: _confirm, child: const Text('Confirm cash')),
      ],
    );
  }
}

/// A rider return: grade every piece; resell ones go to putaway.
class _Return extends StatefulWidget {
  const _Return({required this.task, required this.onMe});
  final Json task;
  final void Function(Json) onMe;

  @override
  State<_Return> createState() => _ReturnState();
}

class _ReturnState extends State<_Return> {
  late final Future<Json?> _ret = api('store_pending_returns')
      .then((r) => asList(r).where((x) => x['id'] == widget.task['ref_id']).firstOrNull);
  final Map<String, String> _grade = {};

  Future<void> _save(List<Json> items) async {
    final r = await attempt(
      context,
      () => api('store_receive_return', {
        'p_return': widget.task['ref_id'],
        'p_grades': [
          for (final i in items) {'return_item_id': i['id'], 'grade': _grade[i['id']]},
        ],
      }),
    );
    if (r == null || !mounted) return;
    showNote(context, 'Return taken in. Resell pieces wait in Receiving for putaway.');
    await _refresh(context, widget.onMe);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Json?>(
    future: _ret,
    builder: (context, snap) {
      if (snap.connectionState != ConnectionState.done) return const Loader();
      final r = snap.data;
      if (r == null) return const MessagePanel(icon: Icons.check_circle_outline_rounded, title: 'Already taken in', body: '');
      final items = asList(r['items']);
      final c = context.colors;
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('${r['order_no']} · ${r['reason']}', style: context.text.bodyMedium?.copyWith(color: c.muted)),
          const SizedBox(height: 12),
          for (final i in items) ...[
            _Line(
              item: i,
              trailing: Text('× ${i['qty']}', style: mono(context, weight: FontWeight.w800)),
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final g in _grades.entries)
                  ChoiceChip(
                    label: Text(g.value),
                    selected: _grade[i['id']] == g.key,
                    onSelected: (_) => setState(() => _grade[i['id'] as String] = g.key),
                  ),
              ],
            ),
            const SizedBox(height: 12),
          ],
          BusyButton(
            onPressed: items.every((i) => _grade[i['id']] != null) ? () => _save(items) : null,
            child: const Text('Take in the return'),
          ),
        ],
      );
    },
  );
}

class _ItemHero extends StatelessWidget {
  const _ItemHero({required this.item, required this.trailing, required this.trailingLabel});
  final Json item;
  final String trailing, trailingLabel;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(22)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            child: SizedBox(
              height: 240,
              child: ProductSwatch(
                hex: item['colour_hex'] as String?,
                category: item['category_slug'] as String?,
                image: item['image'] as String?,
                radius: 18,
                fit: BoxFit.contain,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${item['title']}', style: context.text.titleLarge),
                      Text(
                        '${item['size']} · ${item['colour']} · ${item['sku_code']}',
                        style: context.text.bodySmall?.copyWith(color: c.muted),
                      ),
                      EanTag(item['barcode']),
                    ],
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(trailing, style: mono(context, size: 26, weight: FontWeight.w800)),
                    Text(trailingLabel, style: context.text.labelSmall?.copyWith(color: c.muted)),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// An item's EAN, big enough to match by eye or type in when a label won't scan.
class EanTag extends StatelessWidget {
  const EanTag(this.barcode, {super.key});
  final dynamic barcode;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (barcode == null || '$barcode'.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(8)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.barcode_reader, size: 14, color: c.muted),
          const SizedBox(width: 6),
          Text('$barcode', style: mono(context, size: 13, weight: FontWeight.w700)),
        ],
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line({required this.item, required this.trailing, this.below});
  final Json item;
  final Widget trailing;

  /// Shown under the row, e.g. a count's progress bar.
  final Widget? below;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(18)),
      child: Column(
        children: [
          Row(
            children: [
              SizedBox(
                width: 56,
                height: 70,
                child: ProductSwatch(hex: item['colour_hex'] as String?, image: item['image'] as String?, radius: 12, fit: BoxFit.contain),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${item['title']}', style: context.text.titleSmall, maxLines: 2, overflow: TextOverflow.ellipsis),
                    Text(
                      '${item['size']} · ${item['colour']} · ${item['sku_code']}',
                      style: context.text.bodySmall?.copyWith(color: c.muted),
                    ),
                    EanTag(item['barcode']),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              trailing,
            ],
          ),
          if (below != null) ...[const SizedBox(height: 10), below!],
        ],
      ),
    );
  }
}

/// The seal's verdict: a green tick that springs in when it matches, a red cross that shakes when it doesn't.
class _SealMark extends StatelessWidget {
  const _SealMark({super.key, required this.ok});
  final bool? ok;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (ok == null) {
      return const SizedBox(
        width: 40,
        height: 40,
        child: Padding(padding: EdgeInsets.all(8), child: CircularProgressIndicator(strokeWidth: 3)),
      );
    }
    final hue = ok! ? c.ok : c.danger;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: ok! ? 700 : 600),
      curve: ok! ? Curves.elasticOut : Curves.linear,
      builder: (context, t, child) => Transform.translate(
        offset: Offset(ok! ? 0 : math.sin(t * math.pi * 6) * 8 * (1 - t), 0),
        child: Transform.scale(scale: ok! ? t : 1, child: child),
      ),
      child: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: hue.withValues(alpha: 0.18),
          boxShadow: [BoxShadow(color: hue.withValues(alpha: 0.45), blurRadius: 14)],
        ),
        child: Icon(ok! ? Icons.check_rounded : Icons.close_rounded, color: hue, size: 28),
      ),
    );
  }
}
