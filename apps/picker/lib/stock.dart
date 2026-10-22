import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

import 'tasks.dart' show EanTag;

// Shelves & stock (and the Inventory mode): scan an item or a shelf to see where every piece is, then move pieces,
// mark damaged ones or report extra pieces the system doesn't expect. Damage goes to the store manager to approve;
// extra pieces put the bin on the shelf-check list, so stock only changes through an approved count.

class StockTab extends StatefulWidget {
  const StockTab({super.key});

  @override
  State<StockTab> createState() => _StockTabState();
}

class _StockTabState extends State<StockTab> {
  String? _query;
  Future<List<Json>>? _items;

  void _search(String q) => setState(() {
    _query = q.trim();
    _items = api('store_stock', {'p_query': _query}).then(asList);
  });

  Future<void> _move(Json item, Json from) async {
    final r = await showDialog<(String, int)>(
      context: context,
      builder: (_) => _MoveDialog(item: item, from: from),
    );
    if (r == null || !mounted) return;
    final ok = await attempt(
      context,
      () => api('store_move_stock', {'p_sku': item['sku_id'], 'p_from': from['code'], 'p_to': r.$1, 'p_qty': r.$2}),
    );
    if (ok == null || !mounted) return;
    showNote(context, '${r.$2} moved to ${r.$1}.');
    _search(_query!);
  }

  /// What to do with the pieces on one shelf.
  Future<void> _onShelf(Json item, Json l) async {
    final c = context.colors;
    final pick = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(title: Text('${l['code']} · ${l['qty']} of ${item['title']} (${item['size']})', style: context.text.titleMedium)),
            if ((l['qty'] as num) > 0) ...[
              ListTile(
                leading: Icon(Icons.swap_horiz_rounded, color: c.accent),
                title: const Text('Move pieces'),
                onTap: () => Navigator.pop(context, 'move'),
              ),
              ListTile(
                leading: Icon(Icons.broken_image_rounded, color: c.danger),
                title: const Text('Mark damaged'),
                subtitle: const Text('Your manager approves it'),
                onTap: () => Navigator.pop(context, 'damaged'),
              ),
            ],
            ListTile(
              leading: Icon(Icons.add_box_rounded, color: c.drone),
              title: const Text('Report extra here'),
              subtitle: const Text('The bin gets counted'),
              onTap: () => Navigator.pop(context, 'extra'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted || pick == null) return;
    if (pick == 'move') return _move(item, l);
    await _report(item, shelf: '${l['code']}', damaged: pick == 'damaged', max: (l['qty'] as num).toInt());
  }

  /// Damage on a shelf, or extra pieces on one (the shelf is asked for when [shelf] is null).
  Future<void> _report(Json item, {String? shelf, required bool damaged, int? max}) async {
    final r = await showDialog<(String, int, String)>(
      context: context,
      builder: (_) => _ReportDialog(item: item, shelf: shelf, damaged: damaged, max: damaged ? max : null),
    );
    if (r == null || !mounted) return;
    final done = await attempt(
      context,
      () async => asJson(
        await api(damaged ? 'store_damage_report' : 'floor_report_excess', {
          'p_sku': item['sku_id'],
          'p_shelf': r.$1,
          'p_qty': r.$2,
          'p_note': r.$3,
        }),
      ),
    );
    if (done == null || !mounted) return;
    showNote(
      context,
      damaged
          ? '${r.$2} damaged reported as ${done['code']}. Your manager approves it.'
          : done['already_listed'] == true
          ? '${r.$1} is already on the shelf-check list.'
          : '${r.$1} is on the shelf-check list to be counted.',
    );
    _search(_query!);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text('Shelves & stock', style: context.text.headlineSmall),
        Text('Scan an item or a shelf label, or type a name.', style: context.text.bodySmall?.copyWith(color: c.muted)),
        const SizedBox(height: 12),
        ScanField(hint: 'Item, shelf or name', onScan: _search),
        const SizedBox(height: 12),
        if (_items != null)
          FutureBuilder<List<Json>>(
            future: _items,
            builder: (context, snap) {
              if (snap.hasError) return Text('${snap.error}', style: TextStyle(color: c.danger));
              final items = snap.data;
              if (items == null) return const Padding(padding: EdgeInsets.all(24), child: Loader());
              if (items.isEmpty) return MessagePanel(icon: Icons.search_off_rounded, title: 'Nothing matches $_query');
              return Column(
                children: [
                  for (final i in items) _StockCard(item: i, onShelf: (l) => _onShelf(i, l), onExtra: () => _report(i, damaged: false)),
                ],
              );
            },
          ),
      ],
    );
  }
}

