import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'bag.dart';
import 'brand.dart';
import 'collections.dart';
import 'complete_look.dart';
import 'creator.dart';
import 'creator_hub.dart';
import 'creator_video.dart';
import 'reviews.dart';
import 'share.dart';
import 'shop.dart';
import 'tryon.dart';

class ProductScreen extends StatelessWidget {
  const ProductScreen({super.key, required this.id, this.onAdd});
  final String id;

  /// Called when the shopper puts it in the bag, e.g. to count a search that led here.
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) => Live<Json>(
        load: () async => asJson(await api('product_detail', {'p_product': id, 'p_store': app.storeId})),
        wrap: (w) => Scaffold(appBar: AppBar(), body: w),
        builder: (context, p, _) => _ProductBody(product: p, onAdd: onAdd),
      );
}

class _ProductBody extends StatefulWidget {
  const _ProductBody({required this.product, this.onAdd});
  final Json product;
  final VoidCallback? onAdd;

  @override
  State<_ProductBody> createState() => _ProductBodyState();
}

class _ProductBodyState extends State<_ProductBody> {
  late final _sel = SkuSelection(widget.product);
  // Creators' posts with this piece, and a look to complete; empty when that can't load.
  @override
  void initState() {
    super.initState();
    rememberViewed(widget.product['id'] as String);
    _advice.then(_preselect);
  }

  // The size this shopper usually keeps here (from their own orders), or null.
  late final Future<Json?> _advice = _sel.oneSize
      ? Future.value(null)
      : api('size_advice', {'p_product': widget.product['id']}).then((a) => a == null ? null : asJson(a)).catchError((_) => null);

  /// Picks the advised size while the shopper hasn't picked one: in the colour shown when it comes in it, else the
  /// advised size and colour.
  void _preselect(Json? a) {
    if (a == null || !mounted || _sel.size != null) return;
    final sku = _sel.sizes.where((s) => s['size'] == a['size']).firstOrNull ?? _sel.skus.where((s) => s['id'] == a['sku_id']).firstOrNull;
    if (sku == null) return;
    setState(() => _sel
      ..colour = sku['colour'] as String
      ..size = sku['size'] as String);
  }

  late final Future<Json> _looks = api('product_looks', {'p_product': widget.product['id']})
      .then(asJson)
      .catchError((_) => <String, dynamic>{});

