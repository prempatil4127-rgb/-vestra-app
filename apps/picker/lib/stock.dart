import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

// Shelves & stock: scan an item or a shelf to see where every piece is, and move pieces between shelves. Put-away and
// counts come as floor tasks; managing shelves and labels stays in Store Console.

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
                children: [for (final i in items) _StockCard(item: i, onMove: (l) => _move(i, l))],
              );
            },
          ),
      ],
    );
  }
}

class _StockCard extends StatelessWidget {
  const _StockCard({required this.item, required this.onMove});
  final Json item;
  final void Function(Json location) onMove;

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
              radius: 10,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${item['title']}', style: context.text.titleSmall, maxLines: 2, overflow: TextOverflow.ellipsis),
                Text('${item['size']} · ${item['colour']} · ${item['sku_code']}', style: context.text.bodySmall?.copyWith(color: c.muted)),
                Text('${item['available']} free of ${item['on_hand']}', style: context.text.bodySmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final l in asList(item['locations']))
                      ActionChip(
                        avatar: Icon(
                          l['flagged'] == true ? Icons.search_off_rounded : Icons.shelves,
                          size: 16,
                          color: l['flagged'] == true ? c.danger : (l['code'] == item['pick_face'] ? c.accent : c.muted),
                        ),
                        label: Text('${l['code']} · ${l['qty']}', style: mono(context, size: 13, weight: FontWeight.w700)),
                        tooltip: 'Move pieces off ${l['code']}',
                        // Packed pieces belong to an order, so they don't move from here.
                        onPressed: l['kind'] == 'packed' || (l['qty'] as num) <= 0 ? null : () => onMove(l),
                      ),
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
  Widget build(BuildContext context) {
    final max = (widget.from['qty'] as num).toInt();
    return AlertDialog(
      title: Text('Move from ${widget.from['code']}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('${widget.item['title']} · ${widget.item['size']}', style: context.text.bodySmall),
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