class _StockCard extends StatelessWidget {
  const _StockCard({required this.item, required this.onShelf, required this.onExtra});
  final Json item;
  final void Function(Json location) onShelf;
  final VoidCallback onExtra;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 56,
            height: 72,
            child: ProductSwatch(
              hex: item['colour_hex'] as String?,
              category: item['category_slug'] as String?,
              image: item['image'] as String?,
              radius: 12,
              fit: BoxFit.contain,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${item['title']}', style: context.text.titleSmall, maxLines: 2, overflow: TextOverflow.ellipsis),
                Text('${item['size']} · ${item['colour']} · ${item['sku_code']}', style: context.text.bodySmall?.copyWith(color: c.muted)),
                EanTag(item['barcode']),
                Text('${item['available']} free of ${item['on_hand']}', style: context.text.bodySmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final l in asList(item['locations']))
                      // Packed pieces are already in a customer's bag: shown, but there's nothing to do with them here.
                      l['kind'] == 'packed'
                          ? Chip(
                              avatar: Icon(Icons.shopping_bag_rounded, size: 16, color: c.muted),
                              label: Text('In bags · ${l['qty']}', style: mono(context, size: 13, weight: FontWeight.w700)),
                            )
                          : ActionChip(
                              avatar: Icon(
                                l['flagged'] == true ? Icons.search_off_rounded : Icons.shelves,
                                size: 16,
                                color: l['flagged'] == true ? c.danger : (l['code'] == item['pick_face'] ? c.accent : c.muted),
                              ),
                              label: Text('${l['code']} · ${l['qty']}', style: mono(context, size: 13, weight: FontWeight.w700)),
                              tooltip: 'Move, mark damaged or report extra on ${l['code']}',
                              onPressed: () => onShelf(l),
                            ),
                  ],
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: onExtra,
                    icon: const Icon(Icons.add_box_outlined, size: 18),
                    label: const Text('Found extra on another shelf'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MoveDialog extends StatefulWidget {
  const _MoveDialog({required this.item, required this.from});
  final Json item, from;

  @override
  State<_MoveDialog> createState() => _MoveDialogState();
}

class _MoveDialogState extends State<_MoveDialog> {
  final _to = TextEditingController();
  late final _qty = TextEditingController(text: '${widget.from['qty']}');

  @override
  void dispose() {
    _to.dispose();
    _qty.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final max = (widget.from['qty'] as num).toInt();
    return AlertDialog(
      title: Text('Move from ${widget.from['code']}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('${widget.item['title']} · ${widget.item['size']}', style: context.text.bodySmall),
          const SizedBox(height: 12),
          TextField(
            controller: _to,
            autofocus: true,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(labelText: 'To shelf', hintText: 'Scan or type, like A-03-2'),
          ),
          TextField(
            controller: _qty,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: 'Pieces (up to $max)'),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: () {
            final n = int.tryParse(_qty.text.trim());
            if (_to.text.trim().isEmpty || n == null || n <= 0 || n > max) return;
            Navigator.pop(context, (_to.text.trim().toUpperCase(), n));
          },
          child: const Text('Move'),
        ),
      ],
    );
  }
}

class _ReportDialog extends StatefulWidget {
  const _ReportDialog({required this.item, required this.shelf, required this.damaged, this.max});
  final Json item;
  final String? shelf;
  final bool damaged;
  final int? max;

  @override
  State<_ReportDialog> createState() => _ReportDialogState();
}

class _ReportDialogState extends State<_ReportDialog> {
  late final _shelf = TextEditingController(text: widget.shelf ?? '');
  final _qty = TextEditingController(text: '1');
  final _note = TextEditingController();

  @override
  void dispose() {
    _shelf.dispose();
    _qty.dispose();
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final max = widget.max;
    return AlertDialog(
      title: Text(
        widget.damaged
            ? 'Mark damaged on ${widget.shelf}'
            : widget.shelf == null
            ? 'Report extra pieces'
            : 'Extra on ${widget.shelf}',
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('${widget.item['title']} · ${widget.item['size']} · ${widget.item['colour']}', style: context.text.bodySmall),
          const SizedBox(height: 12),
          if (widget.shelf == null)
            TextField(
              controller: _shelf,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(labelText: 'Shelf', hintText: 'Scan or type, like A-03-2'),
            ),
          TextField(
            controller: _qty,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: max == null ? 'Extra pieces' : 'Damaged pieces (up to $max)'),
          ),
          TextField(
            controller: _note,
            decoration: InputDecoration(labelText: widget.damaged ? 'What happened (optional)' : 'Where exactly (optional)'),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: () {
            final n = int.tryParse(_qty.text.trim());
            if (_shelf.text.trim().isEmpty || n == null || n <= 0 || (max != null && n > max)) return;
            Navigator.pop(context, (_shelf.text.trim().toUpperCase(), n, _note.text.trim()));
          },
          child: Text(widget.damaged ? 'Report damage' : 'Report extra'),
        ),
      ],
    );
  }
}
