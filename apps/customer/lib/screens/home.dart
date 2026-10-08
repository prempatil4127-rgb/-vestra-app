import 'dart:async';

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'account.dart';
import 'address.dart';
import 'bag.dart';
import 'order.dart';
import 'orders.dart';
import 'product.dart';

const _categories = {null: 'All', 'women': 'Women', 'men': 'Men', 'beauty': 'Beauty'};
const _occasions = {'party': 'Party tonight', 'festive': 'Festive', 'work': 'Work', 'college': 'College', 'brunch': 'Brunch'};

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  String? _category;
  String? _occasion;

  Future<List<Json>> _load() async => asList(await api('browse', {
        'p_store': app.storeId,
        'p_category': _category,
        'p_occasion': _occasion,
        'p_limit': 60,
      }));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) => Scaffold(
          bottomNavigationBar: const BagBar(),
          body: SafeArea(
            bottom: false,
            child: CustomScrollView(slivers: [
              SliverAppBar(
                floating: true,
                snap: true,
                toolbarHeight: 68,
                titleSpacing: 16,
                title: const _AddressButton(),
                actions: [
                  IconButton(
                    tooltip: 'Your orders',
                    icon: const Icon(Icons.receipt_long_outlined),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const OrdersScreen())),
                  ),
                  IconButton(
                    tooltip: 'Account',
                    icon: const Icon(Icons.person_outline_rounded),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AccountScreen())),
                  ),
                  const SizedBox(width: 6),
                ],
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
                SliverToBoxAdapter(child: _SearchField(onTap: () => _openSearch(context))),
                SliverToBoxAdapter(
                  child: _ChipRow(children: [
                    for (final e in _categories.entries)
                      ChoiceChip(
                        label: Text(e.value),
                        selected: _category == e.key,
                        onSelected: (_) => setState(() => _category = e.key),
                      ),
                  ]),
                ),
                SliverToBoxAdapter(
                  child: _ChipRow(children: [
                    for (final e in _occasions.entries)
                      FilterChip(
                        label: Text(e.value),
                        selected: _occasion == e.key,
                        onSelected: (on) => setState(() => _occasion = on ? e.key : null),
                      ),
                  ]),
                ),
                if (_category == null && _occasion == null) const SliverToBoxAdapter(child: _Hero()),
                Live<List<Json>>(
                  key: ValueKey('${app.storeId}|$_category|$_occasion'),
                  load: _load,
                  wrap: (w) => SliverToBoxAdapter(child: SizedBox(height: 320, child: w)),
                  builder: (context, products, _) => products.isEmpty
                      ? const SliverFillRemaining(
                          hasScrollBody: false,
                          child: MessagePanel(icon: Icons.checkroom_rounded, title: 'Nothing here yet',
                              body: 'New styles arrive every week. Try another filter.'),
                        )
                      : SliverPadding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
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
        ),
      );

  void _openSearch(BuildContext context) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => const SearchScreen()));
}

const productGridDelegate = SliverGridDelegateWithMaxCrossAxisExtent(
  maxCrossAxisExtent: 230,
  mainAxisSpacing: 14,
  crossAxisSpacing: 12,
  childAspectRatio: 0.56,
);

class _AddressButton extends StatelessWidget {
  const _AddressButton();

  @override
  Widget build(BuildContext context) {
    final a = app.address;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => showAddressSheet(context),
      child: Row(children: [
        Flexible(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Row(mainAxisSize: MainAxisSize.min, children: [
              Text(
                app.serviceable ? 'Delivery in ${a?['eta_min']} min' : 'Not delivering here',
                style: context.text.titleLarge?.copyWith(fontSize: 18),
              ),
              const Icon(Icons.keyboard_arrow_down_rounded),
            ]),
            Text(
              a == null ? '' : '${a['label']} · ${addressLine(a)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.bodySmall,
            ),
          ]),
        ),
      ]),
    );
  }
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
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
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

class _SearchField extends StatelessWidget {
  const _SearchField({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
        child: Material(
          color: context.colors.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: context.colors.line)),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
              child: Row(children: [
                Icon(Icons.search_rounded, color: context.colors.muted),
                const SizedBox(width: 10),
                Text('Search "linen", "kajal", "party top"',
                    style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
              ]),
            ),
          ),
        ),
      );
}

class _ChipRow extends StatelessWidget {
  const _ChipRow({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
        child: Row(children: [
          for (final c in children) Padding(padding: const EdgeInsets.only(right: 8), child: c),
        ]),
      );
}

class _Hero extends StatelessWidget {
  const _Hero();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final a = app.address!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      child: Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(20)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Fit for tonight,\nat your door in ${a['eta_min']} min.',
              style: context.text.headlineMedium?.copyWith(color: c.onAccent, height: 1.05)),
          const SizedBox(height: 8),
          Text('Try it on while the rider waits. Pay only for what you keep.',
              style: context.text.bodyMedium?.copyWith(color: c.onAccent.withValues(alpha: 0.9))),
          if (a['drone_available'] == true) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(color: c.drone, borderRadius: BorderRadius.circular(99)),
              child: Text('Drone delivery here · ${a['drone_eta_min']} min',
                  style: context.text.labelSmall?.copyWith(color: Colors.black87, letterSpacing: 0.2)),
            ),
          ],
        ]),
      ),
    );
  }
}

class ProductCard extends StatelessWidget {
  const ProductCard({super.key, required this.product});
  final Json product;

  @override
  Widget build(BuildContext context) {
    final p = product;
    final inStock = p['in_stock'] == true;
    return Opacity(
      opacity: inStock ? 1 : 0.55,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => ProductScreen(id: p['id'] as String))),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          AspectRatio(
            aspectRatio: 0.8,
            child: Hero(
              tag: 'product-${p['id']}',
              child: ProductSwatch(
                hex: p['colour_hex'] as String?,
                category: p['category'] as String?,
                image: p['image'] as String?,
                tag: !inStock ? 'Sold out' : (p['is_new'] == true ? 'New' : null),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(p['brand'] as String, style: context.text.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
          Text(p['title'] as String, style: context.text.titleSmall, maxLines: 2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 4),
          PriceTag(price: p['price'] as num, mrp: p['mrp'] as num?, size: 14),
        ]),
      ),
    );
  }
}

/// Sticky "View bag" bar shown on shopping screens when the bag has items.
class BagBar extends StatelessWidget {
  const BagBar({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          if (app.bagCount == 0) return const SizedBox.shrink();
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: FilledButton(
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BagScreen())),
                child: Row(children: [
                  Text('${app.bagCount} item${app.bagCount == 1 ? '' : 's'} · ${rupees(app.bagEstimate)}'),
                  const Spacer(),
                  const Text('View bag'),
                  const SizedBox(width: 6),
                  const Icon(Icons.arrow_forward_rounded, size: 20),
                ]),
              ),
            ),
          );
        },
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
                  for (final t in ['kurta', 'party top', 'linen', 'lip tint', 'sunscreen', 'cargo', 'kajal', 'shirt'])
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
                        body: 'Try a simpler word like "dress" or "tee".',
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
