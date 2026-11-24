import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'bag.dart';
import 'diwali_art.dart';
import 'effects.dart';
import 'season.dart';
import 'home.dart';
import 'product.dart';

// Shared shopping pieces: product cards, the size/colour picker, category pages, coupons, the bag bar.

const productGridDelegate = SliverGridDelegateWithMaxCrossAxisExtent(
  maxCrossAxisExtent: 220,
  mainAxisSpacing: 16,
  crossAxisSpacing: 12,
  // A 4:5 photo with the details and the add button under it.
  childAspectRatio: 0.47,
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

void openProduct(BuildContext context, String id, {VoidCallback? onAdd}) =>
    Navigator.push(context, MaterialPageRoute(builder: (_) => ProductScreen(id: id, onAdd: onAdd)));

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
  const ProductCard({super.key, required this.product, this.onOpen, this.onAdd});
  final Json product;

  /// Called as the product is opened, and as it goes into the bag from the card or its page (search counts these).
  final VoidCallback? onOpen, onAdd;

  @override
  Widget build(BuildContext context) {
    final p = product;
    final c = context.colors;
    final inStock = p['in_stock'] == true;
    final price = p['price'] as num;
    final mrp = p['mrp'] as num?;
    final off = mrp == null ? 0 : percentOff(price, mrp);
    final radius = BorderRadius.circular(14);
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
          borderRadius: radius,
          onTap: () {
            onOpen?.call();
            openProduct(context, p['id'] as String, onAdd: onAdd);
          },
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            // The photo takes whatever height the grid gives; the text block below is fixed.
            Expanded(
              child: ClipRRect(
                borderRadius: radius,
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
                else if (p['is_new'] == true)
                  Positioned(left: 0, top: 10, child: _Ribbon('New in', color: c.ink)),
                Positioned(right: 4, top: 4, child: WishHeart(product: p['id'] as String)),
                // Paid placement (search and browse lists): said plainly, under the "New in" ribbon when there is one.
                if (p['sponsored'] == true)
                  Positioned(left: 0, top: p['is_new'] == true && inStock ? 34 : 10, child: _Ribbon('Ad', color: c.ink)),
                if (p['rating'] case final Json r when inStock) Positioned(left: 8, bottom: 8, child: RatingPill(r)),
                if (inStock) Positioned(right: 6, bottom: 6, child: _AddButton(product: p, onAdd: onAdd)),
              ]),
              ),
            ),
            SizedBox(
              // The words grow with the phone's text size and the photo gives up the room.
              height: MediaQuery.textScalerOf(context).scale(112),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 8, 2, 4),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  // One line whatever the text size, so the card's height holds; the discount is what gives way.
                  Text.rich(
                    TextSpan(children: [
                      TextSpan(text: rupees(price), style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.ink)),
                      if (off > 0) ...[
                        const TextSpan(text: ' '),
                        TextSpan(text: rupees(mrp), style: TextStyle(fontSize: 12, color: c.muted, decoration: TextDecoration.lineThrough)),
                        const TextSpan(text: ' '),
                        TextSpan(text: '$off% OFF', style: context.text.labelSmall?.copyWith(color: c.accent, letterSpacing: 0, fontWeight: FontWeight.w800)),
                      ],
                    ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 3),
                  if (app.address != null)
                    // Only Express items come in the quick time; the rest take the store's catalogue time.
                    Builder(builder: (context) {
                      final opens = app.opensAt;
                      final express = p['is_express'] == true && opens == null;
                      final tone = express ? c.ok : c.muted;
                      return Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(express ? Icons.bolt_rounded : Icons.schedule_rounded, size: 13, color: tone),
                        const SizedBox(width: 2),
                        Flexible(
                          child: Text(
                              app.storeBusy
                                  ? 'Busy now'
                                  : opens != null
                                  ? 'Opens $opens'
                                  : 'In ${app.address![express ? 'eta_min' : 'catalog_eta_min'] ?? app.address!['eta_min']} min',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.text.labelSmall?.copyWith(color: tone, fontSize: 11, letterSpacing: 0)),
                        ),
                      ]);
                    }),
                  const SizedBox(height: 4),
                  Text(p['title'] as String,
                      maxLines: 2, overflow: TextOverflow.ellipsis, style: context.text.titleSmall?.copyWith(height: 1.2)),
                  Text(p['brand'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.bodySmall),
                ]),
              ),
            ),
          ]),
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
        child: Text(text, style: context.text.labelSmall?.copyWith(color: context.colors.bg, fontSize: 10, letterSpacing: 0.4)),
      );
}

