import 'dart:async';

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'account.dart';
import 'address.dart';
import 'order.dart';
import 'orders.dart';
import 'shop.dart';

const _occasions = {'party': 'Party tonight', 'festive': 'Festive', 'work': 'Work', 'college': 'College', 'brunch': 'Brunch'};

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

  Future<List<Json>> _load() async => asList(await api('browse', {
        'p_store': app.storeId,
        'p_category': _section,
        'p_occasion': _occasion,
        'p_limit': 60,
      }));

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
          final bg = Color.alphaBlend(sectionHue(context, _section).withValues(alpha: 0.12), c.bg);
          final offers = [
            for (final o in app.offers)
              if (_section == null || o['link'] == _section || (o['link'] as String? ?? '').startsWith('$_section-')) o,
          ];
          final fashion = _section == null || _section == 'women' || _section == 'men';
          return Scaffold(
            bottomNavigationBar: const BagBar(),
            body: RefreshIndicator(
              onRefresh: _refresh,
              child: CustomScrollView(slivers: [
                SliverToBoxAdapter(child: ColoredBox(color: bg, child: SafeArea(bottom: false, child: _Header(drone: _section == null)))),
                PinnedHeaderSliver(
                  child: ColoredBox(
                    color: bg,
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      _SearchField(onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SearchScreen()))),
                      _SectionTabs(
                        selected: _section,
                        onSelected: (s) => setState(() {
                          _section = s;
                          _occasion = null;
                        }),
                      ),
                      Divider(height: 1, color: c.line),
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
                  const SliverToBoxAdapter(child: _ActiveOrder()),
                  if (offers.isNotEmpty)
                    SliverToBoxAdapter(child: _OfferCarousel(key: ValueKey(_section), offers: offers, onTap: _openOffer)),
                  if (_section == null && app.coupons.isNotEmpty) const SliverToBoxAdapter(child: _CouponStrip()),
                  SliverToBoxAdapter(child: _CategoryGrid(section: _current)),
                  if (fashion)
                    SliverToBoxAdapter(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        const _Heading('Shop by occasion'),
                        _ChipRow(children: [
                          for (final e in _occasions.entries)
                            FilterChip(
                              label: Text(e.value),
                              selected: _occasion == e.key,
                              onSelected: (on) => setState(() => _occasion = on ? e.key : null),
                            ),
                        ]),
                      ]),
                    ),
                  SliverToBoxAdapter(
                    child: _Heading(_occasion != null
                        ? _occasions[_occasion]!
                        : _current == null
                            ? 'Trending near you'
                            : 'All in ${_current!['name']}'),
                  ),
                  Live<List<Json>>(
                    key: ValueKey('${app.storeId}|$_section|$_occasion|$_version'),
                    load: _load,
                    wrap: (w) => SliverToBoxAdapter(child: SizedBox(height: 320, child: w)),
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
              ]),
            ),
          );
        },
      );
}

class _Header extends StatelessWidget {
  const _Header({required this.drone});
  final bool drone;

  @override
  Widget build(BuildContext context) {
    final a = app.address;
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
      child: Row(children: [
        Expanded(
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => showAddressSheet(context),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text('VESTRA IN', style: context.text.labelSmall?.copyWith(letterSpacing: 1.2)),
              Row(children: [
                Text(app.serviceable ? '${a?['eta_min']} minutes' : 'Not delivering here',
                    style: context.text.headlineMedium?.copyWith(fontSize: 26)),
                if (drone && a?['drone_available'] == true) ...[
                  const SizedBox(width: 8),
                  StatusPill('Drone ${a!['drone_eta_min']} min', color: c.drone),
                ],
              ]),
              Row(children: [
                Flexible(
                  child: Text(
                    a == null ? '' : '${a['label']} · ${addressLine(a)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall?.copyWith(color: c.ink),
                  ),
                ),
                const Icon(Icons.arrow_drop_down_rounded),
              ]),
            ]),
          ),
        ),
        IconButton(
          tooltip: 'Your orders',
          icon: const Icon(Icons.receipt_long_outlined),
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const OrdersScreen())),
        ),
        IconButton.filledTonal(
          tooltip: 'Account',
          icon: const Icon(Icons.person_rounded),
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AccountScreen())),
        ),
      ]),
    );
  }
}

class _SearchField extends StatelessWidget {
  const _SearchField({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
        child: Material(
          color: context.colors.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: context.colors.line)),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
              child: Row(children: [
                Icon(Icons.search_rounded, color: context.colors.muted),
                const SizedBox(width: 10),
                Text('Search "kurta", "candle", "kajal"', style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
              ]),
            ),
          ),
        ),
      );
}