  @override
  Widget build(BuildContext context) {
    final p = widget.product;
    final c = context.colors;
    final slug = p['category_slug'] as String;
    final shown = _sel.selected ?? _sel.sizes.first;
    final price = shown['price'] as num;
    final mrp = shown['mrp'] as num;
    final off = percentOff(price, mrp);
    final address = app.address;
    final specs = <(String, String?)>[
      ('Brand', p['brand'] as String),
      ('Category', p['category'] as String),
      (slug.startsWith('home') ? 'Material' : 'Fabric', p['fabric'] as String?),
      ('Care', p['care'] as String?),
      if (isApparel(slug)) ('Made for', humanize(p['gender'] as String)),
      ('Occasions', (p['occasions'] as List).map((o) => humanize(o as String)).join(', ')),
    ].where((s) => s.$2 != null && s.$2!.isNotEmpty).toList();
    return Scaffold(
      appBar: AppBar(actions: [
        IconButton(
          tooltip: 'Share',
          icon: const Icon(Icons.ios_share_rounded),
          onPressed: () => shareProduct(context, p, price: price),
        ),
        ListenableBuilder(
          listenable: app,
          builder: (context, _) => IconButton(
            tooltip: 'Save to collection',
            icon: Icon(app.inACollection(p['id'] as String) ? Icons.bookmark_rounded : Icons.bookmark_border_rounded),
            onPressed: () => showSaveToCollection(context, p['id'] as String),
          ),
        ),
        WishHeart(product: p['id'] as String, size: 24),
        ListenableBuilder(
          listenable: app,
          builder: (context, _) => IconButton(
            tooltip: 'Your bag',
            icon: Badge(
              isLabelVisible: app.bagCount > 0,
              label: Text('${app.bagCount}'),
              child: const Icon(Icons.shopping_bag_outlined),
            ),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BagScreen())),
          ),
        ),
        const SizedBox(width: 6),
      ]),
      body: ListView(padding: const EdgeInsets.only(bottom: 24), children: [
        Stack(children: [
          _Gallery(product: p, hex: shown['colour_hex'] as String?),
          Positioned(right: 14, bottom: 26, child: _CreatorBubble(looks: _looks)),
        ]),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            InkWell(
              onTap: p['brand_id'] == null
                  ? null
                  : () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => BrandScreen(brandId: p['brand_id'] as String, name: p['brand'] as String))),
              child: Text(p['brand'] as String, style: context.text.titleSmall?.copyWith(color: c.accent)),
            ),
            const SizedBox(height: 2),
            Text(p['title'] as String, style: context.text.headlineSmall),
            if (p['rating'] case final Json r) ...[
              const SizedBox(height: 6),
              Row(children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(color: c.ok, borderRadius: BorderRadius.circular(8)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text('${r['avg']}', style: mono(context, size: 13, weight: FontWeight.w800, color: Colors.white)),
                    const Icon(Icons.star_rounded, size: 14, color: Colors.white),
                  ]),
                ),
                const SizedBox(width: 8),
                Text('${r['count']} review${r['count'] == 1 ? '' : 's'}', style: context.text.bodySmall),
              ]),
            ],
            const SizedBox(height: 10),
            Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 8, children: [
              Text(rupees(price), style: mono(context, size: 22, weight: FontWeight.w800)),
              if (off > 0) ...[
                Text('MRP ${rupees(mrp)}',
                    style: mono(context, size: 14, color: c.muted).copyWith(decoration: TextDecoration.lineThrough)),
                Text('$off% off', style: context.text.titleSmall?.copyWith(color: c.accent)),
              ],
            ]),
            Text('Inclusive of all taxes', style: context.text.bodySmall),
            const SizedBox(height: 14),
            FutureBuilder(
              future: _advice,
              builder: (context, a) => a.data == null
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Row(children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(color: c.tint, borderRadius: BorderRadius.circular(99)),
                          child: Text('Your size: ${a.data!['size']}', style: context.text.labelLarge?.copyWith(color: c.accent)),
                        ),
                        const SizedBox(width: 10),
                        Expanded(child: Text('${a.data!['note'] ?? ''}', style: context.text.bodySmall)),
                      ]),
                    ),
            ),
            SkuPicker(product: p, selection: _sel, onChanged: () => setState(() {})),
            const SizedBox(height: 20),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
              child: Column(children: [
                app.storeBusy
                    ? _Promise(
                        icon: Icons.hourglass_top_rounded,
                        text: '${address?['store_name']} is very busy right now. Try again in a few minutes.')
                    : app.opensAt != null
                    ? _Promise(
                        icon: Icons.schedule_rounded,
                        text: '${address?['store_name']} is closed now. It opens ${app.opensAt}, and delivers from then.')
                    : p['is_express'] == true
                    ? _Promise(icon: Icons.bolt_rounded, text: 'Express: at your door in about ${address?['eta_min']} min, from ${address?['store_name']}')
                    : _Promise(
                        icon: Icons.schedule_rounded,
                        text: 'At your door in about ${address?['catalog_eta_min'] ?? address?['eta_min']} min, from ${address?['store_name']}'),
                if (isApparel(slug))
                  const _Promise(icon: Icons.checkroom_rounded, text: 'Try it on at the door. Pay only for what you keep.'),
                p['no_returns'] == true
                    ? const _Promise(icon: Icons.block_rounded, text: "No returns or exchanges on this piece. It can't be handed back at the door.")
                    : const _Promise(icon: Icons.replay_rounded, text: 'Changed your mind? Return it within 24 hours and the money goes back the way you paid.'),
              ]),
            ),
            const SizedBox(height: 12),
            if (shown['best'] case final Json best)
              ListenableBuilder(
                listenable: app,
                builder: (context, _) {
                  final code = best['code'] as String;
                  final applied = app.coupon == code;
                  return InkWell(
                    onTap: applied ? null : () => applyCoupon(context, code),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Row(children: [
                        Icon(Icons.local_offer_outlined, size: 16, color: c.ok),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text.rich(
                            TextSpan(children: [
                              TextSpan(text: rupees(best['price'] as num), style: const TextStyle(fontWeight: FontWeight.w800)),
                              TextSpan(text: ' with $code'),
                            ]),
                            style: context.text.bodyMedium?.copyWith(color: c.ok),
                          ),
                        ),
                        Text(applied ? 'Applied' : 'Apply', style: context.text.labelLarge?.copyWith(color: applied ? c.muted : c.accent)),
                      ]),
                    ),
                  );
                },
              ),
            if (p['tryon'] == true) ...[
              const SizedBox(height: 14),
              Material(
                color: c.accent.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(16),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TryOnScreen(product: p))),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Row(children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(12)),
                        child: const Icon(Icons.accessibility_new_rounded, color: Colors.white),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Row(children: [
                            Text('See it on you', style: context.text.titleSmall),
                            const SizedBox(width: 8),
                            const BetaBadge(),
                          ]),
                          Text('Add a photo of yourself and we\'ll show you wearing it.', style: context.text.bodySmall),
                        ]),
                      ),
                      Icon(Icons.chevron_right_rounded, color: c.accent),
                    ]),
                  ),
                ),
              ),
            ],
            if (app.coupons.isNotEmpty) ...[
              const SizedBox(height: 18),
              const SectionLabel('Offers for you'),
              const SizedBox(height: 8),
              ListenableBuilder(
                listenable: app,
                builder: (context, _) => Column(children: [
                  for (final cp in app.coupons)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: CouponTile(
                        coupon: cp,
                        action: app.coupon == cp['code'] ? 'Applied' : 'Apply',
                        onAction: app.coupon == cp['code'] ? null : () => applyCoupon(context, cp['code'] as String),
                      ),
                    ),
                ]),
              ),
            ],
            const SizedBox(height: 12),
            _Reactions(product: p['id'] as String, initial: asJson(p['reactions'] ?? const {})),
            const SizedBox(height: 22),
            Text('The details', style: editorial(context, size: 26)),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
              child: Column(children: [
                for (final (label, value) in specs)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      SizedBox(width: 110, child: Text(label, style: context.text.bodyMedium?.copyWith(color: c.muted))),
                      Expanded(child: Text(value!, style: context.text.bodyMedium)),
                    ]),
                  ),
              ]),
            ),
            if (p['description'] != null) ...[
              const SizedBox(height: 14),
              Text(p['description'] as String, style: context.text.bodyMedium),
            ],
            if (p['origin'] case final Json origin) _Origin(origin: origin),
            const SizedBox(height: 24),
          ]),
        ),
        FutureBuilder(
          future: _looks,
          builder: (context, s) => switch (s.data?['look']) {
            final Json look => CompleteTheLook(look: look, current: p['id'] as String),
            _ => const SizedBox.shrink(),
          },
        ),
        _CreatorPosts(looks: _looks),
        ProductReviews(product: p['id'] as String),
        Suggestions(products: [p['id'] as String]),
      ]),
      bottomNavigationBar: SafeArea(
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          decoration: BoxDecoration(color: c.bg, border: Border(top: BorderSide(color: c.line))),
          child: ListenableBuilder(
            listenable: app,
            builder: (context, _) {
              final (label, sku) = _sel.addLabel();
              final picked = _sel.selected;
              final soldOut = picked != null && (picked['available'] as num) == 0;
              return Row(children: [
                Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(rupees(price), style: mono(context, size: 18, weight: FontWeight.w800)),
                  if (off > 0)
                    Text('$off% off MRP', style: context.text.bodySmall?.copyWith(color: c.ok)),
                ]),
                const SizedBox(width: 16),
                Expanded(
                  child: !soldOut
                      ? FilledButton(
                          onPressed: sku == null
                              ? null
                              : () {
                                  addToBag(context, p, sku);
                                  widget.onAdd?.call();
                                },
                          child: Text(label))
                      : picked['alert'] == true
                          ? OutlinedButton.icon(
                              onPressed: null,
                              icon: const Icon(Icons.notifications_active_rounded),
                              label: const Text('We\'ll tell you when it\'s back'),
                            )
                          : FilledButton.tonalIcon(
                              icon: const Icon(Icons.notifications_none_rounded),
                              label: const Text('Notify me when it\'s back'),
                              onPressed: () => attempt(context, () async {
                                await api('notify_me', {'p_sku': picked['id'], 'p_store': app.storeId});
                                setState(() => picked['alert'] = true);
                              }),
                            ),
                ),
              ]);
            },
          ),
        ),
      ),
    );
  }
}