/// ADD on a card. One-size items go straight into the bag; anything with a choice opens the quick picker.
class _AddButton extends StatefulWidget {
  const _AddButton({required this.product, this.onAdd});
  final Json product;
  final VoidCallback? onAdd;

  @override
  State<_AddButton> createState() => _AddButtonState();
}

class _AddButtonState extends State<_AddButton> {
  bool _busy = false;
  int? _seen; // how many were in the bag last build, to spot one landing
  int _sparks = 0;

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
      if (sku == null) {
        showNote(context, label);
      } else {
        addToBag(context, p, sku);
        widget.onAdd?.call();
      }
      return;
    }
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _QuickAdd(product: p, selection: sel, onAdd: widget.onAdd),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final p = widget.product;
        final inBag = app.productQty(p['id'] as String);
        final inStock = p['in_stock'] == true;
        final apparel = isApparel(p['category'] as String?);
        if (_seen != null && inBag > _seen!) _sparks++;
        _seen = inBag;
        final button = Semantics(
          // Its own button for screen readers, not part of the card around it.
          container: true,
          button: true,
          enabled: inStock && !_busy,
          onTap: _busy || !inStock ? null : _tap,
          label: inBag > 0 ? '$inBag in bag, add more of ${p['title']}' : apparel ? 'Choose a size of ${p['title']}' : 'Add ${p['title']} to bag',
          excludeSemantics: true,
          child: Material(
            color: inBag > 0 ? c.tint : c.surface,
            elevation: 2,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: c.accent, width: 1.4)),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: _busy || !inStock ? null : _tap,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 68, minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  child: Center(
                    widthFactor: 1,
                    child: _busy
                        ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: c.accent))
                        : Column(mainAxisSize: MainAxisSize.min, children: [
                            Text(inBag > 0 ? '$inBag +' : 'ADD', style: TextStyle(color: c.accent, fontSize: 15, fontWeight: FontWeight.w900, height: 1.1)),
                            if (apparel && inBag == 0) Text('sizes', style: TextStyle(color: c.muted, fontSize: 10.5, fontWeight: FontWeight.w700, height: 1.1)),
                          ]),
                  ),
                ),
              ),
            ),
          ),
        );
        if (!isDiwali || _sparks == 0 || MediaQuery.disableAnimationsOf(context)) return button;
        return Stack(clipBehavior: Clip.none, children: [
          button,
          Positioned.fill(
            child: TweenAnimationBuilder<double>(
              key: ValueKey(_sparks),
              tween: Tween(begin: 0, end: 1),
              duration: const Duration(milliseconds: 750),
              builder: (context, v, _) => SparkBurst(t: v, radius: 46),
            ),
          ),
        ]);
      },
    );
  }
}

class _QuickAdd extends StatefulWidget {
  const _QuickAdd({required this.product, required this.selection, this.onAdd});
  final Json product;
  final SkuSelection selection;
  final VoidCallback? onAdd;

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
                          widget.onAdd?.call();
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
    // The size goes on the button, so the shopper sees what they're adding as they add it.
    return (inBag > 0 ? 'Add another · $inBag in bag' : oneSize ? 'Add to bag' : 'Add to bag · ${sku['size']}', sku);
  }
}

String _optionWord(Json product) => switch ((product['category_slug'] as String).split('-').first) {
      'beauty' => 'Shade',
      'home' => 'Variant',
      _ => 'Colour',
    };

