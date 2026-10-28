import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'bag.dart';
import 'effects.dart';
import 'home.dart';
import 'product.dart';

// Shared shopping pieces: product cards, the size/colour picker, category pages, coupons, the bag bar.

const productGridDelegate = SliverGridDelegateWithMaxCrossAxisExtent(
  maxCrossAxisExtent: 220,
  mainAxisSpacing: 12,
  crossAxisSpacing: 12,
  childAspectRatio: 0.56,
);

IconData sectionIcon(String? slug) => switch (slug) {
      null => Icons.auto_awesome_rounded,
      'women' => Icons.woman_rounded,
      'men' => Icons.man_rounded,
      'beauty' => Icons.face_retouching_natural_rounded,
      'home' => Icons.chair_rounded,
      _ => Icons.category_rounded,
    };

Color sectionHue(BuildContext context, String? slug) => switch (slug) {
      'men' => const Color(0xFF2E5AAC),
      'beauty' => const Color(0xFF9C3D6B),
      'home' => const Color(0xFF1F7A5C),
      _ => context.colors.accent,
    };

/// Clothes get sizes, a size guide and try at the door; beauty and home decor don't.
bool isApparel(String? categorySlug) => RegExp(r'^(women|men)-').hasMatch(categorySlug ?? '');

void openProduct(BuildContext context, String id) =>
    Navigator.push(context, MaterialPageRoute(builder: (_) => ProductScreen(id: id)));

/// Opens the category page for a section ("women"), one of its categories ("women-dresses") or a sub-category
/// ("women-dresses-maxi").
void openCategory(BuildContext context, String slug) {
  for (final s in app.sections) {
    for (final k in [s, ...asList(s['children'])]) {
      final inside = k == s ? null : asList(k['children']).where((g) => g['slug'] == slug).firstOrNull;
      if (k['slug'] == slug || inside != null) {
        Navigator.push(
            context,
            MaterialPageRoute(
                builder: (_) =>
                    CategoryScreen(section: s, initial: k == s ? null : k['slug'] as String, sub: inside?['slug'] as String?)));
        return;
      }
    }
  }
}

void applyCoupon(BuildContext context, String code) {
  app.useCoupon(code);
  showNote(context, '$code will be applied in your bag.');
}

// Product card ---------------------------------------------------------------------

class ProductCard extends StatelessWidget {
  const ProductCard({super.key, required this.product});
  final Json product;

