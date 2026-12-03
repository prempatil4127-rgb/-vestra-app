import 'creator_hub.dart';
import 'diwali_art.dart';
import 'season.dart';
import 'stylist.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'address.dart';
import 'bag.dart';
import 'creator.dart';
import 'order.dart';
import 'product.dart';
import 'brand.dart';
import 'discover.dart';
import 'drops.dart';
import 'brands.dart';
import 'effects.dart';
import 'look.dart';
import 'shop.dart';
import 'trends.dart';
import 'wallet.dart';

/// The vibes shoppers pick from, by occasion tag.
const occasionNames = {'party': 'Party tonight', 'festive': 'Festive', 'work': 'Work', 'college': 'College', 'brunch': 'Brunch'};

double get _headerH => isDiwali ? 124.0 : 108.0; // delivery time, address, wallet and bag, under the toran in Diwali; scrolls away
const _barH = 130.0; // search field and section tabs; stays pinned

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

/// The top row's Creators tab: not a shop section, so Home shows the creators hub instead of products.
const _creatorsTab = creatorsSection;

class _HomeScreenState extends State<HomeScreen> {
  String? _section; // null = All
  bool _pillCompact = false; // the floating Creators pill folds while the page scrolls down
  Json? _picked; // the occasion card picked, from Console
  String? get _occasion => _picked?['tag'] as String?;
  int _version = 0;
  Timer? _eta; // reads the address again every minute: its delivery time moves with how many riders are free

  Json? get _current => app.sections.where((s) => s['slug'] == _section).firstOrNull;

  @override
  void initState() {
    super.initState();
    // Opens on the section the style quiz picked, when the store has it.
    final shopFor = app.me?['shop_for'];
    if (app.sections.any((s) => s['slug'] == shopFor)) _section = shopFor as String;
    WidgetsBinding.instance.addPostFrameCallback((_) => checkLocationAccess(context));
    _eta = Timer.periodic(const Duration(minutes: 1), (_) => app.loadAddresses().catchError((_) {}));
  }

  @override
  void dispose() {
    _eta?.cancel();
    super.dispose();
  }

  // The All tab ranks by what's hot this week; a section tab lists everything in it.
  Future<List<Json>> _load() async => asList(_section == null
      ? await api('trending', {'p_store': app.storeId, 'p_occasion': _occasion, 'p_limit': 40})
      : await api('browse', {'p_store': app.storeId, 'p_category': _section, 'p_occasion': _occasion, 'p_limit': 60}));

