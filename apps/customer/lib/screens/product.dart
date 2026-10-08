import 'package:flutter/material.dart';
import 'package:vetsra_core/vetsra_core.dart';

import '../state.dart';
import 'bag.dart';

class ProductScreen extends StatelessWidget {
  const ProductScreen({super.key, required this.id});
  final String id;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(),
        body: Live<Json>(
          load: () async => asJson(await api('product_detail', {'p_product': id, 'p_store': app.storeId})),
          builder: (context, p, _) => _ProductBody(product: p),
        ),
      );
}

class _ProductBody extends StatefulWidget {
  const _ProductBody({required this.product});
  final Json product;

  @override
  State<_ProductBody> createState() => _ProductBodyState();
}

class _ProductBodyState extends State<_ProductBody> {
  late final List<Json> _skus = asList(widget.product['skus']);
  late String _colour = (_skus.where((s) => (s['available'] as num) > 0).firstOrNull ?? _skus.first)['colour'] as String;
  String? _size;

  List<String> get _colours => {for (final s in _skus) s['colour'] as String}.toList();
  List<Json> get _sizes => _skus.where((s) => s['colour'] == _colour).toList();
  Json? get _selected => _sizes.where((s) => s['size'] == _size).firstOrNull;
  bool get _oneSize => _sizes.length == 1 && _sizes.first['size'] == 'Free';

  @override
  void initState() {
    super.initState();
    if (_oneSize) _size = 'Free';
  }