  @override
  Widget build(BuildContext context) {
    final p = product;
    final c = context.colors;
    final inStock = p['in_stock'] == true;
    final price = p['price'] as num;
    final mrp = p['mrp'] as num?;
    final off = mrp == null ? 0 : percentOff(price, mrp);
    final radius = BorderRadius.circular(18);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 16, offset: const Offset(0, 6))],
      ),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(borderRadius: radius, side: BorderSide(color: c.line.withValues(alpha: 0.7))),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => openProduct(context, p['id'] as String),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            // The photo takes whatever height the grid gives; the text block below is fixed.
            Expanded(
              child: Stack(fit: StackFit.expand, children: [
                Hero(
                  tag: 'product-${p['id']}',
                  child: ProductSwatch(
                      hex: p['colour_hex'] as String?, category: p['category'] as String?, image: p['image'] as String?, radius: 0),
                ),
                if (!inStock)
                  ColoredBox(
                    color: c.surface.withValues(alpha: 0.6),
                    child: Center(child: StatusPill('Sold out', color: c.ink)),
                  )
                else ...[
                  if (off > 0)
                    Positioned(left: 0, top: 10, child: _Ribbon('$off% OFF', color: sectionHue(context, null)))
                  else if (p['is_new'] == true)
                    Positioned(left: 0, top: 10, child: _Ribbon('NEW', color: c.ink)),
                  Positioned(right: 8, bottom: 8, child: _AddButton(product: p)),
                ],
                Positioned(right: 4, top: 4, child: WishHeart(product: p['id'] as String)),
              ]),
            ),
            SizedBox(
              height: p['best'] == null ? 112 : 128,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (app.address != null)
                    // Only Express items come in the quick time; the rest take the store's catalogue time.
                    Builder(builder: (context) {
                      final express = p['is_express'] == true;
                      final tone = express ? c.ok : c.muted;
                      return Container(
                        padding: const EdgeInsets.fromLTRB(3, 1, 6, 1),
                        decoration: BoxDecoration(color: tone.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(6)),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(express ? Icons.bolt_rounded : Icons.schedule_rounded, size: 13, color: tone),
                          Text('${app.address![express ? 'eta_min' : 'catalog_eta_min'] ?? app.address!['eta_min']} MINS',
                              style: context.text.labelSmall?.copyWith(color: tone, fontSize: 10, letterSpacing: 0.4)),
                        ]),
                      );
                    }),
                  const SizedBox(height: 2),
                  Text(p['title'] as String,
                      maxLines: 2, overflow: TextOverflow.ellipsis, style: context.text.titleSmall?.copyWith(height: 1.2)),
                  Text(p['brand'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.bodySmall),
                  const Spacer(),
                  Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 6, children: [
                    Text(rupees(price), style: mono(context, size: 14, weight: FontWeight.w700)),
                    if (off > 0)
                      Text(rupees(mrp), style: mono(context, size: 12, color: c.muted).copyWith(decoration: TextDecoration.lineThrough)),
                  ]),
                  // The price the shopper really pays with the best coupon they can use on this item.
                  if (p['best'] case final Json best)
                    Text.rich(
                      TextSpan(children: [
                        TextSpan(text: 'Best ${rupees(best['price'] as num)}', style: const TextStyle(fontWeight: FontWeight.w800)),
                        TextSpan(text: ' · ${best['code']}', style: const TextStyle(fontSize: 10)),
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.labelSmall?.copyWith(color: c.ok),
                    ),
                ]),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The wishlist heart: on cards and on the product page.
class WishHeart extends StatefulWidget {
  const WishHeart({super.key, required this.product, this.size = 20});
  final String product;
  final double size;

  @override
  State<WishHeart> createState() => _WishHeartState();
}

class _WishHeartState extends State<WishHeart> {
  int _bursts = 0; // bumped on each new heart, so the pop plays for a tap and not when a screen opens

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final on = app.isWished(widget.product);
          final c = context.colors;
          return TweenAnimationBuilder<double>(
            key: ValueKey(_bursts),
            tween: Tween(begin: _bursts == 0 ? 1 : 0, end: 1),
            duration: const Duration(milliseconds: 520),
            builder: (context, t, icon) => Stack(clipBehavior: Clip.none, alignment: Alignment.center, children: [
              if (on) Positioned.fill(child: HeartBurst(t: t, radius: widget.size)),
              Transform.scale(scale: on ? 1 + 0.35 * math.sin(math.pi * t) : 1, child: icon),
            ]),
            child: IconButton(
              tooltip: on ? 'Remove from wishlist' : 'Save to wishlist',
              visualDensity: VisualDensity.compact,
              style: IconButton.styleFrom(backgroundColor: c.surface.withValues(alpha: 0.85)),
              onPressed: () {
                if (!on) setState(() => _bursts++);
                attempt(context, () => app.toggleWish(widget.product));
              },
              icon: Icon(on ? Icons.favorite_rounded : Icons.favorite_border_rounded, size: widget.size, color: on ? c.accent : c.ink),
            ),
          );
        },
      );
}

class _Ribbon extends StatelessWidget {
  const _Ribbon(this.text, {required this.color});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.fromLTRB(8, 3, 10, 3),
        decoration: BoxDecoration(color: color, borderRadius: const BorderRadius.horizontal(right: Radius.circular(8))),
        child: Text(text, style: context.text.labelSmall?.copyWith(color: Colors.white, fontSize: 10, letterSpacing: 0.4)),
      );
}