/// Puts a size of a product (from product_detail) in the bag, quietly.
void putInBag(Json p, Json sku) => app.add({
      'id': p['id'],
      'title': p['title'],
      'brand': p['brand'],
      'category': p['category_slug'],
      'image': (p['images'] as List).firstOrNull,
    }, sku);

void addToBag(BuildContext context, Json p, Json sku) {
  putInBag(p, sku);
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
          color: selected ? c.accent : c.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: selected ? c.accent : c.line, width: 1.5),
        ),
        child: Center(
          widthFactor: 1,
          child: Text(
            sku['size'] as String,
            style: context.text.titleSmall?.copyWith(
              color: selected ? c.onAccent : (out ? c.muted : c.ink),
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
          if (similar) ProductRail(title: 'Similar products', products: asList(s['similar']), edge: edge),
          ProductRail(title: togetherTitle, products: asList(s['together']), edge: edge),
        ]),
      );
}

class ProductRail extends StatelessWidget {
  const ProductRail({super.key, required this.title, required this.products, this.edge = 16, this.heading});
  final String title;
  final List<Json> products;
  final double edge;

  /// Takes the place of the plain title, for festival shelves.
  final Widget? heading;

  @override
  Widget build(BuildContext context) {
    final list = products.where((p) => p['in_stock'] == true).toList();
    if (list.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      heading ?? Padding(padding: EdgeInsets.fromLTRB(edge, 0, edge, 10), child: Text(title, style: context.text.titleLarge)),
      SizedBox(
        height: 330,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.fromLTRB(edge, 0, edge, 12),
          itemCount: list.length,
          separatorBuilder: (_, _) => const SizedBox(width: 12),
          itemBuilder: (context, i) => SizedBox(width: 168, child: ProductCard(product: list[i])),
        ),
      ),
      const SizedBox(height: 8),
    ]);
  }
}

/// A section's page: its categories and sub-categories as rows of chips, filters, then the products full width.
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
    final entries = [
      {...s, 'name': 'All'},
      ...asList(s['children']),
    ];
    final subs = asList(asList(s['children']).where((k) => k['slug'] == _slug).firstOrNull?['children']);
    // The shelf on screen, to name it in the search box ("Search in Kurtas").
    final here =
        subs.where((g) => g['slug'] == _sub).firstOrNull ?? asList(s['children']).where((k) => k['slug'] == _slug).firstOrNull ?? s;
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
      body: SearchWithin(
        hint: 'Search in ${here['name']}',
        scope: {'p_category': _sub ?? _slug},
        filter: _filter,
        header: [
          _ChipRow(
            chips: [for (final e in entries) (e['slug'] as String, e['name'] as String)],
            selected: _slug,
            onSelected: (slug) => setState(() {
              _slug = slug!;
              _sub = null;
            }),
          ),
          // Sub-categories of the picked category, e.g. Maxi / Midi / Mini under Dresses.
          if (subs.isNotEmpty)
            _ChipRow(
              chips: [(null, 'All'), for (final g in subs) (g['slug'] as String, g['name'] as String)],
              selected: _sub,
              onSelected: (slug) => setState(() => _sub = slug),
            ),
          FilterBar(filter: _filter, onChanged: (f) => setState(() => _filter = f)),
        ],
        browse: Live<List<Json>>(
          key: ValueKey('${_sub ?? _slug}|${_filter.key}'),
          load: () async =>
              asList(await api('browse', {'p_store': app.storeId, 'p_category': _sub ?? _slug, 'p_limit': 60, ..._filter.args})),
          placeholder: const SkeletonGrid(padding: EdgeInsets.fromLTRB(16, 10, 16, 24)),
          builder: (context, products, _) => products.isEmpty
              ? const MessagePanel(
                  icon: Icons.checkroom_rounded, title: 'Nothing here yet', body: 'We\'re still stocking this shelf. New pieces arrive every week.')
              : GridView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
                  gridDelegate: productGridDelegate,
                  itemCount: products.length,
                  itemBuilder: (context, i) => ProductCard(product: products[i]),
                ),
        ),
      ),
    );
  }
}

