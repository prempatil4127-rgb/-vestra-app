import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'bag.dart';
import 'shop.dart';

/// "Complete the look" on a product page: the pieces styled with this one, ticked, their total, and one button that
/// adds the ticked pieces to the bag.
class CompleteTheLook extends StatefulWidget {
  const CompleteTheLook({super.key, required this.look, required this.current});
  final Json look; // id, title, product_ids
  final String current; // the product page's own piece, listed first as "This item"

  @override
  State<CompleteTheLook> createState() => _CompleteTheLookState();
}

class _CompleteTheLookState extends State<CompleteTheLook> {
  late final List<String> _ids = [
    widget.current,
    for (final i in widget.look['product_ids'] as List) if (i != widget.current) i as String,
  ];
  late final Future<List<Json>> _pieces = api('browse', {'p_store': app.storeId, 'p_ids': _ids, 'p_limit': _ids.length})
      .then((r) => asList(r)..sort((a, b) => _ids.indexOf(a['id'] as String).compareTo(_ids.indexOf(b['id'] as String))));
  Set<String>? _ticked; // starts as every piece in stock

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: _pieces,
        builder: (context, s) {
          final pieces = s.data ?? const <Json>[];
          if (pieces.length < 2) return const SizedBox.shrink();
          final c = context.colors;
          final ticked = _ticked ??= {for (final p in pieces) if (p['in_stock'] == true) p['id'] as String};
          final picked = [for (final p in pieces) if (ticked.contains(p['id'])) p];
          final total = picked.fold<num>(0, (t, p) => t + (p['price'] as num));
          final mrp = picked.fold<num>(0, (t, p) => t + ((p['mrp'] as num?) ?? (p['price'] as num)));
          return Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 24),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Complete the look', style: editorial(context, size: 26)),
                  Text('Styled together in "${widget.look['title']}"', style: context.text.bodySmall),
                ]),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: 236,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: pieces.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 10),
                  itemBuilder: (context, i) {
                    final p = pieces[i];
                    final id = p['id'] as String;
                    return _TickCard(
                      piece: p,
                      ticked: ticked.contains(id),
                      isThis: id == widget.current,
                      onTap: p['in_stock'] != true
                          ? null
                          : () => setState(() => ticked.contains(id) ? ticked.remove(id) : ticked.add(id)),
                    );
                  },
                ),
              ),
              const SizedBox(height: 14),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(children: [
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('${picked.length} piece${picked.length == 1 ? '' : 's'}', style: context.text.bodySmall),
                      PriceTag(price: total, mrp: mrp > total ? mrp : null),
                    ]),
                  ),
                  FilledButton.icon(
                    onPressed: picked.isEmpty ? null : () => showBuyLookSheet(context, [for (final p in picked) p['id'] as String]),
                    icon: const Icon(Icons.shopping_bag_outlined, size: 18),
                    label: Text(picked.isEmpty ? 'Tick a piece' : 'Add ${picked.length} to bag'),
                  ),
                ]),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                child: Divider(color: c.line, height: 1),
              ),
            ]),
          );
        },
      );
}

class _TickCard extends StatelessWidget {
  const _TickCard({required this.piece, required this.ticked, required this.isThis, required this.onTap});
  final Json piece;
  final bool ticked;
  final bool isThis;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final inStock = piece['in_stock'] == true;
    return Semantics(
      checked: ticked,
      label: '${piece['title']}${inStock ? '' : ', sold out'}',
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: SizedBox(
          width: 136,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Stack(fit: StackFit.expand, children: [
                  ProductSwatch(
                      hex: piece['colour_hex'] as String?, category: piece['category'] as String?, image: piece['image'] as String?, radius: 0),
                  if (!inStock) ColoredBox(color: c.surface.withValues(alpha: 0.6), child: Center(child: StatusPill('Sold out', color: c.ink))),
                  if (isThis)
                    Positioned(
                      left: 0,
                      top: 8,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(8, 3, 10, 3),
                        decoration: BoxDecoration(color: c.ink, borderRadius: const BorderRadius.horizontal(right: Radius.circular(6))),
                        child: Text('This item', style: context.text.labelSmall?.copyWith(color: c.surface)),
                      ),
                    ),
                  if (inStock)
                    Positioned(
                      right: 6,
                      top: 6,
                      child: Icon(ticked ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded,
                          color: ticked ? c.accent : c.surface, size: 26),
                    ),
                ]),
              ),
            ),
            const SizedBox(height: 6),
            Text(piece['title'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.labelLarge),
            Text(rupees(piece['price'] as num), style: mono(context, size: 13, weight: FontWeight.w700)),
          ]),
        ),
      ),
    );
  }
}