/// ADD on a card. One-size items go straight into the bag; anything with a choice opens the quick picker.
class _AddButton extends StatefulWidget {
  const _AddButton({required this.product});
  final Json product;

  @override
  State<_AddButton> createState() => _AddButtonState();
}

class _AddButtonState extends State<_AddButton> {
  bool _busy = false;

  Future<void> _tap() async {
    setState(() => _busy = true);
    final p = await attempt(context, () async =>
        asJson(await api('product_detail', {'p_product': widget.product['id'], 'p_store': app.storeId})));
    if (!mounted) return;
    setState(() => _busy = false);
    if (p == null) return;
    final sel = SkuSelection(p);
    if (sel.skus.length == 1) {
      final (label, sku) = sel.addLabel();
      sku == null ? showNote(context, label) : addToBag(context, p, sku);
      return;
    }
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _QuickAdd(product: p, selection: sel),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final inBag = app.productQty(widget.product['id'] as String);
        return Badge(
          isLabelVisible: inBag > 0,
          backgroundColor: c.ink,
          label: Text('$inBag'),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              boxShadow: [BoxShadow(color: c.accent.withValues(alpha: 0.25), blurRadius: 10, offset: const Offset(0, 4))],
            ),
            child: Material(
              color: c.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10), side: BorderSide(color: c.accent, width: 1.5)),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: _busy ? null : _tap,
                child: SizedBox(
                  width: 62,
                  height: 32,
                  child: Center(
                    child: _busy
                        ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: c.accent))
                        : Text('ADD', style: context.text.labelLarge?.copyWith(color: c.accent, fontWeight: FontWeight.w800)),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _QuickAdd extends StatefulWidget {
  const _QuickAdd({required this.product, required this.selection});
  final Json product;
  final SkuSelection selection;

  @override
  State<_QuickAdd> createState() => _QuickAddState();
}

class _QuickAddState extends State<_QuickAdd> {
  @override
  Widget build(BuildContext context) {
    final p = widget.product;
    final sel = widget.selection;
    final shown = sel.selected ?? sel.sizes.first;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            SizedBox(
              width: 64,
              height: 80,
              child: ProductSwatch(
                hex: shown['colour_hex'] as String?,
                category: p['category_slug'] as String?,
                image: (p['images'] as List).firstOrNull as String?,
                radius: 10,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(p['title'] as String, style: context.text.titleMedium),
                Text(p['brand'] as String, style: context.text.bodySmall),
                const SizedBox(height: 4),
                PriceTag(price: shown['price'] as num, mrp: shown['mrp'] as num),
              ]),
            ),
          ]),
          const SizedBox(height: 16),
          SkuPicker(product: p, selection: sel, onChanged: () => setState(() {})),
          const SizedBox(height: 16),
          ListenableBuilder(
            listenable: app,
            builder: (context, _) {
              final (label, sku) = sel.addLabel();
              return SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: sku == null
                      ? null
                      : () {
                          Navigator.pop(context);
                          addToBag(context, p, sku);
                        },
                  child: Text(label),
                ),
              );
            },
          ),
        ]),
      ),
    );
  }
}

// Size and colour --------------------------------------------------------------------

/// Which colour and size of a product is chosen. Starts on a colour that is in stock.
class SkuSelection {
  SkuSelection(Json product) : skus = asList(product['skus']) {
    colour = (skus.where((s) => (s['available'] as num) > 0).firstOrNull ?? skus.first)['colour'] as String;
    if (oneSize) size = 'Free';
  }

  final List<Json> skus;
  late String colour;
  String? size;

  List<String> get colours => {for (final s in skus) s['colour'] as String}.toList();
  List<Json> get sizes => skus.where((s) => s['colour'] == colour).toList();
  Json? get selected => sizes.where((s) => s['size'] == size).firstOrNull;
  bool get oneSize => sizes.length == 1 && sizes.first['size'] == 'Free';