  void _pick(Json o) => setState(() => _picked = _picked?['id'] == o['id'] ? null : o);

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
          final offers = [
            for (final o in app.offers)
              if (_section == null || o['link'] == _section || (o['link'] as String? ?? '').startsWith('$_section-')) o,
          ];
          final fashion = _section == null || _section == 'women' || _section == 'men';
          final occasions = _occasionsYoursFirst();
          final glow = sectionGlow(_section);
          return Scaffold(
            floatingActionButton: _section == _creatorsTab ? null : CreatorsPill(key: ValueKey(_version), compact: _pillCompact),
            body: NotificationListener<ScrollUpdateNotification>(
              onNotification: (n) {
                final d = n.scrollDelta ?? 0;
                if (n.depth == 0 && n.metrics.axis == Axis.vertical && d.abs() > 4) {
                  final compact = d > 0 && n.metrics.pixels > 0;
                  if (compact != _pillCompact) setState(() => _pillCompact = compact);
                }
                return false;
              },
              child: RefreshIndicator(
                onRefresh: _refresh,
                edgeOffset: MediaQuery.paddingOf(context).top + _barH,
                child: CustomScrollView(slivers: [
                  SliverAppBar(
                    pinned: true,
                    automaticallyImplyLeading: false,
                    toolbarHeight: 0,
                    expandedHeight: _headerH + _barH,
                    backgroundColor: glow,
                    surfaceTintColor: Colors.transparent,
                    flexibleSpace: GlowHeader(glow: glow, child: _HeaderSpace(child: _Header(drone: _section == null))),
                    bottom: PreferredSize(
                      preferredSize: const Size.fromHeight(_barH),
                      child: Column(children: [
                        _SearchField(onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SearchScreen()))),
                        _SectionTabs(
                          selected: _section,
                          onSelected: (s) => setState(() {
                            _section = s;
                            _picked = null;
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
                        title: closedForNow(app.address) ? 'Closed here for now' : 'We\'re not in this area yet',
                        // Why, when it's this spot rather than the city (a closed area, rain, night): in plain words.
                        body: app.address?['area_msg'] as String? ??
                            'Vestra delivers in Baner, Balewadi, Hinjewadi and Wakad for now. Pick another address.',
                        action: 'Change address',
                        onAction: () => showAddressSheet(context),
                      ),
                    )
                  else if (_section == _creatorsTab) ...[
                    SliverToBoxAdapter(child: GlowTail(glow: glow, child: const SizedBox(height: 18))),
                    CreatorsHub(key: ValueKey(_version)),
                  ]
                  else ...[
                    SliverToBoxAdapter(
                      child: GlowTail(
                        glow: glow,
                        child: Column(children: [
                          const SizedBox(height: 6),
                          const _SurgeBanner(),
                          const _ActiveOrder(),
                          if (app.address?['pin_hint'] == true)
                            Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 8), child: PinHintCard(address: app.address!)),
                          // A sale drop runs for minutes, so it comes before everything that keeps.
                          if (_section == null) DropsRail(key: ValueKey('drops-${app.storeId}-$_version')),
                          if (isDiwali && _section == null) const DiwaliHero(),
                          // One edit leads the page; the rest of the offers wait in the carousel behind it.
                          if (offers.isNotEmpty) _OfferCarousel(key: ValueKey(_section), offers: offers, onTap: _openOffer),
                        ]),
                      ),
                    ),
                      if (fashion && occasions.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          isDiwali ? const FestiveHeading('The Diwali edit') : const _Heading('What are you dressing for?'),
                          if (occasions.length >= 5)
                            OccasionGrid(occasions: occasions.take(5).toList(), selected: _picked?['id'], glow: glow, onPick: _pick),
                          if (occasions.length > 5) const SizedBox(height: 12),
                          if (occasions.length != 5)
                            SizedBox(
                              height: 168,
                              child: ListView(
                                scrollDirection: Axis.horizontal,
                                padding: const EdgeInsets.fromLTRB(14, 0, 14, 4),
                                children: [
                                  for (final o in occasions.length > 5 ? occasions.skip(5) : occasions)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: _OccasionCard(occasion: o, selected: _picked?['id'] == o['id'], onTap: () => _pick(o)),
                                    ),
                                ],
                              ),
                            ),
                        ]),
                      ),
                    if (isDiwali && _section == null) SliverToBoxAdapter(child: _FestiveSpecials(key: ValueKey('festive-$_version'))),
                    if (fashion && asList(app.storefront['looks']).isNotEmpty)
                      SliverToBoxAdapter(child: _LooksRow(looks: asList(app.storefront['looks']))),
                    if (_section == null)
                      SliverToBoxAdapter(child: _NewAtVestra(key: ValueKey('new-${app.storeId}-$_version'))),
                    if (_section == null) SliverToBoxAdapter(child: _BuyAgain(key: ValueKey('again-${app.storeId}-$_version'))),
                    if (_section == null) SliverToBoxAdapter(child: RecentlyViewed(key: ValueKey(_version))),
                    // Every section's categories live in Explore; a section tab shows its own here.
                    if (_current != null) SliverToBoxAdapter(child: _CategoryGrid(section: _current)),
                    SliverToBoxAdapter(
                      child: _Heading(
                        _picked != null
                            ? _picked!['title'] as String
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
                      builder: (context, products, _) {
                        if (products.isEmpty) {
                          return const SliverToBoxAdapter(
                            child: MessagePanel(icon: Icons.checkroom_rounded, title: 'Nothing for this yet',
                                body: 'We\'re still stocking up here. Try another occasion or section.'),
                          );
                        }
                        // The offers sit after the first two rows of products, so shopping starts first.
                        final split = math.min(4, products.length);
                        Widget grid(List<Json> list, double bottom) => SliverPadding(
                              padding: EdgeInsets.fromLTRB(16, 0, 16, bottom),
                              sliver: SliverGrid.builder(
                                gridDelegate: productGridDelegate,
                                itemCount: list.length,
                                itemBuilder: (context, i) => ProductCard(product: list[i]),
                              ),
                            );
                        return SliverMainAxisGroup(slivers: [
                          grid(products.sublist(0, split), 12),
                          if (_section == null && app.coupons.isNotEmpty) const SliverToBoxAdapter(child: _CouponStrip()),
                          grid(products.sublist(split), 88), // clears the floating Creators pill
                        ]);
                      },
                    ),
                    if (isDiwali && _section == null) const SliverToBoxAdapter(child: DiwaliSignoff()),
                  ],
                ]),
              ),
            ),
          );
        },
      );
}

/// The header scrolls away under the pinned search and tabs, fading as it goes.
class _HeaderSpace extends StatelessWidget {
  const _HeaderSpace({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top;
    return LayoutBuilder(builder: (context, box) {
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
    });
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.drone});
  final bool drone;