/// Swipeable photos with dots; the colour swatch when a product has none.
class _Gallery extends StatefulWidget {
  const _Gallery({required this.product, required this.hex});
  final Json product;
  final String? hex;

  @override
  State<_Gallery> createState() => _GalleryState();
}

class _GalleryState extends State<_Gallery> {
  int _page = 0;

  @override
  Widget build(BuildContext context) {
    final p = widget.product;
    final images = [for (final i in p['images'] as List) i as String];
    final c = context.colors;
    Widget picture(String? image) =>
        // The hero is wider than the 4:5 photos, so crop from the bottom: the model's face stays in view.
        ProductSwatch(hex: widget.hex, category: p['category_slug'] as String?, image: image, radius: 0, alignment: const Alignment(0, -0.7));
    final screen = MediaQuery.sizeOf(context);
    // Tall enough to sell the piece, short enough that the sizes and the add button show on the first screen.
    return SizedBox(
      height: math.min(screen.width / 0.85, screen.height * 0.42),
      child: Stack(children: [
        Positioned.fill(
          child: GestureDetector(
            // Tap to look closely: full screen, pinch to zoom, swipe between photos.
            onTap: images.isEmpty
                ? null
                : () => Navigator.of(context).push(MaterialPageRoute<void>(
                    fullscreenDialog: true, builder: (_) => _Zoom(images: images, start: _page))),
            child: images.length < 2
                ? Hero(tag: 'product-${p['id']}', child: picture(images.firstOrNull))
                : PageView.builder(
                    itemCount: images.length,
                    onPageChanged: (i) => setState(() => _page = i),
                    itemBuilder: (context, i) =>
                        i == 0 ? Hero(tag: 'product-${p['id']}', child: picture(images[i])) : picture(images[i]),
                  ),
          ),
        ),
        if (images.length > 1)
          Positioned(
            bottom: 12,
            left: 0,
            right: 0,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              for (var i = 0; i < images.length; i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  width: i == _page ? 16 : 6,
                  height: 6,
                  margin: const EdgeInsets.symmetric(horizontal: 2),
                  decoration: BoxDecoration(
                      color: i == _page ? c.surface : c.surface.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(3)),
                ),
            ]),
          ),
      ]),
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

/// Product photos full screen: pinch to zoom, swipe between them.
class _Zoom extends StatelessWidget {
  const _Zoom({required this.images, required this.start});
  final List<String> images;
  final int start;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white),
        body: PageView.builder(
          controller: PageController(initialPage: start),
          itemCount: images.length,
          itemBuilder: (context, i) => InteractiveViewer(
            maxScale: 4,
            child: Center(child: Image.network(imageUrl(images[i]), fit: BoxFit.contain)),
          ),
        ),
      );
}