  void pickColour(String c) {
    colour = c;
    size = oneSize ? 'Free' : null;
  }

  /// What the add button says, and the size/colour it adds (null when it can't add).
  (String, Json?) addLabel() {
    if (skus.every((s) => (s['available'] as num) == 0)) return ('Sold out at your store', null);
    final sku = selected;
    if (sku == null) return ('Choose a size', null);
    final available = (sku['available'] as num).toInt();
    final inBag = app.qtyOf(sku['id'] as String);
    if (available == 0) return (oneSize ? 'This one is sold out' : 'This size is sold out', null);
    if (inBag >= available || inBag >= 5) return ('All available pieces are in your bag', null);
    return (inBag > 0 ? 'Add another · $inBag in bag' : 'Add to bag', sku);
  }
}

String _optionWord(Json product) => switch ((product['category_slug'] as String).split('-').first) {
      'beauty' => 'Shade',
      'home' => 'Variant',
      _ => 'Colour',
    };

void addToBag(BuildContext context, Json p, Json sku) {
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
      content: Text('Added ${p['title']}${sku['size'] == 'Free' ? '' : ' (size ${sku['size']})'}'),
      duration: const Duration(seconds: 3),
      persist: false,
      action: SnackBarAction(
        label: 'View bag',
        onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BagScreen())),
      ),
    ));
}

class SkuPicker extends StatelessWidget {
  const SkuPicker({super.key, required this.product, required this.selection, required this.onChanged});
  final Json product;
  final SkuSelection selection;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final s = selection;
    final c = context.colors;
    final picked = s.selected;
    final left = (picked?['available'] as num?)?.toInt() ?? 0;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (s.colours.length > 1 || !s.oneSize) ...[
        SectionLabel('${_optionWord(product)} · ${s.colour}'),
        const SizedBox(height: 10),
        Wrap(spacing: 10, runSpacing: 10, children: [
          for (final col in s.colours)
            Tooltip(
              message: col,
              child: InkResponse(
                onTap: () {
                  s.pickColour(col);
                  onChanged();
                },
                child: Container(
                  width: 40,
                  height: 40,
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: col == s.colour ? c.ink : c.line, width: col == s.colour ? 2 : 1),
                  ),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: hexColor(s.skus.firstWhere((x) => x['colour'] == col)['colour_hex'] as String?),
                    ),
                  ),
                ),
              ),
            ),
        ]),
      ],
      if (!s.oneSize) ...[
        const SizedBox(height: 16),
        Row(children: [
          const SectionLabel('Size'),
          const Spacer(),
          if (product['size_chart'] case final Json chart)
            TextButton.icon(
              onPressed: () => showSizeGuide(context, chart, {for (final x in s.skus) x['size'] as String}),
              icon: const Icon(Icons.straighten_rounded, size: 18),
              label: const Text('Size chart'),
            ),
        ]),
        Wrap(spacing: 10, runSpacing: 10, children: [
          for (final sku in s.sizes)
            _SizeChip(
              sku: sku,
              selected: sku['size'] == s.size,
              onTap: () {
                s.size = sku['size'] as String;
                onChanged();
              },
            ),
        ]),
      ],
      if (picked != null && left > 0 && left <= 2) ...[
        const SizedBox(height: 10),
        Text('Only $left left at your store', style: context.text.bodySmall?.copyWith(color: c.warn, fontWeight: FontWeight.w700)),
      ],
    ]);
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
      onTap: onTap,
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