  @override
  Widget build(BuildContext context) {
    final a = app.address;
    final opens = app.opensAt;
    const white = Colors.white;
    Widget circle(String tip, Widget icon, Widget page) => Padding(
          padding: const EdgeInsets.only(left: 8),
          child: Material(
            color: const Color(0xCC1A1216),
            shape: const CircleBorder(),
            child: IconButton(tooltip: tip, icon: icon, onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => page))),
          ),
        );
    return Padding(
      padding: EdgeInsets.fromLTRB(16, isDiwali ? 24 : 8, 14, 4),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
            // Busy (short of riders): the time is a range, and this line says why. The big line has no room for both.
            Text(app.serviceable && !app.storeBusy ? (busyEta(a) == null ? 'Vestra in' : 'Busy now. Vestra in') : 'Vestra', style: context.text.titleSmall?.copyWith(color: white, fontWeight: FontWeight.w800)),
            // The delivery time is the promise, so it leads; outside hours it says when the store opens.
            Text(
              !app.serviceable
                  // Rain, night, a busy edge or an event closure only last a while.
                  ? closedForNow(a)
                      ? 'Not right now'
                      : 'Not here yet'
                  : app.noRiders
                      ? 'Closed now'
                      : app.storeBusy
                          ? 'Busy now'
                          : opens != null
                              ? 'Opens $opens'
                              : busyEta(a) == null ? '${a?['eta_min']} minutes' : '${a!['eta_min']}–${a['eta_max']} min',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: white, fontSize: 30, fontWeight: FontWeight.w900, height: 1.1, letterSpacing: -0.5),
            ),
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => showAddressSheet(context),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(children: [
                  if (a != null) ...[Icon(labelIcon(a['label']), size: 16, color: white), const SizedBox(width: 4)],
                  Flexible(
                    child: Text.rich(
                      TextSpan(children: [
                        if (a != null) TextSpan(text: '${(a['label'] as String).toUpperCase()} - ', style: const TextStyle(fontWeight: FontWeight.w900)),
                        if (a != null) TextSpan(text: addressLine(a)),
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodyMedium?.copyWith(color: white, fontWeight: FontWeight.w700),
                    ),
                  ),
                  const Icon(Icons.arrow_drop_down_rounded, size: 24, color: white),
                  if (drone && a?['drone_available'] == true && a?['drone_reason'] != 'no_fly') Text('Drone ${a!['drone_eta_min']} min', style: context.text.labelSmall?.copyWith(color: white)),
                ]),
              ),
            ),
          ]),
        ),
        circle('Vestra wallet', const Icon(Icons.account_balance_wallet_rounded, color: white), const WalletScreen()),
        circle(
          'Your bag',
          Badge(isLabelVisible: app.bagCount > 0, label: Text('${app.bagCount}'), child: const Icon(Icons.shopping_bag_rounded, color: white)),
          const BagScreen(),
        ),
      ]),
    );
  }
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
    final hint = context.text.bodyLarge?.copyWith(color: Colors.white.withValues(alpha: 0.85), fontWeight: FontWeight.w600);
    final radius = BorderRadius.circular(16);
    const pill = Color(0xE61A1216);
    final terms = app.words('search_hints', const ['kurta', 'candle', 'kajal', 'linen shirt', 'lip tint', 'cushion']);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
      child: Row(children: [
        Expanded(
          child: Material(
          color: pill,
          shape: RoundedRectangleBorder(borderRadius: radius),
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
                  const Icon(Icons.search_rounded, color: Colors.white),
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
        const SizedBox(width: 8),
        // Ask Vestra sits beside search, one tap from anywhere on Home.
        Material(
          color: pill,
          shape: RoundedRectangleBorder(borderRadius: radius),
          child: IconButton(
            tooltip: 'Ask Vestra, your stylist',
            padding: const EdgeInsets.all(11),
            icon: Icon(Icons.auto_awesome_rounded, color: context.colors.accent),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const StylistScreen())),
          ),
        ),
      ]),
    );
  }
}