/// A sideways row of choice chips; the picked one is filled.
class _ChipRow extends StatelessWidget {
  const _ChipRow({required this.chips, required this.selected, required this.onSelected});
  final List<(String?, String)> chips;
  final String? selected;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 52,
        child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.fromLTRB(16, 8, 16, 4), children: [
          for (final (slug, name) in chips)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(label: Text(name), selected: slug == selected, onSelected: (_) => onSelected(slug)),
            ),
        ]),
      );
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
            : Image.network(imageUrl(image),
                fit: BoxFit.cover,
                // The icon holds the tile while the photo loads (not an empty square), then the photo fades in.
                frameBuilder: (_, child, frame, sync) => sync
                    ? child
                    : Stack(fit: StackFit.expand, children: [
                        icon,
                        AnimatedOpacity(opacity: frame == null ? 0 : 1, duration: const Duration(milliseconds: 220), child: child),
                      ]),
                errorBuilder: (_, _, _) => icon),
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
              // A quiet soft-rose strip; the one strong colour is the button that takes you to the bag.
              child: Material(
                color: c.tint,
                borderRadius: BorderRadius.circular(18),
                child: InkWell(
                  borderRadius: BorderRadius.circular(18),
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BagScreen())),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                    child: Row(children: [
                      Icon(Icons.shopping_bag_outlined, color: c.ink),
                      const SizedBox(width: 10),
                      Text('${app.bagCount} item${app.bagCount == 1 ? '' : 's'} · ', style: context.text.titleSmall),
                      Text(rupees(app.bagEstimate), style: mono(context, weight: FontWeight.w700)),
                      const Spacer(),
                      Container(
                        padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
                        decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(99)),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Text('View bag', style: context.text.titleSmall?.copyWith(color: c.onAccent)),
                          const SizedBox(width: 2),
                          Icon(Icons.arrow_forward_rounded, size: 16, color: c.onAccent),
                        ]),
                      ),
                    ]),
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
  const ListFilter(
      {this.sort, this.price, this.sizes = const {}, this.brands = const {}, this.colours = const {}, this.occasions = const {}});
  final String? sort;

  /// One of [prices]' keys.
  final String? price;
  final Set<String> sizes;
  final Set<String> brands;
  final Set<String> colours;
  final Set<String> occasions;

  static const sorts = {null: 'Best match', 'price_low': 'Price: low to high', 'price_high': 'Price: high to low',
      'new': 'Newest first', 'discount': 'Biggest discount'};
  static const prices = {'u500': ('Under ₹500', null, 50000), '500': ('₹500 – ₹1,000', 50000, 100000),
      '1000': ('₹1,000 – ₹2,000', 100000, 200000), '2000': ('Above ₹2,000', 200000, null)};
  static const sizeOptions = ['XS', 'S', 'M', 'L', 'XL', 'XXL', 'Free'];

  int get count => (price == null ? 0 : 1) + sizes.length + brands.length + colours.length + occasions.length;
  Json get args => {
        'p_sort': sort,
        'p_min_price': prices[price]?.$2,
        'p_max_price': prices[price]?.$3,
        if (sizes.isNotEmpty) 'p_sizes': [...sizes],
        if (brands.isNotEmpty) 'p_brands': [...brands],
        if (colours.isNotEmpty) 'p_colours': [...colours],
        if (occasions.isNotEmpty) 'p_occasions': [...occasions],
      };

  /// Changes when anything changes, to key the list so it reloads.
  String get key => '$sort|$price|${sizes.join(',')}|${brands.join(',')}|${colours.join(',')}|${occasions.join(',')}';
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
      onChanged(ListFilter(
          sort: picked.$1,
          price: filter.price,
          sizes: filter.sizes,
          brands: filter.brands,
          colours: filter.colours,
          occasions: filter.occasions));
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
  late final _colours = {...widget.initial.colours};
  late final _occasions = {...widget.initial.occasions};
  final _facets = api('shop_facets').then(asJson);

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
          // Colours and occasions on sale right now, so every choice finds something.
          FutureBuilder(
            future: _facets,
            builder: (context, snap) {
              final colours = asList(snap.data?['colours']);
              final occasions = [for (final o in (snap.data?['occasions'] as List? ?? const [])) o as String];
              return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (colours.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  const SectionLabel('Colour'),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final c in colours)
                      FilterChip(
                        avatar: CircleAvatar(
                          radius: 8,
                          backgroundColor: hexColor(c['hex'] as String?),
                          child: DecoratedBox(
                            decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: context.colors.line)),
                            child: const SizedBox.expand(),
                          ),
                        ),
                        label: Text(c['name'] as String),
                        selected: _colours.contains(c['name']),
                        onSelected: (on) => setState(() => on ? _colours.add(c['name'] as String) : _colours.remove(c['name'])),
                      ),
                  ]),
                ],
                if (occasions.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  const SectionLabel('Occasion'),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final o in occasions)
                      FilterChip(
                        label: Text(humanize(o)),
                        selected: _occasions.contains(o),
                        onSelected: (on) => setState(() => on ? _occasions.add(o) : _occasions.remove(o)),
                      ),
                  ]),
                ],
              ]);
            },
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () => Navigator.pop(
                context,
                ListFilter(
                    sort: widget.initial.sort,
                    price: _price,
                    sizes: _sizes,
                    brands: _brands,
                    colours: _colours,
                    occasions: _occasions)),
            child: const Text('Show results'),
          ),
        ]),
      );
}