/// The category's size chart. Sizes this piece comes in are in bold.
void showSizeGuide(BuildContext context, Json chart, Set<String> sizes) {
  final columns = [for (final h in chart['columns'] as List) '$h'];
  final rows = [for (final r in chart['rows'] as List) [for (final x in r as List) '$x']];
  showModalBottomSheet(
    context: context,
    builder: (context) {
      final c = context.colors;
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Size chart', style: context.text.titleLarge),
            const SizedBox(height: 4),
            Text('Body measurements. Sizes in bold come in this piece. Not sure? Order two with try at the door.',
                style: context.text.bodySmall),
            const SizedBox(height: 12),
            Table(
              border: TableBorder(horizontalInside: BorderSide(color: c.line)),
              children: [
                TableRow(children: [
                  for (final h in columns)
                    Padding(padding: const EdgeInsets.symmetric(vertical: 10), child: Text(h, style: context.text.labelSmall)),
                ]),
                for (final r in rows)
                  TableRow(
                    decoration: sizes.contains(r.first)
                        ? BoxDecoration(color: c.accent.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(8))
                        : null,
                    children: [
                      for (final (i, cell) in r.indexed)
                        Padding(
                          padding: EdgeInsets.fromLTRB(i == 0 ? 8 : 0, 10, 0, 10),
                          child: Text(cell,
                              style: mono(context,
                                  weight: sizes.contains(r.first) ? FontWeight.w800 : FontWeight.w400,
                                  color: sizes.contains(r.first) ? c.ink : c.muted)),
                        ),
                    ],
                  ),
              ],
            ),
          ]),
        ),
      );
    },
  );
}

// Lists of products -----------------------------------------------------------------

/// Suggestions for the items in [products]: "Similar products" (same category) and what shoppers buy with them
/// (other categories). The bag shows only the second, under [togetherTitle].
class Suggestions extends StatelessWidget {
  const Suggestions({super.key, required this.products, this.similar = true, this.togetherTitle = 'Customers also bought', this.edge = 16});
  final List<String> products;
  final bool similar;
  final String togetherTitle;
  /// Side padding of each row; 0 inside a list that is already padded.
  final double edge;

  @override
  Widget build(BuildContext context) => Live<Json>(
        key: ValueKey('${app.storeId}|${products.join(',')}'),
        load: () async => asJson(await api('suggest', {'p_store': app.storeId, 'p_products': products})),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, s, _) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (similar) _Rail(title: 'Similar products', products: asList(s['similar']), edge: edge),
          _Rail(title: togetherTitle, products: asList(s['together']), edge: edge),
        ]),
      );
}

class _Rail extends StatelessWidget {
  const _Rail({required this.title, required this.products, required this.edge});
  final String title;
  final List<Json> products;
  final double edge;

  @override
  Widget build(BuildContext context) {
    final list = products.where((p) => p['in_stock'] == true).toList();
    if (list.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(padding: EdgeInsets.fromLTRB(edge, 0, edge, 10), child: Text(title, style: context.text.titleLarge)),
      SizedBox(
        height: 330,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.fromLTRB(edge, 0, edge, 12),
          itemCount: list.length,
          separatorBuilder: (_, _) => const SizedBox(width: 12),
          itemBuilder: (context, i) => SizedBox(width: 156, child: ProductCard(product: list[i])),
        ),
      ),
      const SizedBox(height: 8),
    ]);
  }
}

/// Blinkit-style category page: the section's categories down the left, products on the right.
class CategoryScreen extends StatefulWidget {
  const CategoryScreen({super.key, required this.section, this.initial, this.sub});
  final Json section;
  final String? initial;
  /// A sub-category of [initial] to open on.
  final String? sub;

  @override
  State<CategoryScreen> createState() => _CategoryScreenState();
}

class _CategoryScreenState extends State<CategoryScreen> {
  late String _slug = widget.initial ?? widget.section['slug'] as String;
  late String? _sub = widget.sub;
  var _filter = const ListFilter();