/// All, Creators, then Women / Men / Beauty / Home decor from the category tree (ops can add sections in the console).
class _SectionTabs extends StatelessWidget {
  const _SectionTabs({required this.selected, required this.onSelected});
  final String? selected;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) {
    final tabs = <(String?, String)>[(null, 'All'), for (final s in app.sections) (s['slug'] as String, s['name'] as String)];
    Widget tab((String?, String) t) =>
        _Tab(icon: sectionIcon(t.$1), label: t.$2, selected: t.$1 == selected, onTap: () => onSelected(t.$1));
    return SizedBox(
      height: 64,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        children: [
          tab(tabs.first),
          // Second, so it's on screen without scrolling the row.
          _Tab(
            icon: Icons.play_circle_outline_rounded,
            label: 'Creators',
            selected: selected == _creatorsTab,
            onTap: () => onSelected(_creatorsTab),
          ),
          for (final t in tabs.skip(1)) tab(t),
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
    final colour = selected ? Colors.white : Colors.white.withValues(alpha: 0.78);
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
            Icon(icon, color: colour),
            const SizedBox(height: 3),
            Text(label,
                style: context.text.labelMedium
                    ?.copyWith(color: colour, fontWeight: selected ? FontWeight.w800 : FontWeight.w500)),
            const SizedBox(height: 7),
            AnimatedContainer(
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeOutCubic,
              width: selected ? 34 : 0,
              height: 3,
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(2)),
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
          height: 196,
          child: PageView.builder(
            controller: _pages,
            itemCount: widget.offers.length,
            onPageChanged: (i) => setState(() => _page = i),
            itemBuilder: (context, i) => Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 10),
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
    return Material(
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
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 120, 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(o['title'] as String, maxLines: 2, style: editorial(context, size: 30, color: Colors.white)),
                if (o['subtitle'] != null) ...[
                  const SizedBox(height: 4),
                  Text(o['subtitle'] as String,
                      maxLines: 2, style: context.text.bodySmall?.copyWith(color: Colors.white.withValues(alpha: 0.92))),
                ],
                const Spacer(),
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(99)),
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
          Expanded(child: Text(text, style: editorial(context, size: 26))),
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
  Widget build(BuildContext context) => Live<Json?>(
        every: const Duration(seconds: 15),
        // The live order with its detail (the rider's position, the store and the address), for the road time.
        load: () async {
          final live = asList(await api('my_orders', {'p_limit': 5})).where((o) => _live.contains(o['status'])).firstOrNull;
          return live == null ? null : {...live, ...asJson(await api('order_detail', {'p_order': live['id']}))};
        },
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, o, reload) => o == null ? const SizedBox.shrink() : OrderRoads(order: o, builder: (road) => _card(context, o, road, reload)),
      );

  Widget _card(BuildContext context, Json o, RoadRoute? road, Future<void> Function() reload) {
    final c = context.colors;
    final status = o['status'] as String;
    final eta = until(road?.arrives ?? o['eta_at']); // the rider's live road time, as on the order screen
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
  }
}

/// The occasions to filter by, one per product tag, named as in Console. The quiz's fixed vibes stand in when Console
/// has none live.
List<(String, String)> occasionChoices() {
  final named = <String, String>{for (final o in asList(app.storefront['occasions']).reversed) '${o['tag']}': '${o['title']}'};
  final tags = {for (final o in asList(app.storefront['occasions'])) '${o['tag']}'};
  return tags.isEmpty ? [for (final e in occasionNames.entries) (e.key, e.value)] : [for (final t in tags) (t, named[t]!)];
}

/// Occasions from Console. Festivals in season stay first, then the vibes the style quiz picked, then the rest.
List<Json> _occasionsYoursFirst() {
  final mine = [for (final v in app.me?['vibes'] as List? ?? const []) '$v'];
  int rank(Json o) => o['seasonal'] == true ? 0 : mine.contains(o['tag']) ? 1 : 2;
  final all = asList(app.storefront['occasions']);
  return [for (final r in [0, 1, 2]) ...all.where((o) => rank(o) == r)];
}

/// An occasion to dress for: a real photo with its name in the magazine serif, ringed when picked.
class _OccasionCard extends StatelessWidget {
  const _OccasionCard({required this.occasion, required this.selected, required this.onTap});
  final Json occasion;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final o = occasion;
    return Semantics(
      button: true,
      selected: selected,
      label: [o['title'], o['line']].whereType<String>().join('. '),
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          width: 128,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: selected ? context.colors.accent : Colors.transparent, width: 2),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(15),
            child: Stack(fit: StackFit.expand, children: [
              ProductSwatch(hex: null, image: o['image'] as String?, radius: 0),
              // Darkens the bottom so the white words read on any photo.
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: [0.4, 1],
                    colors: [Color(0x00000000), Color(0xB8000000)],
                  ),
                ),
              ),
              Positioned(
                left: 10,
                right: 10,
                bottom: 10,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (o['seasonal'] == true)
                    Text('In season', style: editorial(context, size: 14, italic: true, color: Colors.white.withValues(alpha: 0.85))),
                  Text(o['title'] as String, maxLines: 2, style: editorial(context, size: 23, color: Colors.white)),
                  if (o['line'] case final String line) ...[
                    const SizedBox(height: 4),
                    Text(line,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.bodySmall?.copyWith(color: Colors.white.withValues(alpha: 0.88), fontSize: 11.5, height: 1.25)),
                  ],
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Shop the look: styled photos, each opening the pieces in it.
class _LooksRow extends StatelessWidget {
  const _LooksRow({required this.looks});
  final List<Json> looks;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const _Heading('Shop the look'),
        SizedBox(
          height: 236,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            itemCount: looks.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              final l = looks[i];
              final n = (l['product_ids'] as List).length;
              return Semantics(
                button: true,
                label: '${l['title']}. $n pieces',
                excludeSemantics: true,
                child: GestureDetector(
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => LookScreen(look: l))),
                  child: SizedBox(
                    width: 168,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      child: Stack(fit: StackFit.expand, children: [
                        ProductSwatch(hex: null, image: l['image'] as String?, radius: 0),
                        // Darkens the bottom so the white words read on any photo.
                        const DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              stops: [0.45, 1],
                              colors: [Color(0x00000000), Color(0xB8000000)],
                            ),
                          ),
                        ),
                        Positioned(
                          left: 12,
                          right: 12,
                          bottom: 12,
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(l['title'] as String, maxLines: 2, style: editorial(context, size: 24, color: Colors.white)),
                            const SizedBox(height: 2),
                            Text('$n pieces', style: context.text.bodySmall?.copyWith(color: Colors.white.withValues(alpha: 0.88))),
                          ]),
                        ),
                      ]),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ]);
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

  /// The shopper picked [_shown] from a chip rather than typing it.
  bool _suggested = false;

  /// Names the search on screen, so opening a result or adding one to the bag counts for it (null for guests).
  String? _event;

  /// Bumped for each new search (typed or picked); a reload for new filters alone isn't logged as another search.
  int _searches = 0, _logged = -1;

  /// The shopper's last searches on this phone, newest first.
  static const _recentKey = 'recent_searches';
  List<String> _recent = const [];

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      if (mounted) setState(() => _recent = p.getStringList(_recentKey) ?? const []);
    });
  }

  Future<void> _remember(String term) async {
    final next = [term, ..._recent.where((t) => t.toLowerCase() != term.toLowerCase())].take(8).toList();
    setState(() => _recent = next);
    await (await SharedPreferences.getInstance()).setStringList(_recentKey, next);
  }

  Future<void> _forget() async {
    setState(() => _recent = const []);
    await (await SharedPreferences.getInstance()).remove(_recentKey);
  }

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

  void _use(String term, {bool suggested = false}) {
    _query.text = term;
    FocusScope.of(context).unfocus();
    final t = term.trim();
    setState(() {
      _term = t;
      _shown = t.isEmpty ? null : t;
      _suggested = suggested;
      _searches++;
    });
    if (t.isNotEmpty) _remember(t);
  }

  /// Another saved address that the store search used delivers to, offered as "Use <label>" (null: none, or the
  /// current address is served by it).
  Json? _otherAddress;

  /// Search answered from another store than the current address's. The addresses are read again once for this search
  /// (their stores may have changed), keeping the current address: if its store is now that one, the app has
  /// switched. Otherwise the shopper is offered the saved address that store delivers to; the address never changes
  /// by itself.
  Future<void> _followStore(Json store, int n) async {
    final other = await otherAddressFor(store);
    if (!mounted || n != _searches) return;
    setState(() => _otherAddress = other);
  }

  void _track(String action, Json product) => trackSearch(_event, action, product);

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
                    ? IconButton(
                        tooltip: 'Search by photo',
                        icon: const Icon(Icons.photo_camera_outlined),
                        onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const StylistScreen(photo: true))),
                      )
                    : IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => _use('')),
              ),
            ),
          ),
        ),
        body: _query.text.trim().isEmpty
            ? ListView(padding: const EdgeInsets.all(16), children: [
                // Ready-made searches in any language, e.g. "लाल साड़ी"; set in Console under Synonyms & chips.
                Live<List<Json>>(
                  load: () async => asList(await api('search_intents')),
                  wrap: (_) => const SizedBox.shrink(),
                  builder: (context, intents, _) => intents.isEmpty
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(bottom: 20),
                          child: Wrap(spacing: 8, runSpacing: 8, children: [
                            for (final i in intents)
                              ActionChip(
                                avatar: const Icon(Icons.trending_up_rounded, size: 16),
                                label: Text(i['label'] as String),
                                onPressed: () => _use(i['query'] as String, suggested: true),
                              ),
                          ]),
                        ),
                ),
                const _AskVestraCard(),
                const SizedBox(height: 20),
                const RecentlyViewed(edge: 0),
                if (_recent.isNotEmpty) ...[
                  Row(children: [
                    const SectionLabel('Recent'),
                    const Spacer(),
                    TextButton(onPressed: _forget, child: const Text('Clear')),
                  ]),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final t in _recent)
                      ActionChip(avatar: const Icon(Icons.history_rounded, size: 16), label: Text(t), onPressed: () => _use(t)),
                  ]),
                  const SizedBox(height: 20),
                ],
                const SectionLabel('Popular in Pune'),
                const SizedBox(height: 10),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final t in app.words('popular_searches',
                      const ['kurta', 'party top', 'linen', 'lip tint', 'sunscreen', 'candle', 'cushion', 'kajal', 'shirt']))
                    ActionChip(label: Text(t), onPressed: () => _use(t, suggested: true)),
                ]),
              ])
            : _shown == null
                ? _suggestions()
            : Live<(List<Json>, List<Json>, Json, String?)>(
                key: ValueKey('$_shown|$_searches|${_filter.key}'),
                loadingLabel: 'Searching for "$_shown"…',
                load: () async {
                  // Which search this is: a newer one may start before this answer comes back.
                  final n = _searches;
                  final log = _logged < n;
                  if (log) {
                    _logged = n;
                    _otherAddress = null;
                  }
                  final categories = asList(await api('search_categories', {'p_query': _shown}));
                  final Json found;
                  try {
                    found = asJson(await api('search_products', {
                      'p_store': app.storeId,
                      'p_query': _shown,
                      'p_limit': 60,
                      'p_from_suggestion': _suggested,
                      ..._filter.args,
                      'p_log': log,
                    }));
                  } on ApiException catch (e) {
                    if (e.code != 'NOT_SERVICEABLE' && e.code != 'RATE_LIMITED') rethrow;
                    return (categories, const <Json>[], const <String, dynamic>{}, e.code);
                  }
                  final store = found['store'] is Map ? asJson(found['store']) : const <String, dynamic>{};
                  if (n == _searches && mounted) {
                    if (log) _event = found['event_id'] as String?; // kept through filter reloads
                    if (log && store['changed'] == true) _followStore(store, n); // once per search
                  }
                  return (categories, asList(found['results']), store, null);
                },
                builder: (context, found, reload) {
                  final (categories, products, store, problem) = found;
                  // After the shopper adds or changes an address, search again for it.
                  Future<void> pickAddress() async {
                    await showAddressSheet(context);
                    if (mounted) setState(() => _searches++);
                  }

                  if (problem != null) return SearchProblem(code: problem, onRetry: reload, onPickAddress: pickAddress);
                  return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (store.isNotEmpty)
                      _StoreLine(
                        store: store,
                        other: _otherAddress,
                        onUse: (a) {
                          app.useAddress(a);
                          setState(() {
                            _otherAddress = null;
                            _searches++; // search again at that address's store
                          });
                        },
                      ),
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
                              itemBuilder: (context, i) => ProductCard(
                                product: products[i],
                                onOpen: () => _track('click', products[i]),
                                onAdd: () => _track('add_to_cart', products[i]),
                              ),
                            ),
                    ),
                  ]);
                },
              ),
      );
}