/// "4.5 ★ | 578" on a product photo: the average rating and how many rated it.
class RatingPill extends StatelessWidget {
  const RatingPill(this.rating, {super.key});
  final Json rating; // avg, count

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final count = rating['count'] as num;
    return Semantics(
      label: 'Rated ${rating['avg']} out of 5 by $count',
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(color: c.surface.withValues(alpha: 0.92), borderRadius: BorderRadius.circular(6)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text('${rating['avg']}', style: mono(context, size: 11.5, weight: FontWeight.w800)),
          Icon(Icons.star_rounded, size: 13, color: c.ok),
          Container(width: 1, height: 10, margin: const EdgeInsets.symmetric(horizontal: 5), color: c.line),
          Text(count >= 1000 ? '${(count / 1000).toStringAsFixed(1)}k' : '$count',
              style: context.text.labelSmall?.copyWith(color: c.muted, letterSpacing: 0)),
        ]),
      ),
    );
  }
}

const _viewedKey = 'recently_viewed';

/// Remembers a product the shopper opened, newest first, on this phone (the last 12).
Future<void> rememberViewed(String id) async {
  final prefs = await SharedPreferences.getInstance();
  final next = [id, ...(prefs.getStringList(_viewedKey) ?? const []).where((x) => x != id)].take(12).toList();
  await prefs.setStringList(_viewedKey, next);
}

/// "Continue browsing": the pieces the shopper opened last that are still on sale. Hidden when there are none.
class RecentlyViewed extends StatelessWidget {
  const RecentlyViewed({super.key, this.edge = 16});
  final double edge;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async {
          final ids = (await SharedPreferences.getInstance()).getStringList(_viewedKey) ?? const [];
          if (ids.isEmpty) return const <Json>[];
          final cards = asList(await api('browse', {'p_store': app.storeId, 'p_ids': ids, 'p_limit': ids.length}));
          return cards..sort((a, b) => ids.indexOf(a['id'] as String).compareTo(ids.indexOf(b['id'] as String)));
        },
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, products, _) =>
            products.isEmpty ? const SizedBox.shrink() : ProductRail(title: 'Continue browsing', products: products, edge: edge),
      );
}
