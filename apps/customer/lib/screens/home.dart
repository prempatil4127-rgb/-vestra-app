import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'account.dart';
import 'address.dart';
import 'order.dart';
import 'orders.dart';
import 'product.dart';
import 'brand.dart';
import 'discover.dart';
import 'brands.dart';
import 'effects.dart';
import 'shop.dart';
import 'trends.dart';
import 'wishlist.dart';

/// The vibes shoppers pick from, by occasion tag.
const occasionNames = {'party': 'Party tonight', 'festive': 'Festive', 'work': 'Work', 'college': 'College', 'brunch': 'Brunch'};

const _headerH = 100.0; // ETA, address and buttons; scrolls away
const _barH = 126.0; // search field and section tabs; stays pinned

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  String? _section; // null = All
  String? _occasion;
  int _version = 0;

  Json? get _current => app.sections.where((s) => s['slug'] == _section).firstOrNull;

  @override
  void initState() {
    super.initState();
    // Opens on the section the style quiz picked, when the store has it.
    final shopFor = app.me?['shop_for'];
    if (app.sections.any((s) => s['slug'] == shopFor)) _section = shopFor as String;
    WidgetsBinding.instance.addPostFrameCallback((_) => checkLocationAccess(context));
  }

  // The All tab ranks by what's hot this week; a section tab lists everything in it.
  Future<List<Json>> _load() async => asList(_section == null
      ? await api('trending', {'p_store': app.storeId, 'p_occasion': _occasion, 'p_limit': 40})
      : await api('browse', {'p_store': app.storeId, 'p_category': _section, 'p_occasion': _occasion, 'p_limit': 60}));

  Future<void> _refresh() async {
    await app.loadStorefront();
    setState(() => _version++);
  }

  void _openOffer(Json o) {
    if (o['coupon_code'] != null) applyCoupon(context, o['coupon_code'] as String);
    if (o['link'] != null) openCategory(context, o['link'] as String);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final c = context.colors;
          final hue = sectionHue(context, _section);
          final offers = [
            for (final o in app.offers)
              if (_section == null || o['link'] == _section || (o['link'] as String? ?? '').startsWith('$_section-')) o,
          ];
          final fashion = _section == null || _section == 'women' || _section == 'men';
          return Scaffold(
            backgroundColor: Color.alphaBlend(hue.withValues(alpha: 0.07), c.bg),
            bottomNavigationBar: const BagBar(),
            body: RefreshIndicator(
              onRefresh: _refresh,
              edgeOffset: MediaQuery.paddingOf(context).top + _barH,
              // Switching sections fades the header from one colour to the next.
              child: TweenAnimationBuilder<Color?>(
                tween: ColorTween(end: hue),
                duration: const Duration(milliseconds: 450),
                curve: Curves.easeOutCubic,
                builder: (context, hue, _) {
                  final p = glowPalette(hue!);
                  return CustomScrollView(slivers: [
                    SliverAppBar(
                      pinned: true,
                      automaticallyImplyLeading: false,
                      toolbarHeight: 0,
                      expandedHeight: _headerH + _barH,
                      backgroundColor: p.bottom,
                      surfaceTintColor: Colors.transparent,
                      systemOverlayStyle: SystemUiOverlayStyle.light,
                      flexibleSpace: _HeroBackdrop(palette: p, child: _Header(drone: _section == null, palette: p)),
                      bottom: PreferredSize(
                        preferredSize: const Size.fromHeight(_barH),
                        child: Column(children: [
                          _SearchField(onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SearchScreen()))),
                          _SectionTabs(
                            selected: _section,
                            onSelected: (s) => setState(() {
                              _section = s;
                              _occasion = null;
                            }),
                          ),
                        ]),
                      ),
                    ),
                    if (!app.serviceable)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: MessagePanel(
                          icon: Icons.location_off_rounded,
                          title: 'We\'re not in this area yet',
                          body: 'Vestra delivers in Baner, Balewadi, Hinjewadi and Wakad for now. Pick another address.',
                          action: 'Change address',
                          onAction: () => showAddressSheet(context),
                        ),
                      )
                    else ...[
                      // The header's colour bleeds into the top of the page, behind the live order and the banners.
                      SliverToBoxAdapter(
                        child: Stack(children: [
                          Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            height: 120,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [p.bottom, p.bottom.withValues(alpha: 0)],
                                ),
                              ),
                            ),
                          ),
                          Column(children: [
                            const _SurgeBanner(),
                            const _ActiveOrder(),
                            if (offers.isNotEmpty) _OfferCarousel(key: ValueKey(_section), offers: offers, onTap: _openOffer),
                            if (offers.isEmpty) const SizedBox(height: 24),
                          ]),
                        ]),
                      ),
                      if (_section == null && app.coupons.isNotEmpty) const SliverToBoxAdapter(child: _CouponStrip()),
                      SliverToBoxAdapter(child: _CategoryGrid(section: _current)),
                      if (fashion)
                        SliverToBoxAdapter(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            const _Heading('Shop by vibe'),
                            _ChipRow(children: [
                              for (final e in _vibesYoursFirst())
                                _VibeTile(
                                  label: e.value,
                                  icon: _vibeIcons[e.key] ?? Icons.style_rounded,
                                  selected: _occasion == e.key,
                                  onTap: () => setState(() => _occasion = _occasion == e.key ? null : e.key),
                                ),
                            ]),
                          ]),
                        ),
                      // Knot-style brand strips, only on the All tab with no vibe picked. Ops order them in Console.
                      if (_section == null && _occasion == null) const SliverToBoxAdapter(child: _DiscoverBanner()),
                      if (_section == null && _occasion == null)
                        SliverToBoxAdapter(
                          child: _Heading('Shop by brand',
                              action: 'All brands',
                              onAction: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BrandsScreen()))),
                        ),
                      if (_section == null && _occasion == null)
                        SliverList.builder(
                          itemCount: asList(app.storefront['rails']).length,
                          itemBuilder: (context, i) => _BrandRail(rail: asList(app.storefront['rails'])[i]),
                        ),
                      SliverToBoxAdapter(
                        child: _Heading(
                          _occasion != null
                              ? occasionNames[_occasion]!
                              : _current == null
                                  ? 'Trending near you'
                                  : 'All in ${_current!['name']}',
                          action: _section == null ? 'See all' : null,
                          onAction: () => Navigator.push(
                              context, MaterialPageRoute(builder: (_) => TrendsScreen(occasion: _occasion))),
                        ),
                      ),
                      Live<List<Json>>(
                        key: ValueKey('${app.storeId}|$_section|$_occasion|$_version'),
                        load: _load,
                        wrap: (w) => SliverToBoxAdapter(child: SizedBox(height: 320, child: w)),
                        placeholder: const SkeletonGrid(padding: EdgeInsets.fromLTRB(16, 0, 16, 24)),
                        builder: (context, products, _) => products.isEmpty
                            ? const SliverToBoxAdapter(
                                child: MessagePanel(icon: Icons.checkroom_rounded, title: 'Nothing here yet',
                                    body: 'New pieces arrive every week. Try another filter.'),
                              )
                            : SliverPadding(
                                padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                                sliver: SliverGrid.builder(
                                  gridDelegate: productGridDelegate,
                                  itemCount: products.length,
                                  itemBuilder: (context, i) => ProductCard(product: products[i]),
                                ),
                              ),
                      ),
                    ],
                  ]);
                },
              ),
            ),
          );
        },
      );
}