/// One slim line over search results: which store they come from and how fast it delivers, whether it's closed, and
/// when search moved to the store that serves the shopper's address.
class _StoreLine extends StatelessWidget {
  const _StoreLine({required this.store, this.other, required this.onUse});
  final Json store;

  /// A saved address this store delivers to, when it isn't the one in use: offered, never switched to by itself.
  final Json? other;
  final ValueChanged<Json> onUse;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final name = store['name'] as String;
    final open = store['open'] != false;
    final eta = store['eta_min'], express = store['express_eta_min'];
    final line = !open
        ? '$name is closed right now. You can still look around.'
        : 'From $name${eta == null ? '' : ' · ${busyEta(store) ?? '$eta min'}'}${express == null || express == eta ? '' : ' (Express $express min)'}';
    return Container(
      color: open ? c.tint : c.warn.withValues(alpha: 0.14),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(open ? Icons.bolt_rounded : Icons.storefront_outlined, size: 16, color: open ? c.accent : c.warn),
          const SizedBox(width: 6),
          Expanded(child: Text(line, style: context.text.bodySmall?.copyWith(color: c.ink, fontWeight: FontWeight.w700))),
        ]),
        if (store['changed'] == true)
          Padding(
            padding: const EdgeInsets.only(left: 22, top: 2),
            child: other == null
                ? Text(
                    app.storeId == store['id']
                        ? 'Showing products from $name, the store that delivers to your address.'
                        : 'Showing products from $name.',
                    style: context.text.bodySmall)
                : Row(children: [
                    Expanded(
                      child: Text('Showing products from $name, which delivers to your ${other!['label']} address.',
                          style: context.text.bodySmall),
                    ),
                    TextButton(onPressed: () => onUse(other!), child: Text('Use ${other!['label']}')),
                  ]),
          ),
      ]),
    );
  }
}