/// Picks a size (and colour) for each piece, then adds them all to the bag in one go.
Future<void> showBuyLookSheet(BuildContext context, List<String> ids) => showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _BuySheet(ids: ids),
    );

class _BuySheet extends StatefulWidget {
  const _BuySheet({required this.ids});
  final List<String> ids;

  @override
  State<_BuySheet> createState() => _BuySheetState();
}

class _BuySheetState extends State<_BuySheet> {
  late final Future<List<(Json, SkuSelection)>> _pieces = Future.wait([
    for (final id in widget.ids) api('product_detail', {'p_product': id, 'p_store': app.storeId}).then(asJson),
  ]).then((all) => [for (final p in all) (p, SkuSelection(p))]);

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.85),
        child: SafeArea(
          child: FutureBuilder(
            future: _pieces,
            builder: (context, s) {
              if (s.hasError) {
                return const MessagePanel(icon: Icons.wifi_off_rounded, title: 'Couldn\'t load the pieces', body: 'Check your internet and try again.');
              }
              if (!s.hasData) return const SizedBox(height: 200, child: Center(child: CircularProgressIndicator()));
              final all = s.data!;
              // Pieces with nothing left at this store can't be added; say so instead of blocking the rest.
              final gone = [for (final (p, sel) in all) if (sel.skus.every((k) => (k['available'] as num) == 0)) p];
              final pieces = [for (final x in all) if (!gone.contains(x.$1)) x];
              final waiting = [for (final (p, sel) in pieces) if (sel.addLabel().$2 == null) p];
              final total = pieces.fold<num>(0, (t, x) => t + ((x.$2.selected ?? x.$2.sizes.first)['price'] as num));
              return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text('Pick your sizes', style: context.text.titleLarge),
                ),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                    itemCount: pieces.length,
                    separatorBuilder: (_, _) => const Divider(height: 28),
                    itemBuilder: (context, i) {
                      final (p, sel) = pieces[i];
                      final shown = sel.selected ?? sel.sizes.first;
                      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          SizedBox(
                            width: 52,
                            height: 64,
                            child: ProductSwatch(
                              hex: shown['colour_hex'] as String?,
                              category: p['category_slug'] as String?,
                              image: (p['images'] as List).firstOrNull as String?,
                              radius: 8,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(p['title'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
                              Text(p['brand'] as String, style: context.text.bodySmall),
                              PriceTag(price: shown['price'] as num, mrp: shown['mrp'] as num, size: 14),
                            ]),
                          ),
                        ]),
                        if (!sel.oneSize || sel.colours.length > 1) ...[
                          const SizedBox(height: 10),
                          SkuPicker(product: p, selection: sel, onChanged: () => setState(() {})),
                        ],
                      ]);
                    },
                  ),
                ),
                if (gone.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text('Sold out at your store: ${gone.map((p) => p['title']).join(', ')}.', style: context.text.bodySmall),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: pieces.isEmpty || waiting.isNotEmpty
                          ? null
                          : () {
                              for (final (p, sel) in pieces) {
                                putInBag(p, sel.addLabel().$2!);
                              }
                              // Taken before the sheet closes: its context goes with it.
                              final nav = Navigator.of(context);
                              final messenger = ScaffoldMessenger.of(context);
                              nav.pop();
                              messenger
                                ..hideCurrentSnackBar()
                                ..showSnackBar(SnackBar(
                                  content: Text('Added ${pieces.length} piece${pieces.length == 1 ? '' : 's'} to your bag'),
                                  action: SnackBarAction(
                                    label: 'View bag',
                                    onPressed: () => nav.push(MaterialPageRoute(builder: (_) => const BagScreen())),
                                  ),
                                ));
                            },
                      child: Text(waiting.isNotEmpty
                          ? 'Choose a size for ${waiting.first['title']}'
                          : 'Add ${pieces.length} to bag · ${rupees(total)}'),
                    ),
                  ),
                ),
              ]);
            },
          ),
        ),
      );
}