/// The header's backdrop. It fills the whole app bar, so the glow carries on behind the pinned search and tabs; the
/// header itself fades as it scrolls away.
class _HeroBackdrop extends StatelessWidget {
  const _HeroBackdrop({required this.palette, required this.child});
  final GlowPalette palette;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top;
    return GlowBackdrop(
      palette: palette,
      child: LayoutBuilder(builder: (context, box) {
        final room = math.max(0.0, box.maxHeight - top - _barH);
        return Stack(fit: StackFit.expand, children: [
          Positioned(
            top: top,
            left: 0,
            right: 0,
            height: room,
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.bottomCenter,
                minHeight: _headerH,
                maxHeight: _headerH,
                child: Opacity(opacity: Curves.easeIn.transform((room / _headerH).clamp(0.0, 1.0)), child: child),
              ),
            ),
          ),
        ]);
      }),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.drone, required this.palette});
  final bool drone;
  final GlowPalette palette;

  @override
  Widget build(BuildContext context) {
    final a = app.address;
    final c = context.colors;
    const white = Colors.white;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 8, 10),
      child: Row(children: [
        Expanded(
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => showAddressSheet(context),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
              Text('VESTRA IN', style: context.text.labelSmall?.copyWith(color: white.withValues(alpha: 0.8), letterSpacing: 1.6)),
              Row(children: [
                if (app.serviceable)
                  const Icon(Icons.bolt_rounded, size: 28, color: Color(0xFFFFD25A), shadows: [
                    Shadow(color: Color(0xFFFFB84A), blurRadius: 16),
                  ]),
                Flexible(
                  child: Text(
                    app.serviceable ? '${a?['eta_min']} minutes' : 'Not delivering here',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.headlineMedium
                        ?.copyWith(color: white, fontSize: 28, shadows: [Shadow(color: palette.glow, blurRadius: 20)]),
                  ),
                ),
                if (drone && a?['drone_available'] == true) ...[
                  const SizedBox(width: 8),
                  StatusPill('Drone ${a!['drone_eta_min']} min', color: c.drone),
                ],
              ]),
              const SizedBox(height: 2),
              Row(children: [
                Icon(Icons.location_on_rounded, size: 14, color: white.withValues(alpha: 0.85)),
                const SizedBox(width: 2),
                Flexible(
                  child: Text(
                    a == null ? '' : '${a['label']} · ${addressLine(a)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall?.copyWith(color: white.withValues(alpha: 0.92), fontWeight: FontWeight.w600),
                  ),
                ),
                const Icon(Icons.keyboard_arrow_down_rounded, size: 18, color: white),
              ]),
            ]),
          ),
        ),
        _GlassButton(
          icon: Icons.favorite_border_rounded,
          tooltip: 'Wishlist',
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WishlistScreen())),
        ),
        const SizedBox(width: 8),
        _GlassButton(
          icon: Icons.receipt_long_outlined,
          tooltip: 'Your orders',
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const OrdersScreen())),
        ),
        const SizedBox(width: 8),
        _GlassButton(
          icon: Icons.person_rounded,
          tooltip: 'Account',
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AccountScreen())),
        ),
        const SizedBox(width: 8),
      ]),
    );
  }
}