/// All / Women / Men / Beauty / Home decor, from the category tree (ops can add sections in the console).
class _SectionTabs extends StatelessWidget {
  const _SectionTabs({required this.selected, required this.onSelected});
  final String? selected;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final tabs = <(String?, String)>[(null, 'All'), for (final s in app.sections) (s['slug'] as String, s['name'] as String)];
    return SizedBox(
      height: 62,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        children: [
          for (final (slug, name) in tabs)
            InkWell(
              onTap: () => onSelected(slug),
              child: Container(
                constraints: const BoxConstraints(minWidth: 72),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  border: Border(
                      bottom: BorderSide(color: slug == selected ? sectionHue(context, slug) : Colors.transparent, width: 3)),
                ),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(sectionIcon(slug), color: slug == selected ? c.ink : c.muted),
                  const SizedBox(height: 2),
                  Text(name,
                      style: context.text.labelMedium?.copyWith(
                          color: slug == selected ? c.ink : c.muted,
                          fontWeight: slug == selected ? FontWeight.w800 : FontWeight.w500)),
                ]),
              ),
            ),
        ],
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
          height: 164,
          child: PageView.builder(
            controller: _pages,
            itemCount: widget.offers.length,
            onPageChanged: (i) => setState(() => _page = i),
            itemBuilder: (context, i) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: _Banner(offer: widget.offers[i], onTap: () => widget.onTap(widget.offers[i])),
            ),
          ),
        ),
        if (widget.offers.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              for (var i = 0; i < widget.offers.length; i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 250),
                  width: i == _page ? 18 : 6,
                  height: 6,
                  margin: const EdgeInsets.symmetric(horizontal: 2),
                  decoration: BoxDecoration(color: i == _page ? c.ink : c.line, borderRadius: BorderRadius.circular(3)),
                ),
            ]),
          ),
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
    return Material(
      color: colour,
      borderRadius: BorderRadius.circular(18),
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
              Text(o['title'] as String,
                  maxLines: 2,
                  style: context.text.titleLarge?.copyWith(color: Colors.white, fontWeight: FontWeight.w800, height: 1.1)),
              if (o['subtitle'] != null) ...[
                const SizedBox(height: 4),
                Text(o['subtitle'] as String,
                    maxLines: 2, style: context.text.bodySmall?.copyWith(color: Colors.white.withValues(alpha: 0.9))),
              ],
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(99)),
                child: Text(
                  o['coupon_code'] != null ? 'Use ${o['coupon_code']}' : 'Shop now',
                  style: context.text.labelMedium?.copyWith(color: colour, fontWeight: FontWeight.w800),
                ),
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
          height: 78,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: app.coupons.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              final cp = app.coupons[i];
              final on = app.coupon == cp['code'];
              return SizedBox(
                width: 290,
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
                        CategoryThumb(category: k, size: width - 8),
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

class _ChipRow extends StatelessWidget {
  const _ChipRow({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 2),
        child: Row(children: [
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
  String _term = '';

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _changed(String v) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () => setState(() => _term = v.trim()));
  }

  void _use(String term) {
    _query.text = term;
    setState(() => _term = term);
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
              onSubmitted: (v) => setState(() => _term = v.trim()),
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
        body: _term.isEmpty
            ? ListView(padding: const EdgeInsets.all(16), children: [
                const SectionLabel('Popular in Pune'),
                const SizedBox(height: 10),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final t in ['kurta', 'party top', 'linen', 'lip tint', 'sunscreen', 'candle', 'cushion', 'kajal', 'shirt'])
                    ActionChip(label: Text(t), onPressed: () => _use(t)),
                ]),
              ])
            : Live<List<Json>>(
                key: ValueKey(_term),
                load: () async => asList(await api('browse', {'p_store': app.storeId, 'p_query': _term, 'p_limit': 60})),
                builder: (context, products, _) => products.isEmpty
                    ? MessagePanel(
                        icon: Icons.search_off_rounded,
                        title: 'No matches for "$_term"',
                        body: 'Try a simpler word like "dress" or "candle".',
                      )
                    : GridView.builder(
                        padding: const EdgeInsets.all(16),
                        gridDelegate: productGridDelegate,
                        itemCount: products.length,
                        itemBuilder: (context, i) => ProductCard(product: products[i]),
                      ),
              ),
      );
}