/// Search answered from another store than the current address's. The addresses are read again (their stores may
/// have changed): null if the current address is now served by that store, else the saved address it delivers to, to
/// offer as "Use <label>". The address never changes by itself.
Future<Json?> otherAddressFor(Json store) async {
  try {
    await app.loadAddresses();
  } catch (_) {
    // the banner still says which store the results came from
  }
  return app.storeId == store['id'] ? null : app.addresses.where((a) => a['store_id'] == store['id']).firstOrNull;
}

/// Counts a search result opened ('click') or put in the bag ('add_to_cart'); never gets in the shopper's way.
void trackSearch(String? event, String action, Json product) {
  if (event != null && signedIn) {
    api('track_search_action', {'p_event': event, 'p_action': action, 'p_product': product['id']}).ignore();
  }
}

/// What search shows instead of results when it says RATE_LIMITED or NOT_SERVICEABLE.
class SearchProblem extends StatelessWidget {
  const SearchProblem({super.key, required this.code, required this.onRetry, required this.onPickAddress});
  final String code;
  final VoidCallback onRetry, onPickAddress;

  @override
  Widget build(BuildContext context) {
    if (code == 'RATE_LIMITED') {
      return MessagePanel(
        icon: Icons.hourglass_top_rounded,
        title: 'Too many searches',
        body: 'Wait a moment, then try again.',
        action: 'Try again',
        onAction: onRetry,
      );
    }
    return app.addresses.isEmpty
        ? MessagePanel(
            icon: Icons.add_location_alt_outlined,
            title: 'Add an address to see what\'s in stock near you',
            action: 'Add address',
            onAction: onPickAddress,
          )
        : MessagePanel(
            icon: Icons.wrong_location_outlined,
            title: 'We don\'t deliver here yet',
            body: 'Pick another address and we\'ll show what the nearest Vestra store has.',
            action: 'Change address',
            onAction: onPickAddress,
          );
  }
}