/// A round, see-through button for the coloured header.
class _GlassButton extends StatelessWidget {
  const _GlassButton({required this.icon, required this.tooltip, required this.onPressed});
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.white.withValues(alpha: 0.14),
        shape: CircleBorder(side: BorderSide(color: Colors.white.withValues(alpha: 0.28))),
        child: IconButton(tooltip: tooltip, onPressed: onPressed, icon: Icon(icon, color: Colors.white)),
      );
}

/// The search box, with its example word changing every few seconds like a shop window.
class _SearchField extends StatefulWidget {
  const _SearchField({required this.onTap});
  final VoidCallback onTap;

  @override
  State<_SearchField> createState() => _SearchFieldState();
}

class _SearchFieldState extends State<_SearchField> {
  late final Timer _timer;
  int _i = 0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 2600), (_) => setState(() => _i++));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final hint = context.text.bodyMedium?.copyWith(color: c.muted);
    final radius = BorderRadius.circular(16);
    final terms = app.words('search_hints', const ['kurta', 'candle', 'kajal', 'linen shirt', 'lip tint', 'cushion']);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.18), blurRadius: 18, offset: const Offset(0, 6))],
        ),
        child: Material(
          color: c.surface,
          borderRadius: radius,
          child: Semantics(
            button: true,
            label: 'Search Vestra',
            excludeSemantics: true,
            child: InkWell(
              borderRadius: radius,
              onTap: widget.onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
                child: Row(children: [
                  Icon(Icons.search_rounded, color: c.ink),
                  const SizedBox(width: 10),
                  Text('Search ', style: hint),
                  Expanded(
                    child: ClipRect(
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 350),
                        // The new word rises from below while the old one leaves upwards, a full line apart so they never overlap.
                        transitionBuilder: (child, a) => SlideTransition(
                          position: Tween(begin: Offset(0, child.key == ValueKey(_i) ? 1.0 : -1.0), end: Offset.zero).animate(a),
                          child: FadeTransition(opacity: a, child: child),
                        ),
                        layoutBuilder: (current, previous) =>
                            Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
                        child: Text('"${terms[_i % terms.length]}"', key: ValueKey(_i), style: hint),
                      ),
                    ),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// All / Women / Men / Beauty / Home decor, from the category tree (ops can add sections in the console).
class _SectionTabs extends StatelessWidget {
  const _SectionTabs({required this.selected, required this.onSelected});
  final String? selected;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) {
    final tabs = <(String?, String)>[(null, 'All'), for (final s in app.sections) (s['slug'] as String, s['name'] as String)];
    return SizedBox(
      height: 64,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        children: [
          for (final (slug, name) in tabs)
            _Tab(icon: sectionIcon(slug), label: name, selected: slug == selected, onTap: () => onSelected(slug)),
        ],
      ),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab({required this.icon, required this.label, required this.selected, required this.onTap});
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colour = Colors.white.withValues(alpha: selected ? 1 : 0.82);
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minWidth: 72),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
            Icon(icon, color: colour, shadows: selected ? const [Shadow(color: Colors.white, blurRadius: 12)] : null),
            const SizedBox(height: 3),
            Text(label,
                style: context.text.labelMedium
                    ?.copyWith(color: colour, fontWeight: selected ? FontWeight.w800 : FontWeight.w500)),
            const SizedBox(height: 7),
            AnimatedContainer(
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeOutCubic,
              width: selected ? 30 : 0,
              height: 3,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(2),
                boxShadow: [if (selected) BoxShadow(color: Colors.white.withValues(alpha: 0.9), blurRadius: 10, spreadRadius: 1)],
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _OfferCarousel extends StatefulWidget {
  const _OfferCarousel({super.key, required this.offers, required this.onTap});
  final List<Json> offers;
  final ValueChanged<Json> onTap;

  @override
  State<_OfferCarousel> createState() => _OfferCarouselState();
}

class _OfferCarouselState extends State<_OfferCarousel> {
  final _pages = PageController(viewportFraction: 0.92);
  Timer? _timer;
  int _page = 0;

  @override
  void initState() {
    super.initState();
    if (widget.offers.length > 1) {
      _timer = Timer.periodic(const Duration(seconds: 4), (_) {
        if (_pages.hasClients) {
          _pages.animateToPage((_page + 1) % widget.offers.length,
              duration: const Duration(milliseconds: 450), curve: Curves.easeOutCubic);
        }
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(children: [
        SizedBox(
          height: 186,
          child: PageView.builder(
            controller: _pages,
            itemCount: widget.offers.length,
            onPageChanged: (i) => setState(() => _page = i),
            // Room below each banner for its glow.
            itemBuilder: (context, i) => Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 22),
              child: _Banner(offer: widget.offers[i], onTap: () => widget.onTap(widget.offers[i])),
            ),
          ),
        ),
        if (widget.offers.length > 1)
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            for (var i = 0; i < widget.offers.length; i++)
              AnimatedContainer(
                duration: const Duration(milliseconds: 250),
                width: i == _page ? 18 : 6,
                height: 6,
                margin: const EdgeInsets.symmetric(horizontal: 2),
                decoration: BoxDecoration(color: i == _page ? c.ink : c.line, borderRadius: BorderRadius.circular(3)),
              ),
          ]),
      ]),
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner({required this.offer, required this.onTap});
  final Json offer;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final o = offer;
    final colour = hexColor(o['colour'] as String?);
    final image = o['image'] as String?;
    final radius = BorderRadius.circular(20);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [BoxShadow(color: colour.withValues(alpha: 0.45), blurRadius: 20, spreadRadius: -6, offset: const Offset(0, 10))],
      ),
      child: Material(
        color: colour,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Stack(fit: StackFit.expand, children: [
            if (image != null)
              Image.network(imageUrl(image), fit: BoxFit.cover, alignment: Alignment.centerRight,
                  errorBuilder: (_, _, _) => const SizedBox.shrink()),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [colour, colour.withValues(alpha: 0.85), colour.withValues(alpha: 0)],
                  stops: const [0, 0.45, 0.85],
                ),
              ),
            ),
            // A soft sheen across the top-left corner.
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment(0.2, 0.5),
                  colors: [Color(0x38FFFFFF), Color(0x00FFFFFF)],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 120, 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(o['title'] as String,
                    maxLines: 2,
                    style: context.text.titleLarge?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        height: 1.1,
                        shadows: [Shadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 8)])),
                if (o['subtitle'] != null) ...[
                  const SizedBox(height: 4),
                  Text(o['subtitle'] as String,
                      maxLines: 2, style: context.text.bodySmall?.copyWith(color: Colors.white.withValues(alpha: 0.92))),
                ],
                const Spacer(),
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(99),
                    boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.15), blurRadius: 8, offset: const Offset(0, 3))],
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text(
                      o['coupon_code'] != null ? 'Use ${o['coupon_code']}' : 'Shop now',
                      style: context.text.labelMedium?.copyWith(color: colour, fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(width: 2),
                    Icon(Icons.arrow_forward_rounded, size: 15, color: colour),
                  ]),
                ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