  @override
  Widget build(BuildContext context) {
    final s = widget.section;
    final c = context.colors;
    final entries = [
      {...s, 'name': 'All'},
      ...asList(s['children']),
    ];
    final subs = asList(asList(s['children']).where((k) => k['slug'] == _slug).firstOrNull?['children']);
    return Scaffold(
      appBar: AppBar(
        title: Text(s['name'] as String),
        actions: [
          IconButton(
            tooltip: 'Search',
            icon: const Icon(Icons.search_rounded),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SearchScreen())),
          ),
        ],
      ),
      bottomNavigationBar: const BagBar(),
      body: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(
          width: 86,
          child: ListView(children: [
            for (final e in entries)
              _RailItem(
                category: e,
                selected: e['slug'] == _slug,
                onTap: () => setState(() {
                  _slug = e['slug'] as String;
                  _sub = null;
                }),
              ),
          ]),
        ),
        VerticalDivider(width: 1, color: c.line),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            // Sub-categories of the picked category, e.g. Maxi / Midi / Mini under Dresses.
            if (subs.isNotEmpty)
              SizedBox(
                height: 52,
                child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.fromLTRB(10, 10, 10, 4), children: [
                  for (final g in [null, ...subs])
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        label: Text(g == null ? 'All' : g['name'] as String),
                        selected: _sub == g?['slug'],
                        onSelected: (_) => setState(() => _sub = g?['slug'] as String?),
                      ),
                    ),
                ]),
              ),
            FilterBar(filter: _filter, onChanged: (f) => setState(() => _filter = f)),
            Expanded(
              child: Live<List<Json>>(
                key: ValueKey('${_sub ?? _slug}|${_filter.key}'),
                load: () async => asList(await api(
                    'browse', {'p_store': app.storeId, 'p_category': _sub ?? _slug, 'p_limit': 60, ..._filter.args})),
                placeholder: const SkeletonGrid(padding: EdgeInsets.fromLTRB(10, 10, 10, 24)),
                builder: (context, products, _) => products.isEmpty
                    ? const MessagePanel(
                        icon: Icons.checkroom_rounded, title: 'Nothing here yet', body: 'New pieces arrive every week.')
                    : GridView.builder(
                        padding: const EdgeInsets.fromLTRB(10, 10, 10, 24),
                        gridDelegate: productGridDelegate,
                        itemCount: products.length,
                        itemBuilder: (context, i) => ProductCard(product: products[i]),
                      ),
              ),
            ),
          ]),
        ),
      ]),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({required this.category, required this.selected, required this.onTap});
  final Json category;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(6, 10, 6, 10),
        decoration: BoxDecoration(
          color: selected ? c.tint : null,
          border: Border(right: BorderSide(color: selected ? c.accent : Colors.transparent, width: 3)),
        ),
        child: Column(children: [
          CategoryThumb(category: category, size: 52),
          const SizedBox(height: 6),
          Text(
            category['name'] as String,
            textAlign: TextAlign.center,
            maxLines: 2,
            style: context.text.labelMedium?.copyWith(
                fontWeight: selected ? FontWeight.w800 : FontWeight.w500, color: selected ? c.ink : c.muted, height: 1.15),
          ),
        ]),
      ),
    );
  }
}

/// A category's picture in a rounded tile (falls back to the section icon).
class CategoryThumb extends StatelessWidget {
  const CategoryThumb({super.key, required this.category, this.size = 64, this.radius = 16});
  final Json category;
  final double size;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final image = category['image'] as String?;
    final icon = Icon(sectionIcon((category['slug'] as String).split('-').first), color: c.muted);
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Container(
        width: size,
        height: size,
        color: c.tint,
        child: image == null
            ? icon
            : Image.network(imageUrl(image), fit: BoxFit.cover, errorBuilder: (_, _, _) => icon),
      ),
    );
  }
}

// Coupons ------------------------------------------------------------------------

String couponTitle(Json c) =>
    c['title'] as String? ?? (c['kind'] == 'flat' ? '${rupees(c['value'] as num)} off' : '${c['value']}% off');