/// A small search box over a category or brand page. While it's empty the page shows [browse] as before; with words
/// in it, it searches only inside [scope] ({'p_category': slug} or {'p_brand': id}) with the same [filter].
class SearchWithin extends StatefulWidget {
  const SearchWithin(
      {super.key, required this.hint, required this.scope, required this.browse, this.filter = const ListFilter(), this.header = const []});
  final String hint;
  final Json scope;
  final ListFilter filter;

  /// Shown between the box and the products, e.g. category chips and filters.
  final List<Widget> header;
  final Widget browse;

  @override
  State<SearchWithin> createState() => _SearchWithinState();
}

class _SearchWithinState extends State<SearchWithin> {
  final _query = TextEditingController();
  Timer? _debounce;
  String _term = '';

  /// Names the search on screen for tracking; kept through filter reloads, like SearchScreen's.
  String? _event;

  /// The search last logged, so a reload for new filters isn't logged as another search.
  String? _logged;

  /// Bumped when the shopper takes up the address offered below, to search again at that address's store.
  int _round = 0;

  /// A saved address that the store answering the search delivers to, as SearchScreen offers it.
  Json? _otherAddress;

  String get _key => '$_term|${widget.scope.values.join(',')}|$_round';

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _search(String v) {
    _debounce?.cancel();
    if (mounted) setState(() => _term = v.trim());
  }

  void _changed(String v) {
    _debounce?.cancel();
    setState(() {}); // shows or hides the clear button
    _debounce = Timer(const Duration(milliseconds: 300), () => _search(v));
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: TextField(
            controller: _query,
            textInputAction: TextInputAction.search,
            onChanged: _changed,
            onSubmitted: _search,
            decoration: InputDecoration(
              isDense: true,
              hintText: widget.hint,
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: _query.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear search',
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () {
                        _query.clear();
                        _search('');
                      },
                    ),
            ),
          ),
        ),
        ...widget.header,
        Expanded(
          child: _term.isEmpty
              ? widget.browse
              : Live<(List<Json>, Json, String?)>(
                  key: ValueKey('$_key|${widget.filter.key}'),
                  placeholder: const SkeletonGrid(padding: EdgeInsets.fromLTRB(16, 10, 16, 24)),
                  load: () async {
                    // A newer search may start before this answer comes back: only the current one keeps its event.
                    final key = _key;
                    final log = key != _logged;
                    if (log) _otherAddress = null;
                    final Json found;
                    try {
                      found = asJson(await api('search_products', {
                        'p_store': app.storeId,
                        'p_query': _term,
                        ...widget.scope,
                        'p_limit': 60,
                        ...widget.filter.args,
                        'p_log': log,
                      }));
                    } on ApiException catch (e) {
                      if (e.code != 'NOT_SERVICEABLE' && e.code != 'RATE_LIMITED') rethrow;
                      return (const <Json>[], const <String, dynamic>{}, e.code);
                    }
                    final store = found['store'] is Map ? asJson(found['store']) : const <String, dynamic>{};
                    // Logged only once an answer arrives, so a retry after a failed call is still logged and tracked.
                    if (log && mounted && key == _key) {
                      _logged = key;
                      _event = found['event_id'] as String?;
                      if (store['changed'] == true) {
                        otherAddressFor(store).then((a) {
                          if (mounted && key == _key) setState(() => _otherAddress = a);
                        });
                      }
                    }
                    return (asList(found['results']), store, null);
                  },
                  builder: (context, found, reload) {
                    final (products, store, problem) = found;
                    if (problem != null) {
                      return SearchProblem(
                        code: problem,
                        onRetry: reload,
                        onPickAddress: () async {
                          await showAddressSheet(context);
                          if (mounted) reload();
                        },
                      );
                    }
                    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      // Only when another store answered: the page around it shows the shopper's own store.
                      if (store['changed'] == true)
                        _StoreLine(
                          store: store,
                          other: _otherAddress,
                          onUse: (a) {
                            app.useAddress(a);
                            setState(() {
                              _otherAddress = null;
                              _round++; // search again at that address's store
                            });
                          },
                        ),
                      Expanded(
                        child: products.isEmpty
                            ? MessagePanel(
                                icon: Icons.search_off_rounded,
                                title: 'No matches for "$_term" here',
                                body: 'Try another word, or clear the search to see everything.',
                              )
                            : GridView.builder(
                                padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
                                gridDelegate: productGridDelegate,
                                itemCount: products.length,
                                itemBuilder: (context, i) => ProductCard(
                                  product: products[i],
                                  onOpen: () => trackSearch(_event, 'click', products[i]),
                                  onAdd: () => trackSearch(_event, 'add_to_cart', products[i]),
                                ),
                              ),
                      ),
                    ]);
                  },
                ),
        ),
      ]);
}