class _CouponStrip extends StatelessWidget {
  const _CouponStrip();

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const _Heading('Offers for you'),
        SizedBox(
          // Three lines of text plus padding, growing with the phone's text size.
          height: MediaQuery.textScalerOf(context).scale(58) + 26,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: app.coupons.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              final cp = app.coupons[i];
              final on = app.coupon == cp['code'];
              return SizedBox(
                // Nearly the full width, so the offer's title fits, with the next card peeking in.
                width: MediaQuery.sizeOf(context).width - 48,
                child: CouponTile(
                  coupon: cp,
                  action: on ? 'Applied' : 'Apply',
                  onAction: on ? null : () => applyCoupon(context, cp['code'] as String),
                ),
              );
            },
          ),
        ),
      ]);
}

/// Category tiles. On "All", grouped under each section; on a section, its own categories.
class _CategoryGrid extends StatelessWidget {
  const _CategoryGrid({required this.section});
  final Json? section;

  @override
  Widget build(BuildContext context) {
    final groups = section == null ? app.sections : [section!];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      for (final g in groups) ...[
        _Heading(section == null ? g['name'] as String : 'Shop by category',
            action: section == null ? 'See all' : null, onAction: () => openCategory(context, g['slug'] as String)),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: LayoutBuilder(builder: (context, box) {
            final width = (box.maxWidth / 4).floorToDouble();
            return Wrap(children: [
              for (final k in asList(g['children']))
                SizedBox(
                  width: width,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: () => openCategory(context, k['slug'] as String),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
                      child: Column(children: [
                        // The first frame on Android can be 0 px wide.
                        CategoryThumb(category: k, size: math.max(0, width - 8)),
                        const SizedBox(height: 6),
                        Text(k['name'] as String,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            style: context.text.labelMedium?.copyWith(height: 1.15)),
                      ]),
                    ),
                  ),
                ),
            ]);
          }),
        ),
      ],
    ]);
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text, {this.action, this.onAction});
  final String text;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 18, 8, 8),
        child: Row(children: [
          Expanded(child: Text(text, style: context.text.titleLarge)),
          if (action != null) TextButton(onPressed: onAction, child: Text(action!)),
        ]),
      );
}