  void _add() {
    final sku = _selected!;
    final p = widget.product;
    app.add({
      'id': p['id'],
      'title': p['title'],
      'brand': p['brand'],
      'category': p['category_slug'],
      'image': (p['images'] as List).firstOrNull,
    }, sku);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text('Added ${p['title']} (${sku['size'] == 'Free' ? sku['colour'] : 'size ${sku['size']}'})'),
        duration: const Duration(seconds: 3),
        action: SnackBarAction(
          label: 'View bag',
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BagScreen())),
        ),
      ));
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.product;
    final c = context.colors;
    final shown = _selected ?? _sizes.first;
    final allSoldOut = _skus.every((s) => (s['available'] as num) == 0);
    final address = app.address;
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), children: [
          AspectRatio(
            aspectRatio: 1,
            child: Hero(
              tag: 'product-${p['id']}',
              child: ProductSwatch(
                hex: shown['colour_hex'] as String?,
                category: p['category_slug'] as String?,
                image: (p['images'] as List).firstOrNull as String?,
                radius: 20,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(p['brand'] as String, style: context.text.titleSmall?.copyWith(color: c.muted)),
          const SizedBox(height: 2),
          Text(p['title'] as String, style: context.text.headlineSmall),
          const SizedBox(height: 8),
          PriceTag(price: shown['price'] as num, mrp: shown['mrp'] as num, size: 18),
          Text('Inclusive of all taxes', style: context.text.bodySmall),
          if (_colours.length > 1 || !_oneSize) ...[
            const SizedBox(height: 20),
            SectionLabel(_oneSize ? 'Shade · $_colour' : 'Colour · $_colour'),
            const SizedBox(height: 10),
            Wrap(spacing: 10, runSpacing: 10, children: [
              for (final col in _colours)
                Tooltip(
                  message: col,
                  child: InkResponse(
                    onTap: () => setState(() {
                      _colour = col;
                      _size = _oneSize ? 'Free' : null;
                    }),
                    child: Container(
                      width: 40,
                      height: 40,
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: col == _colour ? c.ink : c.line, width: col == _colour ? 2 : 1),
                      ),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: hexColor(_skus.firstWhere((s) => s['colour'] == col)['colour_hex'] as String?),
                        ),
                      ),
                    ),
                  ),
                ),
            ]),
          ],
          if (!_oneSize) ...[
            const SizedBox(height: 20),
            Row(children: [
              const SectionLabel('Size'),
              const Spacer(),
              TextButton(onPressed: () => _sizeGuide(context, p), child: const Text('Size guide')),
            ]),
            Wrap(spacing: 10, runSpacing: 10, children: [
              for (final s in _sizes) _SizeChip(sku: s, selected: s['size'] == _size, onTap: () => setState(() => _size = s['size'] as String)),
            ]),
          ],
          if (_selected != null && (_selected!['available'] as num) > 0 && (_selected!['available'] as num) <= 2) ...[
            const SizedBox(height: 10),
            Text('Only ${_selected!['available']} left at your store', style: context.text.bodySmall?.copyWith(color: c.warn, fontWeight: FontWeight.w700)),
          ],
          const SizedBox(height: 20),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
            child: Column(children: [
              _Promise(icon: Icons.bolt_rounded, text: 'Arrives in about ${address?['eta_min']} min from ${address?['store_name']}'),
              if (!(p['category_slug'] as String).startsWith('beauty'))
                const _Promise(icon: Icons.checkroom_rounded, text: 'Try it on at the door. Pay only for what you keep.'),
              const _Promise(icon: Icons.replay_rounded, text: 'Return within 24 hours of delivery'),
            ]),
          ),
          if (p['description'] != null) ...[
            const SizedBox(height: 20),
            const SectionLabel('Details'),
            const SizedBox(height: 6),
            Text(p['description'] as String, style: context.text.bodyMedium),
          ],
          if (p['fabric'] != null) ...[
            const SizedBox(height: 12),
            Text('Fabric: ${p['fabric']}', style: context.text.bodyMedium),
          ],
          if ((p['occasions'] as List).isNotEmpty) ...[
            const SizedBox(height: 14),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final o in p['occasions'] as List) StatusPill(humanize(o as String), color: c.muted),
            ]),
          ],
        ]),
      ),
      SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: ListenableBuilder(
            listenable: app,
            builder: (context, _) {
              final inBag = _selected == null ? 0 : app.qtyOf(_selected!['id'] as String);
              final available = (_selected?['available'] as num?)?.toInt() ?? 0;
              final String label;
              VoidCallback? action;
              if (allSoldOut) {
                label = 'Sold out at your store';
              } else if (_selected == null) {
                label = 'Choose a size';
              } else if (available == 0) {
                label = 'This size is sold out';
              } else if (inBag >= available || inBag >= 5) {
                label = 'All available pieces are in your bag';
              } else {
                label = inBag > 0 ? 'Add another · $inBag in bag' : 'Add to bag';
                action = _add;
              }
              return Row(children: [
                Expanded(child: FilledButton(onPressed: action, child: Text(label))),
                if (app.bagCount > 0) ...[
                  const SizedBox(width: 10),
                  SizedBox(
                    height: 52,
                    child: OutlinedButton(
                      onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BagScreen())),
                      child: Badge(label: Text('${app.bagCount}'), child: const Icon(Icons.shopping_bag_outlined)),
                    ),
                  ),
                ],
              ]);
            },
          ),
        ),
      ),
    ]);
  }

  void _sizeGuide(BuildContext context, Json p) {
    final men = p['gender'] == 'men';
    final rows = men
        ? const [['S', '36', '30'], ['M', '38–40', '32'], ['L', '42', '34'], ['XL', '44', '36']]
        : const [['XS', '32', '26'], ['S', '34', '28'], ['M', '36', '30'], ['L', '38', '32'], ['XL', '40', '34']];
    showModalBottomSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Size guide', style: context.text.titleLarge),
            const SizedBox(height: 4),
            Text('Body measurements in inches. Not sure? Order two sizes with try at the door.',
                style: context.text.bodySmall),
            const SizedBox(height: 12),
            Table(
              border: TableBorder(horizontalInside: BorderSide(color: context.colors.line)),
              children: [
                for (final r in [['Size', men ? 'Chest' : 'Bust', 'Waist'], ...rows])
                  TableRow(children: [
                    for (final cell in r)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Text(cell, style: r.first == 'Size' ? context.text.labelSmall : mono(context)),
                      ),
                  ]),
              ],
            ),
          ]),
        ),
      ),
    );
  }
}

class _SizeChip extends StatelessWidget {
  const _SizeChip({required this.sku, required this.selected, required this.onTap});
  final Json sku;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final out = (sku['available'] as num) == 0;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: out ? null : onTap,
      child: Container(
        constraints: const BoxConstraints(minWidth: 56),
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        decoration: BoxDecoration(
          color: selected ? c.ink : c.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: selected ? c.ink : c.line, width: 1.5),
        ),
        child: Center(
          widthFactor: 1,
          child: Text(
            sku['size'] as String,
            style: context.text.titleSmall?.copyWith(
              color: selected ? c.bg : (out ? c.muted : c.ink),
              decoration: out ? TextDecoration.lineThrough : null,
            ),
          ),
        ),
      ),
    );
  }
}

class _Promise extends StatelessWidget {
  const _Promise({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(children: [
          Icon(icon, size: 20, color: context.colors.accent),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: context.text.bodyMedium)),
        ]),
      );
}