/// Fire, heart, like, think: one per shopper, tap again to take it off.
class _Reactions extends StatefulWidget {
  const _Reactions({required this.product, required this.initial});
  final String product;
  final Json initial;

  @override
  State<_Reactions> createState() => _ReactionsState();
}

class _ReactionsState extends State<_Reactions> {
  late Json _r = widget.initial;

  static const _kinds = [('fire', '🔥', 'Fire'), ('heart', '❤️', 'Love it'), ('like', '👍', 'Like'), ('think', '🤔', 'Not sure')];

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final counts = asJson(_r['counts'] ?? const {});
    return Wrap(spacing: 8, runSpacing: 8, children: [
      for (final (kind, emoji, label) in _kinds)
        Semantics(
          button: true,
          selected: _r['mine'] == kind,
          label: '$label, ${counts[kind] ?? 0}',
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: () => attempt(context, () async {
              final r = asJson(await api('react', {'p_product': widget.product, 'p_kind': kind}));
              if (mounted) setState(() => _r = r);
            }),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: _r['mine'] == kind ? c.accent.withValues(alpha: 0.14) : c.surface,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: _r['mine'] == kind ? c.accent : c.line),
              ),
              child: ExcludeSemantics(
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text(emoji, style: const TextStyle(fontSize: 16)),
                  if ((counts[kind] ?? 0) > 0) ...[
                    const SizedBox(width: 6),
                    Text('${counts[kind]}', style: mono(context, size: 13, weight: FontWeight.w700)),
                  ],
                ]),
              ),
            ),
          ),
        ),
    ]);
  }
}