/// "On high demand" strip at the top of home while the customer's store is short of riders, so the surge fee in the bag
/// is no surprise. Checks again every 30 seconds.
class _SurgeBanner extends StatelessWidget {
  const _SurgeBanner();

  static const _ember = Color(0xFFC2410C);

  @override
  Widget build(BuildContext context) => Live<Json>(
        key: ValueKey(app.storeId),
        every: const Duration(seconds: 30),
        load: () async => asJson(await api('store_surge', {'p_store': app.storeId})),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, s, _) {
          final fee = (s['surge_fee'] as num?) ?? 0;
          if (fee == 0) return const SizedBox.shrink();
          const white = Colors.white;
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 12, 14, 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                gradient: const LinearGradient(colors: [Color(0xFF7A2E00), _ember]),
                boxShadow: [BoxShadow(color: _ember.withValues(alpha: 0.4), blurRadius: 18, offset: const Offset(0, 6))],
              ),
              child: Row(children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: white.withValues(alpha: 0.14)),
                  child: const Icon(Icons.local_fire_department_rounded, color: Color(0xFFFFD25A), shadows: [
                    Shadow(color: Color(0xFFFFB84A), blurRadius: 12),
                  ]),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('${app.address?['store_name'] ?? 'Your store'} is on high demand',
                        style: context.text.titleSmall?.copyWith(color: white)),
                    const SizedBox(height: 2),
                    Text('Riders are busy, so a ${rupees(fee)} surge fee is added to rider delivery right now.',
                        style: context.text.bodySmall?.copyWith(color: white.withValues(alpha: 0.9))),
                  ]),
                ),
              ]),
            ),
          );
        },
      );
}