String couponTerms(Json c) {
  final min = c['min_order'] as num;
  return [
    if (c['kind'] == 'percent' && c['max_discount'] != null) 'Up to ${rupees(c['max_discount'] as num)} off',
    min > 0 ? 'on orders above ${rupees(min)}' : 'no minimum order',
  ].join(' ').replaceFirstMapped(RegExp('^.'), (m) => m[0]!.toUpperCase());
}

class CouponTile extends StatelessWidget {
  const CouponTile({super.key, required this.coupon, required this.action, this.onAction, this.note});
  final Json coupon;
  final String action;
  final VoidCallback? onAction;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.line),
      ),
      child: Row(children: [
        Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(color: c.tint, shape: BoxShape.circle),
          child: Icon(Icons.local_offer_rounded, size: 18, color: c.accent),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(couponTitle(coupon), maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
            Text(note ?? couponTerms(coupon), maxLines: 1, overflow: TextOverflow.ellipsis,
                style: context.text.bodySmall?.copyWith(color: note == null ? null : c.warn)),
            const SizedBox(height: 2),
            Text(coupon['code'] as String, style: mono(context, size: 12, weight: FontWeight.w700, color: c.accent)),
          ]),
        ),
        TextButton(onPressed: onAction, child: Text(action)),
      ]),
    );
  }
}

// Bag bar ------------------------------------------------------------------------

/// Sticky "View bag" bar shown on shopping screens when the bag has items.
class BagBar extends StatelessWidget {
  const BagBar({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          if (app.bagCount == 0) return const SizedBox.shrink();
          final c = context.colors;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  gradient: LinearGradient(colors: [c.ok, Color.lerp(c.ok, Colors.black, 0.22)!]),
                  boxShadow: [BoxShadow(color: c.ok.withValues(alpha: 0.4), blurRadius: 18, offset: const Offset(0, 8))],
                ),
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BagScreen())),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: Row(children: [
                        const Icon(Icons.shopping_bag_rounded, color: Colors.white),
                        const SizedBox(width: 10),
                        // min: as the bottom bar, the column would otherwise stretch to the whole screen.
                        Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text('${app.bagCount} item${app.bagCount == 1 ? '' : 's'}',
                              style: context.text.labelMedium?.copyWith(color: Colors.white)),
                          Text(rupees(app.bagEstimate), style: mono(context, weight: FontWeight.w700, color: Colors.white)),
                        ]),
                        const Spacer(),
                        Text('View bag', style: context.text.titleSmall?.copyWith(color: Colors.white)),
                        const Icon(Icons.chevron_right_rounded, color: Colors.white),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      );
}

/// Sort and filters for a product list, sent to browse().
class ListFilter {
  const ListFilter({this.sort, this.price, this.sizes = const {}, this.brands = const {}});
  final String? sort;

  /// One of [prices]' keys.
  final String? price;
  final Set<String> sizes;
  final Set<String> brands;

  static const sorts = {null: 'Best match', 'price_low': 'Price: low to high', 'price_high': 'Price: high to low',
      'new': 'Newest first', 'discount': 'Biggest discount'};
  static const prices = {'u500': ('Under ₹500', null, 50000), '500': ('₹500 – ₹1,000', 50000, 100000),
      '1000': ('₹1,000 – ₹2,000', 100000, 200000), '2000': ('Above ₹2,000', 200000, null)};
  static const sizeOptions = ['XS', 'S', 'M', 'L', 'XL', 'XXL', 'Free'];

  int get count => (price == null ? 0 : 1) + sizes.length + brands.length;
  Json get args => {
        'p_sort': sort,
        'p_min_price': prices[price]?.$2,
        'p_max_price': prices[price]?.$3,
        if (sizes.isNotEmpty) 'p_sizes': [...sizes],
        if (brands.isNotEmpty) 'p_brands': [...brands],
      };

  /// Changes when anything changes, to key the list so it reloads.
  String get key => '$sort|$price|${sizes.join(',')}|${brands.join(',')}';
}