/// Where it was made and who made, packed and imported it: the law asks for these on every product page.
class _Origin extends StatelessWidget {
  const _Origin({required this.origin});
  final Json origin;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rows = <(String, String?)>[
      ('Country of origin', origin['country'] as String?),
      ('Manufacturer', origin['manufacturer'] as String?),
      ('Packer', origin['packer'] as String?),
      ('Importer', origin['importer'] as String?),
    ].where((r) => r.$2 != null && r.$2!.isNotEmpty).toList();
    if (rows.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: Material(
          color: c.surface,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: ExpansionTile(
            title: Text('Made by', style: context.text.titleSmall),
            subtitle: Text('Made in ${origin['country']}', style: context.text.bodySmall),
            childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (label, value) in rows) ...[
                Text(label, style: context.text.labelSmall),
                const SizedBox(height: 2),
                Text(value!, style: context.text.bodyMedium),
                const SizedBox(height: 10),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A round bubble on the photo when a creator's video features this piece; a tap plays it.
class _CreatorBubble extends StatelessWidget {
  const _CreatorBubble({required this.looks});
  final Future<Json> looks;

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: looks,
        builder: (context, s) {
          final posts = asList(s.data?['creators']);
          final video = posts.where((l) => l['video'] is String).firstOrNull;
          if (video == null) return const SizedBox.shrink();
          final c = context.colors;
          return Semantics(
            button: true,
            label: 'Watch @${asJson(video['creator'])['handle']} style this',
            excludeSemantics: true,
            child: GestureDetector(
              onTap: () => openCreatorLook(context, posts, video),
              child: Container(
                width: 58,
                height: 58,
                padding: const EdgeInsets.all(2.5),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(colors: [c.accent, const Color(0xFFF59E0B)]),
                  boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 8, offset: Offset(0, 2))],
                ),
                child: ClipOval(
                  child: Stack(fit: StackFit.expand, children: [
                    lookPhoto(video),
                    const ColoredBox(color: Color(0x33000000)),
                    const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 26),
                  ]),
                ),
              ),
            ),
          );
        },
      );
}

/// "Styled by creators": creators' posts that feature this piece.
class _CreatorPosts extends StatelessWidget {
  const _CreatorPosts({required this.looks});
  final Future<Json> looks;

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: looks,
        builder: (context, s) {
          final posts = asList(s.data?['creators']);
          if (posts.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(bottom: 24),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text('Styled by creators', style: editorial(context, size: 26)),
              ),
              SizedBox(
                height: 248,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: posts.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 10),
                  itemBuilder: (context, i) => SizedBox(
                    width: 154,
                    child: CreatorTile(look: posts[i], onTap: () => openCreatorLook(context, posts, posts[i])),
                  ),
                ),
              ),
            ]),
          );
        },
      );
}