/// A live order, if there is one, pinned to the top of home so tracking is one tap away.
class _ActiveOrder extends StatelessWidget {
  const _ActiveOrder();

  static const _live = ['placed', 'confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on'];

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        every: const Duration(seconds: 15),
        load: () async => asList(await api('my_orders', {'p_limit': 5})),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, orders, reload) {
          final o = orders.where((o) => _live.contains(o['status'])).firstOrNull;
          if (o == null) return const SizedBox.shrink();
          final c = context.colors;
          final status = o['status'] as String;
          final eta = until(o['eta_at']);
          final line = switch (status) {
            'placed' => 'Waiting for payment',
            'arrived' || 'trying_on' => 'Your rider is at the door',
            _ => eta == 'any moment' ? 'Arriving any moment' : 'Arriving in $eta',
          };
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Material(
              color: c.ink,
              borderRadius: BorderRadius.circular(16),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () async {
                  await Navigator.push(context, MaterialPageRoute(builder: (_) => OrderScreen(id: o['id'] as String)));
                  await reload();
                },
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Row(children: [
                    Icon(o['delivery_mode'] == 'drone' ? Icons.flight_rounded : Icons.two_wheeler_rounded, color: c.bg),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(line, style: context.text.titleSmall?.copyWith(color: c.bg)),
                        Text('${o['order_no']} · ${humanize(status)}',
                            style: context.text.bodySmall?.copyWith(color: c.bg.withValues(alpha: 0.7))),
                      ]),
                    ),
                    Text('Track', style: context.text.labelLarge?.copyWith(color: c.accent)),
                    Icon(Icons.chevron_right_rounded, color: c.accent),
                  ]),
                ),
              ),
            ),
          );
        },
      );
}

/// The vibes the style quiz picked come first.
List<MapEntry<String, String>> _vibesYoursFirst() {
  final mine = [for (final v in app.me?['vibes'] as List? ?? const []) '$v'];
  return [...occasionNames.entries]..sort((a, b) => (mine.contains(a.key) ? 0 : 1).compareTo(mine.contains(b.key) ? 0 : 1));
}

const _vibeIcons = {
  'party': Icons.celebration_rounded,
  'festive': Icons.festival_rounded,
  'work': Icons.work_outline_rounded,
  'college': Icons.school_rounded,
  'brunch': Icons.brunch_dining_rounded,
};