/// "Sort" and "Filters" chips over a product list.
class FilterBar extends StatelessWidget {
  const FilterBar({super.key, required this.filter, required this.onChanged});
  final ListFilter filter;
  final ValueChanged<ListFilter> onChanged;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 48,
        child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.fromLTRB(10, 8, 10, 0), children: [
          ActionChip(
            avatar: const Icon(Icons.swap_vert_rounded, size: 18),
            label: Text(ListFilter.sorts[filter.sort]!),
            onPressed: () {
              FocusScope.of(context).unfocus(); // or the search box takes the keyboard back when the sheet closes
              _pickSort(context);
            },
          ),
          const SizedBox(width: 8),
          ActionChip(
            avatar: const Icon(Icons.tune_rounded, size: 18),
            label: Text(filter.count == 0 ? 'Filters' : 'Filters · ${filter.count}'),
            onPressed: () async {
              FocusScope.of(context).unfocus();
              final next = await showModalBottomSheet<ListFilter>(
                context: context,
                isScrollControlled: true,
                showDragHandle: true,
                builder: (_) => _FilterSheet(initial: filter),
              );
              if (next != null) onChanged(next);
            },
          ),
          if (filter.count > 0) ...[
            const SizedBox(width: 8),
            ActionChip(
              label: const Text('Clear'),
              onPressed: () => onChanged(ListFilter(sort: filter.sort)),
            ),
          ],
        ]),
      );

  Future<void> _pickSort(BuildContext context) async {
    final picked = await showModalBottomSheet<(String?,)>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: RadioGroup<String?>(
          groupValue: filter.sort,
          onChanged: (v) => Navigator.pop(context, (v,)),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final e in ListFilter.sorts.entries) RadioListTile<String?>(value: e.key, title: Text(e.value)),
          ]),
        ),
      ),
    );
    if (picked != null) {
      onChanged(ListFilter(sort: picked.$1, price: filter.price, sizes: filter.sizes, brands: filter.brands));
    }
  }
}

class _FilterSheet extends StatefulWidget {
  const _FilterSheet({required this.initial});
  final ListFilter initial;

  @override
  State<_FilterSheet> createState() => _FilterSheetState();
}

class _FilterSheetState extends State<_FilterSheet> {
  late String? _price = widget.initial.price;
  late final _sizes = {...widget.initial.sizes};
  late final _brands = {...widget.initial.brands};

  @override
  Widget build(BuildContext context) => SafeArea(
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 0, 20, 16), children: [
          Text('Filters', style: context.text.titleLarge),
          const SizedBox(height: 16),
          const SectionLabel('Price'),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final e in ListFilter.prices.entries)
              ChoiceChip(
                label: Text(e.value.$1),
                selected: _price == e.key,
                onSelected: (on) => setState(() => _price = on ? e.key : null),
              ),
          ]),
          const SizedBox(height: 18),
          const SectionLabel('Size'),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final s in ListFilter.sizeOptions)
              ChoiceChip(
                label: Text(s),
                selected: _sizes.contains(s),
                onSelected: (on) => setState(() => on ? _sizes.add(s) : _sizes.remove(s)),
              ),
          ]),
          const SizedBox(height: 18),
          const SectionLabel('Brand'),
          const SizedBox(height: 8),
          FutureBuilder(
            future: api('shop_brands', {'p_store': app.storeId}).then(asList),
            builder: (context, snap) => Wrap(spacing: 8, runSpacing: 8, children: [
              for (final b in snap.data ?? const <Json>[])
                ChoiceChip(
                  label: Text(b['name'] as String),
                  selected: _brands.contains(b['id']),
                  onSelected: (on) => setState(() => on ? _brands.add(b['id'] as String) : _brands.remove(b['id'])),
                ),
            ]),
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () => Navigator.pop(
                context, ListFilter(sort: widget.initial.sort, price: _price, sizes: _sizes, brands: _brands)),
            child: const Text('Show results'),
          ),
        ]),
      );
}