/// The newest pieces in stock near you, on the All tab.
class _NewAtVestra extends StatelessWidget {
  const _NewAtVestra({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => asList(await api('browse', {'p_store': app.storeId, 'p_sort': 'new', 'p_limit': 12})),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, products, _) => ProductRail(
          title: 'New at Vestra',
          products: products,
          // A little more room than the plain title, as it follows the looks row.
          heading: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 10), child: Text('New at Vestra', style: context.text.titleLarge)),
        ),
      );
}

/// What the shopper bought before and kept, still in stock here: one tap puts the same piece back in the bag.
class _BuyAgain extends StatelessWidget {
  const _BuyAgain({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => asList(await api('buy_again', {'p_store': app.storeId, 'p_limit': 12})),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, items, _) => items.isEmpty
            ? const SizedBox.shrink()
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(padding: const EdgeInsets.fromLTRB(16, 14, 16, 10), child: Text('Buy again', style: context.text.titleLarge)),
                SizedBox(
                  height: 380,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 12),
                    itemBuilder: (context, i) {
                      final p = items[i];
                      return SizedBox(
                        width: 168,
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          Expanded(child: ProductCard(product: p)),
                          const SizedBox(height: 6),
                          OutlinedButton(
                            onPressed: () {
                              app.add(p, {'id': p['sku_id'], 'size': p['size'], 'colour': p['colour'], 'price': p['price']});
                              showNote(context, 'Added to your bag');
                            },
                            child: Text(p['size'] == 'Free' ? 'Add again' : 'Add again · ${p['size']}'),
                          ),
                        ]),
                      );
                    },
                  ),
                ),
              ]),
      );
}

/// The festival shelf: pieces tagged festive that are in stock near you.
class _FestiveSpecials extends StatelessWidget {
  const _FestiveSpecials({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => asList(await api('browse', {'p_store': app.storeId, 'p_occasion': 'festive', 'p_limit': 12})),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, products, _) => ProductRail(title: 'Festive specials', products: products, heading: const FestiveHeading('Festive specials')),
      );
}

/// The way into Ask Vestra, the stylist, at the top of search: words or a photo.
class _AskVestraCard extends StatelessWidget {
  const _AskVestraCard();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    void open({bool photo = false}) => Navigator.push(context, MaterialPageRoute(builder: (_) => StylistScreen(photo: photo)));
    return Material(
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: Ink(
        decoration: BoxDecoration(gradient: LinearGradient(colors: [c.ink, Color.lerp(c.ink, c.accent, 0.55)!])),
        child: InkWell(
          onTap: open,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
            child: Row(children: [
              Icon(Icons.auto_awesome_rounded, color: c.surface, size: 28),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Ask Vestra', style: context.text.titleMedium?.copyWith(color: c.surface, fontWeight: FontWeight.w800)),
                  Text('Your stylist. "Something for a haldi under 2000"',
                      style: context.text.bodySmall?.copyWith(color: c.surface.withValues(alpha: 0.8))),
                ]),
              ),
              IconButton.filledTonal(
                tooltip: 'Search by photo',
                onPressed: () => open(photo: true),
                icon: const Icon(Icons.photo_camera_outlined),
              ),
            ]),
          ),
        ),
      ),
    );
  }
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
                  Text('Right if you\'d wear it, left if you wouldn\'t.',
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

/// Explore: every section's categories, swipe-to-discover, what's trending and the brands.
class ExploreScreen extends StatelessWidget {
  const ExploreScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Explore')),
        body: ListenableBuilder(
          listenable: app,
          builder: (context, _) => ListView(padding: const EdgeInsets.only(bottom: 24), children: [
            _SearchField(onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SearchScreen()))),
            const _DiscoverBanner(),
            const CreatorFeedRow(),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Material(
                color: context.colors.surface,
                borderRadius: BorderRadius.circular(16),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  leading: Icon(Icons.trending_up_rounded, color: context.colors.accent),
                  title: Text('Trending near you', style: context.text.titleSmall),
                  subtitle: Text('What people near you are buying this week', style: context.text.bodySmall),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TrendsScreen())),
                ),
              ),
            ),
            const _CategoryGrid(section: null),
            _Heading('Shop by brand',
                action: 'All brands', onAction: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BrandsScreen()))),
            for (final rail in asList(app.storefront['rails'])) _BrandRail(rail: rail),
          ]),
        ),
      );
}