/// A vibe to shop by: a big icon tile, ringed when picked.
class _VibeTile extends StatelessWidget {
  const _VibeTile({required this.label, required this.icon, required this.selected, required this.onTap});
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: SizedBox(
          width: 76,
          child: Column(children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: selected ? c.accent : c.tint,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: selected ? c.accent : c.line, width: 1.5),
                boxShadow: selected ? [BoxShadow(color: c.accent.withValues(alpha: 0.35), blurRadius: 12, offset: const Offset(0, 4))] : null,
              ),
              child: Icon(icon, size: 30, color: selected ? Colors.white : c.accent),
            ),
            const SizedBox(height: 6),
            Text(label, maxLines: 2, textAlign: TextAlign.center, style: context.text.labelMedium?.copyWith(height: 1.15)),
          ]),
        ),
      ),
    );
  }
}

/// One brand's strip: its name, a sideways row of its pieces, and "See all".
class _BrandRail extends StatelessWidget {
  const _BrandRail({required this.rail});
  final Json rail;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _Heading(
          rail['title'] as String,
          action: 'See all',
          onAction: () => Navigator.push(
              context, MaterialPageRoute(builder: (_) => BrandScreen(brandId: rail['brand_id'] as String, name: rail['brand'] as String))),
        ),
        SizedBox(
          height: 330,
          child: Live<List<Json>>(
            key: ValueKey('${app.storeId}|${rail['brand_id']}'),
            load: () async => asList(await api('browse', {'p_store': app.storeId, 'p_brand': rail['brand_id'], 'p_limit': 10})),
            placeholder: const SkeletonRail(),
            builder: (context, products, _) => ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              itemCount: products.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) => SizedBox(width: 172, child: ProductCard(product: products[i])),
            ),
          ),
        ),
      ]);
}

class _ChipRow extends StatelessWidget {
  const _ChipRow({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 2),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final c in children) Padding(padding: const EdgeInsets.only(right: 8), child: c),
        ]),
      );
}

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final _query = TextEditingController();
  Timer? _debounce;
  String _term = ''; // what suggestions are shown for, a moment after typing stops

  /// The search the shopper ran (submitted or picked); null while they're still typing.
  String? _shown;
  var _filter = const ListFilter();

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _changed(String v) {
    _debounce?.cancel();
    setState(() => _shown = null);
    _debounce = Timer(const Duration(milliseconds: 250), () => setState(() => _term = v.trim()));
  }

  void _use(String term) {
    _query.text = term;
    FocusScope.of(context).unfocus();
    final t = term.trim();
    setState(() {
      _term = t;
      _shown = t.isEmpty ? null : t;
    });
  }

  void _open(Json s) => switch (s['kind']) {
        'product' => Navigator.push(context, MaterialPageRoute(builder: (_) => ProductScreen(id: s['ref'] as String))),
        'brand' => Navigator.push(context,
            MaterialPageRoute(builder: (_) => BrandScreen(brandId: s['ref'] as String, name: s['label'] as String))),
        _ => openCategory(context, s['ref'] as String),
      };

  /// What the shopper may be typing: categories, brands and products, plus "Search for ...".
  Widget _suggestions() {
    final typed = _query.text.trim();
    return Live<List<Json>>(
      key: ValueKey(_term),
      load: () async => _term.isEmpty ? const <Json>[] : asList(await api('search_suggest', {'p_query': _term, 'p_store': app.storeId})),
      placeholder: const SizedBox.shrink(),
      builder: (context, found, _) => ListView(children: [
        ListTile(
          leading: const Icon(Icons.search_rounded),
          title: Text('Search for "$typed"'),
          onTap: () => _use(typed),
        ),
        for (final s in found)
          ListTile(
            leading: Icon(switch (s['kind']) {
              'brand' => Icons.storefront_outlined,
              'category' => Icons.category_outlined,
              _ => Icons.checkroom_outlined,
            }),
            title: Text(s['label'] as String),
            subtitle: Text(switch (s['kind']) { 'brand' => 'Brand', 'category' => 'Category', _ => 'Product' }),
            trailing: const Icon(Icons.north_west_rounded, size: 18),
            onTap: () => _open(s),
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        bottomNavigationBar: const BagBar(),
        appBar: AppBar(
          titleSpacing: 0,
          title: Padding(
            padding: const EdgeInsets.only(right: 16),
            child: TextField(
              key: const Key('search'),
              controller: _query,
              autofocus: true,
              textInputAction: TextInputAction.search,
              onChanged: _changed,
              onSubmitted: _use,
              decoration: InputDecoration(
                hintText: 'Search Vestra',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _query.text.isEmpty
                    ? null
                    : IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => _use('')),
              ),
            ),
          ),
        ),
        body: _query.text.trim().isEmpty
            ? ListView(padding: const EdgeInsets.all(16), children: [
                const SectionLabel('Popular in Pune'),
                const SizedBox(height: 10),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final t in app.words('popular_searches',
                      const ['kurta', 'party top', 'linen', 'lip tint', 'sunscreen', 'candle', 'cushion', 'kajal', 'shirt']))
                    ActionChip(label: Text(t), onPressed: () => _use(t)),
                ]),
              ])
            : _shown == null
                ? _suggestions()
            : Live<(List<Json>, List<Json>)>(
                key: ValueKey('$_shown|${_filter.key}'),
                loadingLabel: 'Searching for "$_shown"…',
                load: () async => (
                  asList(await api('search_categories', {'p_query': _shown})),
                  asList(await api('browse', {'p_store': app.storeId, 'p_query': _shown, 'p_limit': 60, ..._filter.args})),
                ),
                builder: (context, found, _) {
                  final (categories, products) = found;
                  return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    // Categories that match, e.g. "kurta" offers Women › Kurtas & suits and Men › Kurtas & ethnic.
                    if (categories.isNotEmpty)
                      SizedBox(
                        height: 60,
                        child: ListView(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                            children: [
                              for (final k in categories)
                                Padding(
                                  padding: const EdgeInsets.only(right: 8),
                                  child: ActionChip(
                                    avatar: const Icon(Icons.category_outlined, size: 16),
                                    label: Text('${k['name']} · ${(k['path'] as String).split(' › ').first}'),
                                    tooltip: '${k['path']} › ${k['name']}',
                                    onPressed: () => openCategory(context, k['slug'] as String),
                                  ),
                                ),
                            ]),
                      ),
                    FilterBar(filter: _filter, onChanged: (f) => setState(() => _filter = f)),
                    Expanded(
                      child: products.isEmpty
                          ? MessagePanel(
                              icon: Icons.search_off_rounded,
                              title: 'No matches for "$_shown"',
                              body: 'Try a simpler word like "dress" or "candle".',
                            )
                          : GridView.builder(
                              padding: const EdgeInsets.all(16),
                              gridDelegate: productGridDelegate,
                              itemCount: products.length,
                              itemBuilder: (context, i) => ProductCard(product: products[i]),
                            ),
                    ),
                  ]);
                },
              ),
      );
}

/// The way into swipe to discover, under the vibes on the All tab.
class _DiscoverBanner extends StatelessWidget {
  const _DiscoverBanner();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 4),
      child: Material(
        color: c.ink,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const DiscoverScreen())),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 14, 16),
            child: Row(children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(14)),
                child: const Icon(Icons.swipe_rounded, color: Colors.white),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Swipe to discover', style: context.text.titleMedium?.copyWith(color: c.bg)),
                  const SizedBox(height: 2),
                  Text('Right to save, left to skip. We learn your style as you go.',
                      style: context.text.bodySmall?.copyWith(color: c.bg.withValues(alpha: 0.75))),
                ]),
              ),
              Icon(Icons.arrow_forward_rounded, color: c.bg),
            ]),
          ),
        ),
      ),
    );
  }
}
