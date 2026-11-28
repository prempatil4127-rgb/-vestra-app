import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'coverage.dart';
import 'creators.dart';
import 'drops.dart';
import 'express.dart';
import 'floor_team.dart';
import 'riders.dart';
import 'sla.dart';
import 'inventory.dart';
import 'variance.dart';
import 'planogram.dart';
import 'restock.dart';
import 'store_access.dart';
import 'store_tickets.dart';
import 'storefront.dart';
import 'home_rails.dart';
import 'trucks.dart';
import 'brand_account.dart';
import 'catalog.dart';
import 'city.dart';
import 'search.dart';
import 'live_map.dart';
import 'societies.dart';
import 'special_areas.dart';
import 'sponsored.dart';
import 'ui.dart';

List<ConsolePage> opsPages({required bool admin}) => [
  ConsolePage('Dashboard', Icons.speed_rounded, (_) => const _Dashboard()),
  ConsolePage('Live map', Icons.map_rounded, (_) => const LiveMapPage()),
  // Orders and customers
  ConsolePage('Orders', Icons.receipt_long_outlined, (_) => const _Orders(), group: 'Orders'),
  ConsolePage('Late orders', Icons.timer_outlined, (_) => const LateOrdersPage(), group: 'Orders'),
  ConsolePage('Complaints', Icons.report_problem_outlined, (_) => const _Support(), group: 'Orders'),
  ConsolePage('Refunds', Icons.currency_rupee_rounded, (_) => const _Refunds(), group: 'Orders'),
  // Everything about riders
  ConsolePage('Riders', Icons.two_wheeler_rounded, (_) => const _Riders(), group: 'Riders'),
  ConsolePage('Fleet map', Icons.share_location_rounded, (_) => const FleetPage(), group: 'Riders'),
  ConsolePage('Shifts', Icons.event_available_rounded, (_) => const ShiftsPage(), group: 'Riders'),
  ConsolePage('Incentives', Icons.local_fire_department_outlined, (_) => const IncentivesPage(), group: 'Riders'),
  ConsolePage('Skips', Icons.do_not_disturb_on_outlined, (_) => const RiderSkipsPage(), group: 'Riders'),
  ConsolePage('Cash', Icons.payments_outlined, (_) => const RiderCashPage(), group: 'Riders'),
  ConsolePage('SOS desk', Icons.sos_rounded, (_) => const SosDeskPage(), group: 'Riders'),
  // Stores and where they deliver
  ConsolePage('Stores', Icons.store_mall_directory_outlined, (_) => const _Stores(), group: 'Stores'),
  ConsolePage('Zones', Icons.map_outlined, (_) => const _Zones(), group: 'Stores'),
  ConsolePage('Special areas', Icons.pentagon_outlined, (_) => const SpecialAreasPage(), group: 'Stores'),
  ConsolePage('Societies', Icons.apartment_rounded, (_) => const SocietiesPage(), group: 'Stores'),
  ConsolePage('Store access', Icons.admin_panel_settings_outlined, (_) => const StoreAccessPage(), group: 'Stores'),
  ConsolePage('Planogram', Icons.view_module_outlined, (_) => const PlanogramPage(), group: 'Stores'),
  ConsolePage('Inventory & performance', Icons.inventory_2_outlined, (_) => const InventoryPage(), group: 'Stores'),
  ConsolePage('Counts & variances', Icons.difference_outlined, (_) => const VarianceCentralPage(), group: 'Stores'),
  ConsolePage('Store tickets', Icons.confirmation_number_outlined, (_) => const StoreTicketsPage(), group: 'Stores'),
  ConsolePage('Floor team', Icons.badge_outlined, (_) => const FloorTeamPage(), group: 'Stores'),
  ConsolePage('Coverage planner', Icons.grid_on_rounded, (_) => const CoveragePage(), group: 'Stores'),
  ConsolePage('Express shelf', Icons.bolt_rounded, (_) => const ExpressPage(), group: 'Stores'),
  ConsolePage('Restock', Icons.add_shopping_cart_rounded, (_) => const RestockPage(), group: 'Stores'),
  ConsolePage('Home rails', Icons.view_carousel_outlined, (_) => const HomeRailsPage(), group: 'Catalog'),
  ConsolePage('Inbound trucks', Icons.local_shipping_outlined, (_) => const TrucksPage(), group: 'Stores'),
  // What we sell and who sells it
  ConsolePage('Categories', Icons.category_outlined, (_) => const CategoriesPage(), group: 'Catalog'),
  ConsolePage('Catalogs', Icons.account_tree_outlined, (_) => const CatalogPage(), group: 'Catalog'),
  ConsolePage('Listings', Icons.fact_check_outlined, (_) => const _Listings(), group: 'Catalog'),
  ConsolePage('Brands', Icons.storefront_outlined, (_) => const _Brands(), group: 'Catalog'),
  // How shoppers search, and the tags and synonyms that teach search their words
  ConsolePage('Search dashboard', Icons.manage_search_rounded, (_) => const SearchDashboardPage(), group: 'Search'),
  ConsolePage('Search log', Icons.list_alt_rounded, (_) => const SearchLogPage(), group: 'Search'),
  ConsolePage('Review AI tags', Icons.rate_review_outlined, (_) => const TagReviewPage(), group: 'Search'),
  ConsolePage('Products & tags', Icons.sell_outlined, (_) => const ProductTagsPage(), group: 'Search'),
  ConsolePage('Test search', Icons.science_outlined, (_) => const SearchTestPage(), group: 'Search'),
  ConsolePage('Synonyms & chips', Icons.translate_rounded, (_) => const SynonymsPage(), group: 'Search'),
  // Offers and money
  ConsolePage('Offers & coupons', Icons.local_offer_outlined, (_) => const OffersPage(), group: 'Sales & money'),
  ConsolePage('Sale drops', Icons.bolt_rounded, (_) => const DropsPage(), group: 'Sales & money'),
  ConsolePage('Sponsored', Icons.campaign_outlined, (_) => const SponsoredPage(), group: 'Sales & money'),
  ConsolePage('Payouts', Icons.account_balance_outlined, (_) => const _Payouts(), group: 'Sales & money'),
  ConsolePage('Influencers', Icons.auto_awesome_outlined, (_) => const CreatorsPage(), group: 'Sales & money'),
  // Running the console
  ConsolePage('Settings', Icons.tune_rounded, (_) => const _Settings(), group: 'Admin'),
  ConsolePage('Account deletions', Icons.person_off_outlined, (_) => const _Deletions(), group: 'Admin'),
  if (admin) ConsolePage('Team', Icons.badge_outlined, (_) => const _Team(), group: 'Admin'),
];

Color _statusColor(BuildContext context, String s) {
  final c = context.colors;
  return switch (s) {
    'delivered' || 'completed' || 'approved' || 'live' || 'processed' || 'paid' => c.ok,
    'cancelled' || 'rejected' || 'suspended' || 'failed' => c.danger,
    'placed' || 'pending' || 'pending_approval' || 'in_review' || 'return_requested' || 'open' => c.warn,
    _ => c.accent,
  };
}

Widget _pill(BuildContext context, String s) => StatusPill(humanize(s), color: _statusColor(context, s));

// Dashboard ------------------------------------------------------------------

/// "Mapbox today: 120/3000 routes, 4/100 rings, 300/5000 address lookups": today's Mapbox calls against the daily caps set in Settings.
class _MapUsage extends StatelessWidget {
  const _MapUsage();

  @override
  Widget build(BuildContext context) => Live<(List<Json>, Json)>(
    every: const Duration(seconds: 60),
    load: () async => (
      asList(await api('ops_map_usage')),
      {for (final r in asList(await api('ops_config'))) r['key'] as String: r['value']},
    ),
    wrap: (_) => const SizedBox.shrink(),
    builder: (context, data, _) {
      final (days, config) = data;
      final today = DateFormat('yyyy-MM-dd').format(DateTime.now());
      // The newest day first or last, whichever the list does: today's row by its date, else none used yet.
      final t = days.where((d) => '${d['day'] ?? d['date']}'.startsWith(today)).firstOrNull ?? const <String, dynamic>{};
      return Text(
        'Mapbox today: ${t['directions'] ?? 0}/${config['mapbox_daily_directions'] ?? 3000} routes, '
        '${t['isochrone'] ?? 0}/${config['mapbox_daily_isochrone'] ?? 100} rings, '
        '${t['geocode'] ?? 0}/${config['mapbox_daily_geocode'] ?? 5000} address lookups',
        style: context.text.bodySmall,
      );
    },
  );
}

/// Ops alerts sent to this account: riders far from the pin or out of the zone, riders gone quiet, online payment
/// switched off. Hidden while there are none.
class _Alerts extends StatelessWidget {
  const _Alerts();

  static const _icons = {
    'wrong_spot': Icons.wrong_location_outlined,
    'rider_left_zone': Icons.moving_rounded,
    'rider_silent': Icons.signal_cellular_connected_no_internet_4_bar_rounded,
    'pay_breaker': Icons.credit_card_off_rounded,
    'low_stock': Icons.inventory_2_outlined,
  };

  static String _ago(dynamic at) {
    final d = DateTime.now().difference(parseTime(at) ?? DateTime.now());
    return d.inMinutes < 1 ? 'just now' : d.inHours < 1 ? '${d.inMinutes} min ago' : d.inDays < 1 ? '${d.inHours} h ago' : dayAndTime(at);
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    every: const Duration(seconds: 60),
    load: () async => [
      for (final n in asList(await api('my_notifications'))) if (_icons.containsKey(n['kind'])) n,
    ].take(20).toList(),
    wrap: (_) => const SizedBox.shrink(),
    builder: (context, alerts, _) {
      if (alerts.isEmpty) return const SizedBox.shrink();
      final c = context.colors;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel('Alerts'),
          const SizedBox(height: 8),
          Material(
            color: c.surface,
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (final n in alerts)
                  ListTile(
                    dense: true,
                    leading: Icon(_icons[n['kind']], color: n['kind'] == 'pay_breaker' ? c.danger : c.warn),
                    title: Text('${n['title']}', style: context.text.titleSmall),
                    subtitle: Text('${n['body']}', maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: Text(_ago(n['created_at']), style: context.text.bodySmall),
                    // Alerts about an order open it; the rest have nothing more to show.
                    onTap: switch (asJson(n['data'] ?? {})['order_id']) {
                      final String id => () => showOrder(context, id),
                      _ => null,
                    },
                  ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

class _Dashboard extends StatelessWidget {
  const _Dashboard();

  @override
  Widget build(BuildContext context) => Live<Json>(
    every: const Duration(seconds: 15),
    load: () async => asJson(await api('ops_dashboard')),
    builder: (context, d, reload) {
      final t = asJson(d['today']);
      final todo = asJson(d['needs_action']);
      final c = context.colors;
      return PageFrame(
        title: 'Today in Pune',
        subtitle: 'Refreshes every 15 seconds',
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              StatTile('Orders', '${t['orders']}', onTap: () => openPage(context, 'Orders', {'today': true})),
              StatTile('Sales', rupees(t['gmv'] as num), onTap: () => openPage(context, 'Orders', {'today': true})),
              StatTile(
                'Delivered',
                '${t['delivered']}',
                onTap: () => openPage(context, 'Orders', {'today': true, 'view': 'delivered'}),
              ),
              StatTile(
                'Avg delivery',
                t['avg_delivery_min'] == null ? '—' : '${t['avg_delivery_min']} min',
                onTap: () => showRiderTimes(context),
              ),
              StatTile(
                'Cancelled',
                '${t['cancelled']}',
                tone: (t['cancelled'] as num) > 0 ? c.warn : null,
                onTap: () => openPage(context, 'Orders', {'today': true, 'status': 'cancelled'}),
              ),
              StatTile(
                'Drones flying',
                '${d['drones_in_air']}',
                tone: c.drone,
                onTap: () => openPage(context, 'Orders', {'view': 'drone_flying'}),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const PaySwitchCard(),
          const SizedBox(height: 8),
          const _MapUsage(),
          const SizedBox(height: 16),
          const _Alerts(),
          const SizedBox(height: 24),
          const SectionLabel('Needs action'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (key, one, many, page, Json? arg) in [
                ('unassigned', 'order without a rider', 'orders without a rider', 'Orders', {'view': 'unassigned'}),
                ('refunds', 'refund to approve', 'refunds to approve', 'Refunds', null),
                ('listings', 'listing to review', 'listings to review', 'Listings', null),
                ('brands', 'brand to approve', 'brands to approve', 'Brands', null),
                ('rider_kyc', 'rider KYC check', 'rider KYC checks', 'Riders', null),
                ('tickets', 'open complaint', 'open complaints', 'Complaints', null),
              ])
                InkWell(
                  borderRadius: BorderRadius.circular(99),
                  onTap: () => openPage(context, page, arg),
                  child: StatusPill(
                    '${todo[key]} ${todo[key] == 1 ? one : many}  ›',
                    color: (todo[key] as num) > 0 ? c.warn : c.muted,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 24),
          const SectionLabel('Stores'),
          const SizedBox(height: 8),
          TableCard(
            // Kept narrow enough to fit a 1280 px window beside the sidebar: riders as "free / online" (as in the store
            // card), the store's code in its tooltip.
            // "Riders" (free / online) keeps room for the Rain switch inside 1280 px.
            columns: const ['Store', 'Open', 'In queue', 'On the way', 'Late', 'Riders', 'Demand', 'Rain'],
            rows: [
              for (final s in asList(d['stores']))
                DataRow(
                  onSelectChanged: (_) => showStore(context, asJson(s)),
                  cells: [
                    DataCell(Tooltip(message: '${s['code']}', child: Text('${s['name']}', style: TextStyle(color: c.accent)))),
                    DataCell(s['open'] == true ? StatusPill('Open', color: c.ok) : StatusPill('Closed', color: c.muted)),
                    monoCell(context, '${s['queue']}'),
                    monoCell(context, '${s['on_the_way']}'),
                    monoCell(context, '${s['late']}', color: (s['late'] as num) > 0 ? c.danger : null),
                    DataCell(Tooltip(
                      message: 'Free / online',
                      child: Text('${s['riders_free'] ?? '–'} / ${s['riders_online']}', style: mono(context)),
                    )),
                    // Surge: not enough free riders for the orders waiting, so new rider orders pay the surge fee.
                    DataCell(((s['surge_fee'] as num?) ?? 0) > 0
                        ? Tooltip(
                            message: 'High demand: rider orders pay ${rupees(s['surge_fee'] as num)} more',
                            child: StatusPill('High · +${rupees(s['surge_fee'] as num)}', color: c.warn),
                          )
                        : StatusPill('Normal', color: c.ok)),
                    // Rain mode: a smaller delivery ring, more minutes and the rain fee, until it's switched off.
                    DataCell(Tooltip(
                      message: 'Rain mode: deliver closer, add time and the rain fee',
                      child: Switch(
                        value: s['rain_mode'] == true,
                        onChanged: (on) async {
                          await attempt(context, () => api('ops_set_rain_mode', {'p_store': s['id'], 'p_on': on}));
                          await reload();
                        },
                      ),
                    )),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 24),
          const SectionLabel('Running late'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'Every order is on time.',
            columns: const ['Order', 'Store', 'Status', 'Late by'],
            rows: [
              for (final o in asList(d['late_orders']))
                DataRow(
                  onSelectChanged: (_) => showOrder(context, o['id'] as String),
                  cells: [
                    monoCell(context, o['order_no'] as String),
                    DataCell(Text(o['store'] as String)),
                    DataCell(_pill(context, o['status'] as String)),
                    monoCell(context, '${o['minutes_late']} min', color: c.danger),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}

// Orders ---------------------------------------------------------------------

class _Orders extends StatefulWidget {
  const _Orders();

  @override
  State<_Orders> createState() => _OrdersState();
}

const _orderViews = {
  'active': 'In progress',
  'late': 'Running late',
  'unassigned': 'Without a rider',
  'delivered': 'Delivered',
  'drone_flying': 'Drones flying',
};

class _OrdersState extends State<_Orders> {
  String? _status;
  String _query = '';
  final _search = TextEditingController();
  // Set when opened from the dashboard or a store.
  bool _today = false;
  String? _view;
  String? _store;
  String? _storeLabel;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final arg = pageArg(context);
    if (arg != null && _store == null && _view == null && !_today && _status == null) {
      _status = arg['status'] as String?;
      _today = arg['today'] == true;
      _view = arg['view'] as String?;
      _store = arg['store'] as String?;
      _storeLabel = arg['store_label'] as String?;
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey('$_status|$_query|$_today|$_view|$_store'),
    every: const Duration(seconds: 20),
    load: () async => asList(
      await api('ops_orders', {
        'p_status': _status,
        'p_query': _query.isEmpty ? null : _query,
        'p_limit': 200,
        'p_today': _today,
        'p_view': _view,
        'p_store': _store,
      }),
    ),
    builder: (context, orders, reload) => PageFrame(
      title: 'Orders',
      actions: [
        SizedBox(
          width: 280,
          child: TextField(
            controller: _search,
            decoration: const InputDecoration(
              hintText: 'Order no, phone or name',
              prefixIcon: Icon(Icons.search_rounded),
            ),
            onSubmitted: (v) => setState(() => _query = v.trim()),
          ),
        ),
      ],
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ChoiceChip(
              avatar: const Icon(Icons.today_rounded, size: 18),
              label: const Text('Today only'),
              selected: _today,
              onSelected: (v) => setState(() => _today = v),
            ),
            if (_view != null)
              InputChip(
                label: Text(_orderViews[_view] ?? humanize(_view)),
                onDeleted: () => setState(() => _view = null),
              ),
            if (_store != null)
              InputChip(
                avatar: const Icon(Icons.store_mall_directory_outlined, size: 18),
                label: Text(_storeLabel ?? 'One store'),
                onDeleted: () => setState(() {
                  _store = null;
                  _storeLabel = null;
                }),
              ),
            Text('  ${orders.length} order${orders.length == 1 ? '' : 's'}', style: context.text.bodySmall),
          ],
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final s in [
              null,
              'confirmed',
              'picking',
              'packed',
              'out_for_delivery',
              'arrived',
              'delivered',
              'return_requested',
              'cancelled',
            ])
              ChoiceChip(
                label: Text(s == null ? 'All' : humanize(s)),
                selected: _status == s,
                onSelected: (_) => setState(() => _status = s),
              ),
          ],
        ),
        const SizedBox(height: 14),
        TableCard(
          columns: const ['Order', 'Placed', 'Customer', 'Store', 'Mode', 'Payment', 'Total', 'Rider', 'Status'],
          rows: [
            for (final o in orders)
              DataRow(
                onSelectChanged: (_) async {
                  await showOrder(context, o['id'] as String);
                  await reload();
                },
                cells: [
                  monoCell(context, o['order_no'] as String),
                  DataCell(
                    Text(
                      _booked(o)
                          ? '${dayAndTime(o['placed_at'])}\nBooked for ${dayAndTime(o['scheduled_for'])}'
                          : dayAndTime(o['placed_at']),
                    ),
                  ),
                  DataCell(Text('${o['customer'] ?? ''}\n${o['phone'] ?? ''}', style: context.text.bodySmall)),
                  DataCell(Text(o['store'] as String)),
                  DataCell(Text('${humanize(o['mode'] as String)}${o['try_at_door'] == true ? ' · try-on' : ''}')),
                  DataCell(
                    Text('${humanize(o['payment_method'] as String)} · ${humanize(o['payment_status'] as String)}'),
                  ),
                  monoCell(context, rupees(o['total'] as num)),
                  DataCell(Text(o['rider'] as String? ?? '—')),
                  DataCell(
                    o['cancel_reason'] == null
                        ? _pill(context, o['status'] as String)
                        : Tooltip(
                            message: o['cancel_reason'] as String,
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _pill(context, o['status'] as String),
                                SizedBox(
                                  width: 180,
                                  child: Text(
                                    o['cancel_reason'] as String,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: context.text.bodySmall,
                                  ),
                                ),
                              ],
                            ),
                          ),
                  ),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

/// Full order detail with timeline. Ops can cancel until the bag leaves the store.
Future<void> showOrder(BuildContext context, String id) => showDialog<void>(
  context: context,
  builder: (context) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 640, maxHeight: 760),
      child: Live<Json>(
        load: () async => asJson(await api('order_detail', {'p_order': id})),
        builder: (context, o, reload) {
          final a = asJson(o['address']);
          final d = asJson(o['delivery']);
          return ListView(
            padding: const EdgeInsets.all(24),
            shrinkWrap: true,
            children: [
              Row(
                children: [
                  Text(o['order_no'] as String, style: mono(context, size: 22, weight: FontWeight.w700)),
                  const SizedBox(width: 10),
                  _pill(context, o['status'] as String),
                  const Spacer(),
                  IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
                ],
              ),
              Text(
                '${a['name']} · +${a['phone']}\n${[a['flat'], a['tower'], a['society'], a['landmark']].whereType<String>().join(', ')}',
                style: context.text.bodyMedium,
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  StatusPill(humanize(o['delivery_mode'] as String)),
                  if (o['try_at_door'] == true) const StatusPill('Try at the door'),
                  if (_booked(o)) StatusPill('Booked for ${dayAndTime(o['scheduled_for'])}'),
                  StatusPill('${humanize(o['payment_method'] as String)} · ${humanize(o['payment_status'] as String)}'),
                  if (d['rider_name'] != null) StatusPill('Rider: ${d['rider_name']}'),
                  if (d['otp'] != null) StatusPill('Code ${d['otp']}'),
                ],
              ),
              const SizedBox(height: 16),
              const SectionLabel('Items'),
              for (final i in asList(o['items']))
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text('${i['title']} · ${i['size']} · ${i['colour']}'),
                  subtitle: Text(
                    '${i['brand']} · ${i['sku_code']}${(i['returned_qty'] as num) > 0 ? ' · ${i['returned_qty']} returned' : ''}',
                  ),
                  trailing: Text('${i['qty']} × ${rupees(i['unit_price'] as num)}', style: mono(context)),
                ),
              const Divider(),
              Text(
                'Total ${rupees(o['total'] as num)}${o['final_total'] != null ? ' · after try-on ${rupees(o['final_total'] as num)}' : ''}',
                style: context.text.titleSmall,
              ),
              if (((o['surge_fee'] as num?) ?? 0) > 0)
                Text(
                  'Delivery ${rupees(o['delivery_fee'] as num)} includes a ${rupees(o['surge_fee'] as num)} high demand fee',
                  style: context.text.bodySmall?.copyWith(color: context.colors.warn),
                ),
              for (final r in asList(o['refunds']))
                Text('Refund ${rupees(r['amount'] as num)} · ${humanize(r['status'] as String)} · ${r['reason']}'),
              if (const ['delivered', 'return_requested', 'completed'].contains(o['status']))
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => _showInvoice(context, id),
                    icon: const Icon(Icons.receipt_outlined),
                    label: const Text('Tax invoice'),
                  ),
                ),
              const SizedBox(height: 16),
              const SectionLabel('Timeline'),
              // Reloads when the order moves on (e.g. after an emergency step below).
              OrderTimeline(key: ValueKey('${o['status']}${d['status']}${d['rider_name']}${o['final_total']}'), orderId: id),
              _OrderOverride(o: o, reload: reload),
            ],
          );
        },
      ),
    ),
  ),
);

/// Placed while the store was closed and waiting for opening time.
bool _booked(Json o) => o['status'] == 'placed' && o['scheduled_for'] != null;

/// The same invoice the shopper sees in the app.
Future<void> _showInvoice(BuildContext context, String id) => showDialog<void>(
  context: context,
  builder: (context) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 560, maxHeight: 760),
      child: Live<Json>(
        load: () async => asJson(await api('order_invoice', {'p_order': id})),
        builder: (context, inv, _) => SingleChildScrollView(padding: const EdgeInsets.all(12), child: InvoicePaper(inv: inv)),
      ),
    ),
  ),
);

// Listings -------------------------------------------------------------------

class _Listings extends StatelessWidget {
  const _Listings();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('ops_review_queue')),
    builder: (context, products, reload) => PageFrame(
      title: 'Listings to review',
      subtitle: 'Check photos, prices, sizes and details before they go live.',
      children: [
        if (products.isEmpty) const MessagePanel(icon: Icons.fact_check_outlined, title: 'No listings waiting'),
        for (final p in products)
          Container(
            margin: const EdgeInsets.only(bottom: 14),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 110,
                  height: 136,
                  child: ProductSwatch(
                    hex: asList(p['skus']).firstOrNull?['colour_hex'] as String?,
                    category: p['category_slug'] as String?,
                    image: (p['images'] as List).firstOrNull as String?,
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${p['brand']} · ${p['category']}', style: context.text.bodySmall),
                      Text(p['title'] as String, style: context.text.titleLarge),
                      const SizedBox(height: 4),
                      Text(p['description'] as String? ?? 'No description', style: context.text.bodyMedium),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final s in asList(p['skus']))
                            StatusPill(
                              '${s['size']} · ${s['colour']} · ${rupees(s['price'] as num)} (MRP ${rupees(s['mrp'] as num)})',
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          FilledButton(
                            style: FilledButton.styleFrom(minimumSize: const Size(110, 44)),
                            onPressed: () async {
                              await attempt(
                                context,
                                () => api('ops_review_product', {'p_product': p['id'], 'p_approve': true}),
                              );
                              await reload();
                            },
                            child: const Text('Approve'),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: () async {
                              final note = await askText(context, 'What should the brand fix?', multiline: true);
                              if (note == null || note.trim().isEmpty || !context.mounted) return;
                              await attempt(
                                context,
                                () => api('ops_review_product', {
                                  'p_product': p['id'],
                                  'p_approve': false,
                                  'p_note': note,
                                }),
                              );
                              await reload();
                            },
                            child: const Text('Send back'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    ),
  );
}

// Brands ---------------------------------------------------------------------

class _Brands extends StatelessWidget {
  const _Brands();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('ops_brands')),
    builder: (context, brands, reload) => PageFrame(
      title: 'Brands',
      children: [
        TableCard(
          columns: const ['Brand', 'GSTIN', 'Commission', 'Live', 'In review', 'Documents', 'Status', ''],
          rows: [
            for (final b in brands)
              DataRow(
                cells: [
                  DataCell(Text('${b['name']}\n${b['legal_name'] ?? ''}', style: context.text.bodySmall)),
                  monoCell(context, b['gstin'] as String? ?? '—'),
                  DataCell(
                    Text('${b['commission_pct']}%', style: mono(context)),
                    showEditIcon: true,
                    onTap: () async {
                      final v = await askText(
                        context,
                        'Commission % for ${b['name']}',
                        initial: '${b['commission_pct']}',
                      );
                      final pct = double.tryParse(v ?? '');
                      if (pct == null || !context.mounted) return;
                      await attempt(
                        context,
                        () => api('ops_set_brand', {'p_brand': b['id'], 'p_status': b['status'], 'p_commission': pct}),
                      );
                      await reload();
                    },
                  ),
                  monoCell(context, '${b['live']}'),
                  monoCell(context, '${b['in_review']}'),
                  DataCell(
                    TextButton(
                      style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: const Size(48, 36)),
                      onPressed: () async {
                        await showDialog<void>(context: context, builder: (_) => BrandReview(brandId: b['id'] as String));
                        await reload();
                      },
                      child: Text(
                        (b['docs_to_review'] as num) > 0
                            ? 'Check ${b['docs_to_review']}'
                            : '${b['docs_approved']}/${b['docs_required']}',
                      ),
                    ),
                  ),
                  DataCell(_pill(context, b['status'] as String)),
                  DataCell(
                    PopupMenuButton<String>(
                      tooltip: 'Change status',
                      onSelected: (s) async {
                        await attempt(context, () => api('ops_set_brand', {'p_brand': b['id'], 'p_status': s}));
                        await reload();
                      },
                      itemBuilder: (_) => [
                        for (final s in ['approved', 'pending', 'suspended'])
                          PopupMenuItem(value: s, child: Text(humanize(s))),
                      ],
                    ),
                  ),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

// Riders ---------------------------------------------------------------------

class _Riders extends StatefulWidget {
  const _Riders();

  @override
  State<_Riders> createState() => _RidersState();
}

/// Our own riders and 3PL partner riders, on separate tabs.
class _RidersState extends State<_Riders> {
  String _fleet = 'own';

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    every: const Duration(seconds: 20),
    load: () async => (asList(await api('ops_riders')), asList(await api('ops_rider_partners'))),
    builder: (context, data, reload) {
      final (all, partners) = data;
      final own = _fleet == 'own';
      final riders = all.where((r) => (r['fleet'] ?? 'own') == _fleet).toList();
      final partnerNames = [for (final p in partners) p['partner'] as String];
      return PageFrame(
        title: 'Riders',
        subtitle: own
            ? 'Riders Vestra hires. They book shifts, get the hourly minimum and earn incentives. '
                  'Review their documents here before their first order.'
            : 'Riders from delivery partners. They get orders when none of our riders is free, '
                  'and go through the same document check.',
        actions: [
          FilledButton.icon(
            icon: const Icon(Icons.person_add_alt_1_rounded),
            label: Text(own ? 'Add our rider' : 'Add 3PL rider'),
            onPressed: () async {
              if (await addRider(context, fleet: _fleet, partners: partnerNames)) await reload();
            },
          ),
        ],
        children: [
          FleetTabs(
            value: _fleet,
            counts: {for (final f in riderFleets.keys) f: all.where((r) => (r['fleet'] ?? 'own') == f).length},
            onChanged: (v) => setState(() => _fleet = v ?? 'own'),
          ),
          const SizedBox(height: 16),
          if (!own && partners.isNotEmpty) ...[PartnerSummary(partners: partners), const SizedBox(height: 16)],
          TableCard(
            empty: own ? 'No riders of our own yet.' : 'No 3PL riders yet. Add one with the button above.',
            columns: [
              'Rider',
              if (!own) 'Partner',
              'Store',
              'Vehicle',
              'KYC',
              'Online',
              'Rating',
              'This week',
              'Active order',
              '',
            ],
            rows: [
              for (final r in riders)
                DataRow(
                  cells: [
                    DataCell(Text('${r['name'] ?? 'No name'}\n+${r['phone']}', style: context.text.bodySmall)),
                    if (!own) DataCell(Text(r['partner'] as String? ?? '—')),
                    DataCell(Text(r['store'] as String? ?? '—')),
                    monoCell(context, r['vehicle_no'] as String? ?? '—'),
                    DataCell(
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _pill(context, r['kyc_status'] as String),
                          if (r['kyc_status'] != 'approved')
                            Text('  ${r['docs_done']} of ${kycDocs.length} docs', style: context.text.bodySmall),
                        ],
                      ),
                    ),
                    DataCell(
                      Icon(
                        Icons.circle,
                        size: 12,
                        color: r['online'] == true ? context.colors.ok : context.colors.line,
                      ),
                    ),
                    monoCell(context, riderRating(r['rating']) ?? '—'),
                    monoCell(context, '${r['week_deliveries'] ?? 0} · ${rupees(r['week_pay'] as num? ?? 0)}'),
                    monoCell(context, r['active_order'] as String? ?? '—'),
                    DataCell(
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: r['kyc_status'] == 'approved' ? 'Documents' : 'Review documents',
                            icon: Icon(
                              Icons.fact_check_outlined,
                              size: 20,
                              color: r['kyc_status'] == 'approved' ? null : context.colors.accent,
                            ),
                            onPressed: () async {
                              await showDialog<void>(
                                context: context,
                                builder: (_) => _KycReview(userId: r['user_id'] as String),
                              );
                              await reload();
                            },
                          ),
                          IconButton(
                            tooltip: own ? 'Move to a 3PL partner' : 'Make one of our riders',
                            icon: Icon(own ? Icons.handshake_outlined : Icons.badge_outlined, size: 20),
                            onPressed: () async {
                              if (await moveRider(context, r, partners: partnerNames)) await reload();
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}

/// One rider's documents, each with its photo and Approve / Reject, and the decision for the rider.
class _KycReview extends StatelessWidget {
  const _KycReview({required this.userId});
  final String userId;

  @override
  Widget build(BuildContext context) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 900, maxHeight: 760),
      child: Live<Json>(
        load: () async => asList(await api('ops_riders')).firstWhere((r) => r['user_id'] == userId),
        wrap: (w) => SizedBox(height: 240, child: w),
        builder: (context, r, reload) {
          final c = context.colors;
          final docs = asJson(r['documents']);
          final status = r['kyc_status'] as String;
          Future<void> review(Json doc, String to) async {
            String? note;
            if (to == 'rejected') {
              note = await askText(context, 'What should the rider fix?', hint: 'e.g. The photo is blurry, take it again');
              if (note == null || note.trim().isEmpty) return;
            }
            if (!context.mounted) return;
            await attempt(context, () => api('ops_review_kyc_doc', {'p_doc': doc['id'], 'p_status': to, 'p_note': note}));
            await reload();
          }

          Future<void> decide(String to) async {
            await attempt(context, () => api('ops_set_rider_kyc', {'p_user': userId, 'p_status': to}));
            await reload();
          }

          return ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(24),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(r['name'] as String? ?? 'No name', style: context.text.headlineSmall),
                        Text(
                          '+${r['phone']} · ${r['store'] ?? 'No store'} · Bike ${r['vehicle_no'] ?? 'not added'}',
                          style: context.text.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  _pill(context, status),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: 'Close',
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 14,
                runSpacing: 14,
                children: [
                  for (final MapEntry(key: type, value: (label, _, icon)) in kycDocs.entries)
                    Container(
                      width: 260,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: docs[type]?['status'] == 'rejected' ? c.danger : c.line),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: SizedBox(
                              height: 160,
                              width: double.infinity,
                              child: docs[type] == null
                                  ? ColoredBox(color: c.tint, child: Icon(icon, color: c.muted, size: 36))
                                  : InkWell(
                                      onTap: () => showPhoto(
                                        context,
                                        PrivateImage(bucket: 'kyc', path: docs[type]['file_path'] as String, fit: BoxFit.contain),
                                      ),
                                      child: PrivateImage(bucket: 'kyc', path: docs[type]['file_path'] as String),
                                    ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(child: Text(label, style: context.text.titleSmall)),
                              if (docs[type] != null) _pill(context, docs[type]['status'] as String),
                            ],
                          ),
                          Text(
                            docs[type] == null
                                ? 'Not uploaded yet'
                                : docs[type]['status'] == 'rejected'
                                ? 'Sent back: ${docs[type]['note']}'
                                : 'Uploaded ${dayAndTime(docs[type]['uploaded_at'])}',
                            style: context.text.bodySmall,
                          ),
                          if (docs[type] != null && docs[type]['status'] == 'pending')
                            Row(
                              children: [
                                TextButton(onPressed: () => review(asJson(docs[type]), 'approved'), child: const Text('Looks good')),
                                TextButton(
                                  style: TextButton.styleFrom(foregroundColor: c.danger),
                                  onPressed: () => review(asJson(docs[type]), 'rejected'),
                                  child: const Text('Send back'),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 18),
              _BioCard(bio: asJson(r['bio'] ?? {})),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Check each photo matches the rider\'s name and is readable. Sending one back tells the rider what to fix.',
                      style: context.text.bodySmall,
                    ),
                  ),
                  if (status == 'approved')
                    OutlinedButton(onPressed: () => decide('rejected'), child: const Text('Pause rider'))
                  else
                    FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size(150, 44)),
                      onPressed: r['docs_done'] == kycDocs.length && asJson(r['bio'] ?? {})['done'] == true
                          ? () => decide('approved')
                          : null,
                      child: const Text('Approve rider'),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    ),
  );
}

/// The rider's bio data, as they entered it in the rider app.
class _BioCard extends StatelessWidget {
  const _BioCard({required this.bio});
  final Json bio;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final dob = DateTime.tryParse('${bio['date_of_birth']}');
    final age = dob == null ? null : (DateTime.now().difference(dob).inDays / 365.25).floor();
    Widget field(String label, String? value) => SizedBox(
      width: 260,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: context.text.labelSmall?.copyWith(color: c.muted)),
          const SizedBox(height: 2),
          Text(value ?? 'Not filled in', style: context.text.bodyMedium?.copyWith(color: value == null ? c.danger : null)),
        ],
      ),
    );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: bio['done'] == true ? c.line : c.warn),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text('Bio data', style: context.text.titleSmall)),
              StatusPill(bio['done'] == true ? 'Complete' : 'Missing', color: bio['done'] == true ? c.ok : c.warn),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 18,
            runSpacing: 12,
            children: [
              field('Date of birth', dob == null ? null : '${dob.day}/${dob.month}/${dob.year} ($age years)'),
              field('Blood group', bio['blood_group'] as String?),
              field('Emergency contact', bio['emergency_name'] == null ? null : '${bio['emergency_name']} · +91 ${bio['emergency_phone']}'),
              SizedBox(width: 540, child: field('Home address', bio['address'] as String?)),
            ],
          ),
        ],
      ),
    );
  }
}

// Refunds --------------------------------------------------------------------

class _Refunds extends StatefulWidget {
  const _Refunds();

  @override
  State<_Refunds> createState() => _RefundsState();
}

class _RefundsState extends State<_Refunds> {
  String _status = 'pending_approval';

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey(_status),
    load: () async => asList(await api('ops_refunds', {'p_status': _status})),
    builder: (context, refunds, reload) {
      final payable = _status == 'processing' || _status == 'failed';
      return PageFrame(
      title: 'Refunds',
      subtitle: 'Large refunds need a second person before money goes out.',
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'pending_approval', label: Text('To approve')),
              ButtonSegment(value: 'processing', label: Text('Processing')),
              ButtonSegment(value: 'processed', label: Text('Sent')),
              ButtonSegment(value: 'failed', label: Text('Failed')),
            ],
            selected: {_status},
            showSelectedIcon: false,
            onSelectionChanged: (s) => setState(() => _status = s.first),
          ),
        ),
        const SizedBox(height: 14),
        TableCard(
          empty: 'Nothing here.',
          columns: [
            'Order',
            'Customer',
            'Reason',
            'Amount',
            'Requested',
            if (payable) 'Pay to',
            if (_status == 'pending_approval' || payable) '',
          ],
          rows: [
            for (final r in refunds)
              DataRow(
                cells: [
                  monoCell(context, r['order_no'] as String),
                  DataCell(Text(r['customer'] as String? ?? '')),
                  DataCell(Text(r['reason'] as String)),
                  monoCell(context, rupees(r['amount'] as num)),
                  DataCell(Text(dayAndTime(r['created_at']))),
                  if (payable)
                    r['upi'] != null
                        ? monoCell(context, r['upi'] as String)
                        : DataCell(Text(r['cash'] == true ? 'Waiting for the shopper to pick' : '')),
                  // Paid in cash and sent to UPI by hand, or failed and sorted out by hand: close it with the reference.
                  if (payable)
                    DataCell(
                      r['upi'] != null || _status == 'failed'
                          ? OutlinedButton(
                              onPressed: () async {
                                final f = await _form(context, 'Mark ${rupees(r['amount'] as num)} paid', {'Payment reference (UTR)': ''});
                                if (f == null || !context.mounted) return;
                                await attempt(context,
                                    () => api('ops_mark_refund_paid', {'p_refund': r['id'], 'p_ref': f['Payment reference (UTR)']}));
                                await reload();
                              },
                              child: const Text('Mark paid'),
                            )
                          : const SizedBox.shrink(),
                    ),
                  if (_status == 'pending_approval')
                    DataCell(
                      FilledButton(
                        style: FilledButton.styleFrom(minimumSize: const Size(96, 40)),
                        onPressed: () async {
                          await attempt(context, () => api('ops_approve_refund', {'p_refund': r['id']}));
                          await reload();
                        },
                        child: const Text('Approve'),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ],
    );
    },
  );
}

// Stores and drone pads --------------------------------------------------------

/// A small form dialog: label -> initial value. Returns the edited values, or null if cancelled.
Future<Map<String, String>?> _form(BuildContext context, String title, Map<String, String> fields) async {
  final controllers = {for (final e in fields.entries) e.key: TextEditingController(text: e.value)};
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final e in controllers.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: TextField(
                    controller: e.value,
                    decoration: InputDecoration(labelText: e.key),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Save'),
        ),
      ],
    ),
  );
  final values = {for (final e in controllers.entries) e.key: e.value.text.trim()};
  for (final c in controllers.values) {
    c.dispose();
  }
  return ok == true ? values : null;
}

class _Stores extends StatelessWidget {
  const _Stores();

  Future<void> _editStore(BuildContext context, Json? s, Future<void> Function() reload) async {
    final v = await _form(context, s == null ? 'New store' : 'Edit ${s['name']}', {
      'Code (e.g. PNQ-KOR-01)': s?['code'] as String? ?? '',
      'Name': s?['name'] as String? ?? '',
      'Address': s?['address'] as String? ?? '',
      'Latitude': '${s?['lat'] ?? ''}',
      'Longitude': '${s?['lng'] ?? ''}',
      'Opens (HH:MM)': (s?['opens_at'] as String? ?? '08:00').substring(0, 5),
      'Closes (HH:MM)': (s?['closes_at'] as String? ?? '23:30').substring(0, 5),
    });
    if (v == null || !context.mounted) return;
    final saved = await attempt(
      context,
      () => api('ops_save_store', {
        'p': {
          'id': s?['id'],
          'code': v['Code (e.g. PNQ-KOR-01)'],
          'name': v['Name'],
          'address': v['Address'],
          'lat': double.tryParse(v['Latitude']!),
          'lng': double.tryParse(v['Longitude']!),
          'opens_at': v['Opens (HH:MM)'],
          'closes_at': v['Closes (HH:MM)'],
        },
      }),
    );
    if (saved != null) await reload();
  }

  Future<void> _editPad(BuildContext context, Json? p, Future<void> Function() reload) async {
    final v = await _form(context, p == null ? 'New drone pad' : 'Edit ${p['society']}', {
      'Society or campus': p?['society'] as String? ?? '',
      'Partner pad ID': p?['partner_pad_ref'] as String? ?? '',
      'Latitude': '${p?['lat'] ?? ''}',
      'Longitude': '${p?['lng'] ?? ''}',
      'Max payload (grams)': '${p?['max_payload_g'] ?? 2500}',
      'Flight time (minutes)': '${p?['drone_eta_min'] ?? 9}',
    });
    if (v == null || !context.mounted) return;
    final saved = await attempt(
      context,
      () => api('ops_save_pad', {
        'p': {
          'id': p?['id'],
          'society': v['Society or campus'],
          'partner_pad_ref': v['Partner pad ID'],
          'lat': double.tryParse(v['Latitude']!),
          'lng': double.tryParse(v['Longitude']!),
          'max_payload_g': int.tryParse(v['Max payload (grams)']!),
          'drone_eta_min': int.tryParse(v['Flight time (minutes)']!),
        },
      }),
    );
    if (saved != null) await reload();
  }

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    load: () async => (asList(await api('list_stores')), asList(await api('ops_pads'))),
    builder: (context, data, reload) {
      final (stores, pads) = data;
      return PageFrame(
        title: 'Stores and drone pads',
        subtitle: 'Tip: right-click a spot in Google Maps to copy its latitude and longitude.',
        actions: [
          OutlinedButton.icon(
            icon: const Icon(Icons.add_rounded),
            label: const Text('Drone pad'),
            onPressed: () => _editPad(context, null, reload),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(120, 44)),
            icon: const Icon(Icons.add_rounded),
            label: const Text('Store'),
            onPressed: () => _editStore(context, null, reload),
          ),
        ],
        children: [
          TableCard(
            empty: 'No stores yet. Add your first dark store.',
            columns: const ['Code', 'Name', 'Address', 'Hours', 'Location', ''],
            rows: [
              for (final s in stores)
                DataRow(
                  cells: [
                    monoCell(context, s['code'] as String),
                    DataCell(Text(s['name'] as String)),
                    DataCell(SizedBox(width: 240, child: Text(s['address'] as String, style: context.text.bodySmall))),
                    monoCell(
                      context,
                      '${(s['opens_at'] as String).substring(0, 5)}–${(s['closes_at'] as String).substring(0, 5)}',
                    ),
                    monoCell(
                      context,
                      '${(s['lat'] as num).toStringAsFixed(4)}, ${(s['lng'] as num).toStringAsFixed(4)}',
                    ),
                    DataCell(TextButton(onPressed: () => _editStore(context, s, reload), child: const Text('Edit'))),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 24),
          const SectionLabel('Drone pads'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'No drone pads yet. Add one when a society agrees to host a landing pad.',
            columns: const ['Society', 'Partner ID', 'Max payload', 'Flight', 'In a delivery zone', 'Active', ''],
            rows: [
              for (final p in pads)
                DataRow(
                  cells: [
                    DataCell(Text(p['society'] as String)),
                    monoCell(context, p['partner_pad_ref'] as String? ?? '—'),
                    monoCell(context, '${((p['max_payload_g'] as num) / 1000).toStringAsFixed(1)} kg'),
                    monoCell(context, '${p['drone_eta_min']} min'),
                    DataCell(_pill(context, p['served'] == true ? 'approved' : 'pending')),
                    DataCell(
                      Switch(
                        value: p['is_active'] == true,
                        onChanged: (v) async {
                          await attempt(
                            context,
                            () => api('ops_save_pad', {
                              'p': {...p, 'is_active': v},
                            }),
                          );
                          await reload();
                        },
                      ),
                    ),
                    DataCell(TextButton(onPressed: () => _editPad(context, p, reload), child: const Text('Edit'))),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}

// Zones ----------------------------------------------------------------------

class _Zones extends StatefulWidget {
  const _Zones();

  @override
  State<_Zones> createState() => _ZonesState();
}

class _ZonesState extends State<_Zones> {
  final _tiles = const MapTiles(app: 'in.vestra.console', ops: true);

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('ops_zones')),
    builder: (context, zones, reload) {
      final c = context.colors;
      List<LatLng> ring(Json z) => [
        for (final p in (asJson(z['area'])['coordinates'] as List).first as List)
          LatLng(((p as List)[1] as num).toDouble(), (p[0] as num).toDouble()),
      ];
      final all = [for (final z in zones) ...ring(z)];
      return PageFrame(
        title: 'Delivery zones',
        subtitle:
            'Each zone is the area a store delivers to, with its own fee and promised time. '
            'Draw areas street by street in the Coverage planner.',
        actions: [
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(120, 44)),
            icon: const Icon(Icons.add_rounded),
            label: const Text('Zone'),
            onPressed: () async {
              if (await _add(context)) await reload();
            },
          ),
        ],
        children: [
          if (all.isNotEmpty)
            SizedBox(
              height: 360,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: FlutterMap(
                  options: MapOptions(
                    initialCameraFit: CameraFit.bounds(
                      bounds: LatLngBounds.fromPoints(all),
                      padding: const EdgeInsets.all(30),
                    ),
                  ),
                  children: [
                    _tiles,
                    PolygonLayer(
                      polygons: [
                        for (final z in zones)
                          Polygon(
                            points: ring(z),
                            color: (z['is_active'] == true ? c.accent : c.muted).withValues(alpha: 0.18),
                            borderColor: z['is_active'] == true ? c.accent : c.muted,
                            borderStrokeWidth: 2,
                            label: z['name'] as String,
                          ),
                      ],
                    ),
                    const MapCredit(),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 16),
          TableCard(
            columns: const ['Zone', 'Store', 'Area', 'Delivery fee', 'Free above', 'Express', 'Full catalog', 'Active', ''],
            rows: [
              for (final z in zones)
                DataRow(
                  cells: [
                    DataCell(Text(z['name'] as String)),
                    DataCell(Text(z['store'] as String)),
                    monoCell(context, '${z['area_km2']} km²'),
                    monoCell(context, rupees(z['delivery_fee'] as num)),
                    monoCell(context, rupees(z['free_delivery_above'] as num)),
                    monoCell(context, '${z['rider_eta_min']} min'),
                    monoCell(context, '${z['catalog_eta_min']} min'),
                    DataCell(
                      Switch(
                        value: z['is_active'] == true,
                        onChanged: (v) async {
                          await attempt(
                            context,
                            () => api('ops_save_zone', {
                              'p': {...z, 'is_active': v},
                            }),
                          );
                          await reload();
                        },
                      ),
                    ),
                    DataCell(
                      TextButton(
                        onPressed: () async {
                          if (await _edit(context, z)) await reload();
                        },
                        child: const Text('Edit'),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );

  Future<bool> _add(BuildContext context) async {
    final stores = asList(await api('list_stores'));
    if (!context.mounted) return false;
    if (stores.isEmpty) {
      showNote(context, 'Add a store first (Stores page).');
      return false;
    }
    String store = stores.first['id'] as String;
    final name = TextEditingController();
    final radius = TextEditingController(text: '3');
    final fee = TextEditingController(text: '29');
    final free = TextEditingController(text: '999');
    final eta = TextEditingController(text: '12');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('New delivery zone'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                initialValue: store,
                decoration: const InputDecoration(labelText: 'Served by store'),
                items: [
                  for (final s in stores)
                    DropdownMenuItem(value: s['id'] as String, child: Text('${s['code']} · ${s['name']}')),
                ],
                onChanged: (v) => store = v!,
              ),
              const SizedBox(height: 10),
              TextField(
                controller: name,
                decoration: const InputDecoration(labelText: 'Zone name, e.g. Baner-Balewadi'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: radius,
                decoration: const InputDecoration(labelText: 'Radius around the store (km)'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: fee,
                decoration: const InputDecoration(labelText: 'Delivery fee (₹)'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: free,
                decoration: const InputDecoration(labelText: 'Free delivery above (₹)'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: eta,
                decoration: const InputDecoration(labelText: 'Express minutes'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return false;
    final saved = await attempt(
      context,
      () => api('ops_add_zone', {
        'p_store': store,
        'p_name': name.text,
        'p_radius_m': ((double.tryParse(radius.text) ?? 0) * 1000).round(),
        'p_delivery_fee': paiseFrom(fee.text),
        'p_free_above': paiseFrom(free.text),
        'p_eta_min': int.tryParse(eta.text),
      }),
    );
    return saved != null;
  }

  Future<bool> _edit(BuildContext context, Json z) async {
    final fee = TextEditingController(text: '${(z['delivery_fee'] as num) / 100}');
    final free = TextEditingController(text: '${(z['free_delivery_above'] as num) / 100}');
    final eta = TextEditingController(text: '${z['rider_eta_min']}');
    final catalog = TextEditingController(text: '${z['catalog_eta_min']}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Edit ${z['name']}'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: fee,
                decoration: const InputDecoration(labelText: 'Delivery fee (₹)'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: free,
                decoration: const InputDecoration(labelText: 'Free delivery above (₹)'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: eta,
                decoration: const InputDecoration(labelText: 'Express minutes'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: catalog,
                decoration: const InputDecoration(labelText: 'Full catalog minutes'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return false;
    final saved = await attempt(
      context,
      () => api('ops_save_zone', {
        'p': {
          ...z,
          'delivery_fee': paiseFrom(fee.text),
          'free_delivery_above': paiseFrom(free.text),
          'rider_eta_min': int.tryParse(eta.text),
          'catalog_eta_min': int.tryParse(catalog.text),
        },
      }),
    );
    return saved != null;
  }
}

// Payouts --------------------------------------------------------------------

class _Payouts extends StatefulWidget {
  const _Payouts();

  @override
  State<_Payouts> createState() => _PayoutsState();
}

class _PayoutsState extends State<_Payouts> {
  int _version = 0;

  /// Last full Monday-to-Sunday week.
  DateTimeRange get _lastWeek {
    final today = DateTime.now();
    final monday = DateTime(today.year, today.month, today.day).subtract(Duration(days: today.weekday - 1 + 7));
    return DateTimeRange(start: monday, end: monday.add(const Duration(days: 6)));
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey(_version),
    load: () async => asList(await api('ops_payouts')),
    builder: (context, payouts, reload) => PageFrame(
      title: 'Brand payouts',
      subtitle: 'Kept items from delivered orders, minus commission, TCS and TDS. Rates are in Settings.',
      actions: [
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size(140, 44)),
          icon: const Icon(Icons.calculate_outlined),
          label: const Text('Calculate a week'),
          onPressed: () async {
            final range = await showDateRangePicker(
              context: context,
              firstDate: DateTime(2026),
              lastDate: DateTime.now(),
              initialDateRange: _lastWeek,
            );
            if (range == null || !context.mounted) return;
            final f = DateFormat('yyyy-MM-dd');
            await attempt(
              context,
              () => api('run_payouts', {'p_start': f.format(range.start), 'p_end': f.format(range.end)}),
            );
            setState(() => _version++);
          },
        ),
      ],
      children: [
        TableCard(
          empty: 'No payouts yet. Calculate a week to create them.',
          columns: const ['Brand', 'Period', 'Sales', 'Commission', 'TCS', 'TDS', 'Net', 'Status', ''],
          rows: [
            for (final p in payouts)
              DataRow(
                cells: [
                  DataCell(Text(p['brand'] as String)),
                  DataCell(Text('${p['period_start']} → ${p['period_end']}')),
                  monoCell(context, rupees(p['gross_sales'] as num)),
                  monoCell(context, rupees(p['commission'] as num)),
                  monoCell(context, rupees(p['tcs'] as num)),
                  monoCell(context, rupees(p['tds'] as num)),
                  monoCell(context, rupees(p['net'] as num)),
                  DataCell(_pill(context, p['status'] as String)),
                  DataCell(
                    p['status'] == 'paid'
                        ? Text(p['bank_ref'] as String? ?? '', style: mono(context, size: 12))
                        : TextButton(
                            onPressed: () async {
                              final utr = await askText(
                                context,
                                'Bank reference (UTR)',
                                hint: 'UTR from the bank transfer',
                              );
                              if (utr == null || utr.trim().isEmpty || !context.mounted) return;
                              await attempt(
                                context,
                                () => api('ops_mark_payout', {
                                  'p_payout': p['id'],
                                  'p_status': 'paid',
                                  'p_bank_ref': utr,
                                }),
                              );
                              await reload();
                            },
                            child: const Text('Mark paid'),
                          ),
                  ),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

// Complaints -----------------------------------------------------------------

class _Support extends StatefulWidget {
  const _Support();

  @override
  State<_Support> createState() => _SupportState();
}

class _SupportState extends State<_Support> {
  String _status = 'open';

  Future<void> _refund(BuildContext context, Json t, Future<void> Function() reload) async {
    final kind = (complaintKinds[t['kind']] ?? complaintKinds['other']!).$1;
    final amount = await askText(
      context,
      'Refund for ${t['order_no']}',
      hint: 'Amount in ₹, up to ${rupees(t['refundable'] as num)}',
    );
    final paise = amount == null ? null : paiseFrom(amount);
    if (paise == null || !context.mounted) return;
    final r = await attempt(
      context,
      () async => asJson(
        await api('ops_refund_order', {
          'p_order': t['order_id'],
          'p_amount': paise,
          'p_reason': 'Complaint: $kind',
          'p_ticket': t['id'],
        }),
      ),
    );
    if (r == null || !context.mounted) return;
    showNote(
      context,
      r['status'] == 'pending_approval'
          ? 'Refund created. It needs a second approval in Refunds.'
          : 'Refund started and the customer is told.',
    );
    await reload();
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey(_status),
    every: const Duration(seconds: 15),
    load: () async => asList(await api('ops_tickets', {'p_status': _status})),
    builder: (context, tickets, reload) => PageFrame(
      title: 'Complaints',
      subtitle: 'Customer complaints and messages, oldest first.',
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'open', label: Text('Waiting on us')),
              ButtonSegment(value: 'pending', label: Text('Replied')),
              ButtonSegment(value: 'resolved', label: Text('Resolved')),
            ],
            selected: {_status},
            showSelectedIcon: false,
            onSelectionChanged: (s) => setState(() => _status = s.first),
          ),
        ),
        const SizedBox(height: 14),
        if (tickets.isEmpty) const MessagePanel(icon: Icons.support_agent_rounded, title: 'Inbox zero'),
        for (final t in tickets)
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon((complaintKinds[t['kind']] ?? complaintKinds['other']!).$2, color: context.colors.accent),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '${(complaintKinds[t['kind']] ?? complaintKinds['other']!).$1} · ${t['name'] ?? '+${t['phone']}'}',
                        style: context.text.titleSmall,
                      ),
                    ),
                    if (t['order_no'] != null) ...[
                      Text(t['order_no'] as String, style: mono(context)),
                      const SizedBox(width: 8),
                      _pill(context, t['order_status'] as String),
                    ],
                  ],
                ),
                for (final m in asList(t['messages']))
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${m['from'] == 'customer' ? 'Customer' : 'Vestra'} · ${clock(m['at'])}: ${m['text']}',
                          style: context.text.bodyMedium,
                        ),
                        if ((m['photos'] as List? ?? const []).isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: PhotoThumbs(
                              bucket: 'complaints',
                              paths: [for (final x in m['photos'] as List) x as String],
                              size: 88,
                            ),
                          ),
                      ],
                    ),
                  ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size(90, 40)),
                      onPressed: () async {
                        final text = await askText(context, 'Reply', multiline: true);
                        if (text == null || text.trim().isEmpty || !context.mounted) return;
                        await attempt(context, () => api('reply_ticket', {'p_ticket': t['id'], 'p_message': text}));
                        await reload();
                      },
                      child: const Text('Reply'),
                    ),
                    if ((t['refundable'] as num) > 0)
                      OutlinedButton.icon(
                        icon: const Icon(Icons.currency_rupee_rounded, size: 18),
                        label: Text('Refund (up to ${rupees(t['refundable'] as num)})'),
                        onPressed: () => _refund(context, t, reload),
                      ),
                    if (t['status'] != 'resolved')
                      OutlinedButton(
                        onPressed: () async {
                          await attempt(context, () => api('ops_resolve_ticket', {'p_ticket': t['id']}));
                          await reload();
                        },
                        child: const Text('Resolve'),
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

// Settings -------------------------------------------------------------------

const _settingHelp = {
  'store_theme': 'The customer app\'s look. "diwali" is the festival look and "default" the everyday one. Keep the quotes. Shoppers see it next time they open the app',
  'search_hints': 'Example words the customer app\'s search box cycles through ("Search "kurta"")',
  'popular_searches': '"Popular in Pune" words shown on the customer app\'s search screen',
  'surge_enabled': 'Charge a high demand fee when a store hasn\'t enough free riders for its waiting orders (true / false)',
  'surge_fee': 'High demand fee added to rider delivery during a surge, in paise (1500 = ₹15)',
  'drone_enabled': 'Turn drone delivery on or off everywhere',
  'drone_fee': 'Drone delivery fee in paise',
  'try_at_door_wait_min': 'Minutes a rider waits for try-on',
  'try_at_door_fee': 'Try-at-the-door fee in paise, paid online with every try-on order (5000 = Rs 50)',
  'maintenance': 'true shows shoppers a "Back soon" screen instead of the shop (set false to open again)',
  'maintenance_message': 'The words on the "Back soon" screen',
  'min_app_build': 'Shopper apps older than this build number are asked to update (0 = never)',
  'latest_app_build': 'Newest shopper app build number: older apps get an "update available" popup on opening (0 = never)',
  'app_update_url': 'Where the shopper app\'s Update button goes, e.g. the APK link on vestranow.com/demo (https only; empty = no button)',
  'partner_latest_build': 'Newest Partner (rider and store team) app build number: older apps get an "update available" popup on opening (0 = never)',
  'partner_update_url': 'Where the Partner app\'s Update button goes, e.g. its APK link (https only; empty = no popup)',
  'picker_latest_build': 'Newest Picker app build number: older apps get an "update available" popup on opening (0 = never)',
  'picker_update_url': 'Where the Picker app\'s Update button goes, e.g. its APK link (https only; empty = no popup)',
  'whatsapp_support': 'WhatsApp number for shopper help, with country code (e.g. 919876543210). Empty hides the button',
  'vestra_legal_name': "Vestra's registered company name, printed on invoices for delivery and try-at-door fees",
  'vestra_gstin': "Vestra's GSTIN for those invoices (15 characters). Empty prints 'not given'",
  'return_window_hours': 'Hours after delivery that returns stay open',
  'pay_at_door_max': 'Largest pay-at-door order, in paise',
  'offer_seconds': 'Seconds a rider has to accept an order',
  'batch_max_orders': 'Most orders a rider takes in one trip when nobody else is free (1 turns trips of several orders off)',
  'batch_max_drop_km': 'How close (km) a new drop must be to each drop already on a rider\'s trip to join it',
  'batch_kmph': 'Riding speed (km/h) used to check every order on a shared trip still arrives on time',
  'arrive_drop_m': 'How close (metres) a rider must be to the drop, on two pings in a row, to be marked at the door by themselves (0 = off)',
  'rider_offline_battery': 'Battery % at which a rider is taken offline, after any trip in hand (0 = off)',
  'rider_online_battery': 'Battery % a rider needs to go online again (never below the offline %)',
  'rider_min_battery': 'Riders under this battery % get no new orders (0 = off)',
  'pick_item_s': 'Seconds a piece takes to pick, for the packing estimate until a store has its own pace',
  'low_stock_alert_at': 'Tell store managers when a piece that sells is down to this many or fewer',
  'pay_breaker_min_shoppers': 'How many different shoppers must hit payment failures before online pay is switched off (1 to 100)',
  'pay_breaker_s': 'Seconds online payment stays off after a spike of failed payments',
  'order_rate_per_min': 'Most orders a shopper can place in a minute',
  'order_rate_per_hour': 'Most orders a shopper can place in an hour',
  'quote_rate_per_min': 'Most bag price checks a shopper can make in a minute',
  'drop_rate_per_min': 'Most sale-drop queue checks a shopper can make in a minute',
  'mapbox_daily_directions': 'Most Mapbox road routes a day across all apps; past it, maps show a straight line until tomorrow',
  'mapbox_daily_isochrone': 'Most Mapbox ride-time ring requests a day (Coverage planner)',
  'mapbox_user_daily_directions': 'Most Mapbox road routes one person can use in a day (0 to 1,000,000)',
  'mapbox_daily_geocode': 'Most Mapbox address lookups a day across all apps (address search and the name under the pin); past it, '
      "the shopping app shows the pin's coordinates until tomorrow",
  'mapbox_user_daily_geocode': 'Most Mapbox address lookups one shopper can use in a day',
  'arrive_store_m': 'How close (metres) a rider must be to the store, on two pings in a row, to count as here for pickup',
  'gate_m': 'How close (metres) a rider must be to a society gate to count as at the gate',
  'wrong_spot_m': 'Tell ops when a delivery is finished this many metres or more from the pin, outside its society',
  'left_zone_m': "Tell ops when a rider holding an order is this many metres outside the store's zones",
  'society_suggest_min': 'How many saved addresses close together make a society suggestion',
  'rain_ring_min': 'Rain mode: the delivery ring shrinks to doors this many riding minutes from the store',
  'rain_eta_add': 'Rain mode: minutes added to the delivery time',
  'rain_fee': 'Rain mode: fee added to each rider order, in paise (1000 = ₹10)',
  'night_from': 'Night hours start (HH:MM), when the delivery ring shrinks',
  'night_to': 'Night hours end (HH:MM)',
  'night_ring_min': 'At night: deliver only to doors this many riding minutes from the store',
  'peak_shrink_pressure': 'At peak: when orders waiting for a rider outnumber free riders by this much, the ring shrinks',
  'peak_ring_min': 'At peak: deliver only to doors this many riding minutes from the store',
  'bag_hold_min': "Minutes a shopper's bag pieces are held for them (0 = off)",
  'substitute_wait_s': 'Seconds a shopper has to say yes or no to a substitute before the item is taken off the order',
  'rider_silent_s': "Seconds a rider's app can go quiet before an order they haven't picked up yet goes to another rider (120 to 900)",
  'near_push_m': 'How close (metres) the rider must be before the shopper gets "Your rider is almost there" (100 to 3000)',
  'restock_cover_days': 'Restock: suggest an order when stock will last fewer days than this at the sales pace of the last 14 days',
  'refund_approval_above': 'Refunds above this (paise) need approval',
  'rider_base_pay': 'Rider pay per delivery, in paise',
  'rider_per_km': 'Rider pay per km, in paise',
  'arrival_radius_m': 'How close (metres) a rider must be to mark arrived; 0 turns the check off',
  'cash_limit_new': 'Most cash (paise) a new rider may hold before new orders stop (50000 = ₹500)',
  'cash_limit': 'Most cash (paise) an experienced rider may hold before new orders stop (100000 = ₹1000)',
  'cash_new_rider_deliveries': 'Deliveries a rider needs before the experienced cash limit applies',
  'rejection_limit': 'Skips a rider gets free each day. Over it they lose that day\'s bonuses (Riders → Skips)',
  'rejection_fee': 'Fee in paise for each skip over the free limit (1000 = ₹10; 0 turns fees off)',
  'back_at_store_m': 'After a delivery, how close (metres) a rider must be to their store to slide "Back at store", get new orders and hand in their cash on the floor',
  'payment_timeout_min': 'Minutes before an unpaid online order is cancelled',
  'gst_tcs_pct': 'GST TCS rate on brand sales (%). Confirm with your CA',
  'tds_194o_pct': 'Income tax TDS (194-O) rate on brand sales (%). Confirm with your CA',
  'drone_partner': 'Drone partner code',
  'env': 'Backend environment',
};

/// Why shoppers deleted their accounts. Only the reason is kept; the account itself is gone.
class _Deletions extends StatelessWidget {
  const _Deletions();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('ops_account_deletions')),
    builder: (context, rows, reload) => PageFrame(
      title: 'Account deletions',
      subtitle: 'Why shoppers left, newest first. Only the reason is kept.',
      children: [
        if (rows.isEmpty)
          const MessagePanel(icon: Icons.person_off_outlined, title: 'No one has deleted their account')
        else
          TableCard(
            columns: const ['When', 'Reason'],
            rows: [
              for (final r in rows)
                DataRow(
                  cells: [
                    DataCell(Text(dayAndTime(r['created_at']))),
                    DataCell(Text(r['reason'] as String? ?? 'No reason given')),
                  ],
                ),
            ],
          ),
      ],
    ),
  );
}

class _Settings extends StatelessWidget {
  const _Settings();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('ops_config')),
    builder: (context, rows, reload) => PageFrame(
      title: 'Settings',
      subtitle: 'Changes apply straight away, without an app release.',
      children: [
        _StoreLook(rows: rows, reload: reload),
        const SizedBox(height: 16),
        TableCard(
          columns: const ['Setting', 'What it does', 'Value', 'Shown in apps'],
          rows: [
            // The store look has its own card above.
            for (final r in rows)
              if (!_lookKeys.contains(r['key']))
              DataRow(
                cells: [
                  monoCell(context, r['key'] as String),
                  DataCell(
                    SizedBox(width: 340, child: Text(_settingHelp[r['key']] ?? '', style: context.text.bodySmall)),
                  ),
                  DataCell(
                    // Word lists read and edit as plain words; everything else as JSON.
                    SizedBox(
                      width: 320,
                      child: Text(
                        r['value'] is List ? (r['value'] as List).join(', ') : jsonEncode(r['value']),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: mono(context),
                      ),
                    ),
                    showEditIcon: true,
                    onTap: () async {
                      final list = r['value'] is List;
                      final v = await askText(
                        context,
                        r['key'] as String,
                        initial: list ? (r['value'] as List).join(', ') : jsonEncode(r['value']),
                        hint: list ? 'Words separated by commas, e.g. kurta, linen shirt, candle' : 'JSON value, e.g. 25, true or "text"',
                      );
                      if (v == null || !context.mounted) return;
                      final dynamic parsed;
                      if (list) {
                        parsed = [for (final w in v.split(',')) if (w.trim().isNotEmpty) w.trim()];
                      } else {
                        try {
                          parsed = jsonDecode(v);
                        } catch (_) {
                          showNote(context, 'That isn\'t valid. Numbers stay as 25, words need quotes like "manual".');
                          return;
                        }
                      }
                      await attempt(context, () => api('ops_set_config', {'p_key': r['key'], 'p_value': parsed}));
                      await reload();
                    },
                  ),
                  DataCell(
                    Icon(r['is_public'] == true ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 18),
                  ),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

const _lookKeys = {'store_theme', 'store_theme_from', 'store_theme_to'};

/// The customer app's look, and the days it shows. Outside the dates every app gets the everyday look.
class _StoreLook extends StatelessWidget {
  const _StoreLook({required this.rows, required this.reload});
  final List<Json> rows;
  final Future<void> Function() reload;

  dynamic _value(String key) => rows.firstWhere((r) => r['key'] == key, orElse: () => const {})['value'];

  Future<void> _save(BuildContext context, String key, Object? value) async {
    await attempt(context, () => api('ops_set_config', {'p_key': key, 'p_value': value}));
    await reload();
  }

  Future<void> _pick(BuildContext context, String key) async {
    final now = DateTime.now();
    final current = _value(key) as String?;
    final d = await showDatePicker(
      context: context,
      initialDate: current == null ? now : DateTime.parse(current),
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 2),
    );
    if (d == null || !context.mounted) return;
    await _save(context, key, DateFormat('yyyy-MM-dd').format(d));
  }

  Widget _date(BuildContext context, String label, String key) {
    final iso = _value(key) as String?;
    return SizedBox(
      width: 220,
      child: InputDecorator(
        decoration: InputDecoration(labelText: label),
        child: Row(children: [
          Expanded(child: InkWell(onTap: () => _pick(context, key), child: Text(iso == null ? 'No date' : DateFormat('d MMM y').format(DateTime.parse(iso))))),
          if (iso != null)
            IconButton(
              tooltip: 'Clear',
              visualDensity: VisualDensity.compact,
              onPressed: () => _save(context, key, null),
              icon: const Icon(Icons.close_rounded, size: 18),
            ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final look = _value('store_theme') == 'diwali' ? 'diwali' : 'default';
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Store look', style: context.text.titleMedium),
        const SizedBox(height: 4),
        Text('The customer app\'s look. With dates, the festival look shows only from the start to the end date, and the '
            'everyday look before and after. With no dates, it shows while it is switched on. Shoppers see a change the '
            'next time they open the app.', style: context.text.bodySmall),
        const SizedBox(height: 16),
        Wrap(spacing: 16, runSpacing: 16, crossAxisAlignment: WrapCrossAlignment.center, children: [
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'default', label: Text('Everyday')),
              ButtonSegment(value: 'diwali', label: Text('Diwali')),
            ],
            selected: {look},
            onSelectionChanged: (s) => _save(context, 'store_theme', s.first),
          ),
          _date(context, 'Starts', 'store_theme_from'),
          _date(context, 'Ends', 'store_theme_to'),
        ]),
      ]),
    );
  }
}

// Team -----------------------------------------------------------------------

class _Team extends StatefulWidget {
  const _Team();

  @override
  State<_Team> createState() => _TeamState();
}

class _TeamState extends State<_Team> {
  final _phone = TextEditingController();
  final _name = TextEditingController();
  String _role = 'rider';
  String? _store;
  String? _brand;

  @override
  void dispose() {
    _phone.dispose();
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    load: () async => (asList(await api('list_stores')), asList(await api('ops_brands'))),
    builder: (context, data, _) {
      final (stores, brands) = data;
      final needsStore = ['rider', 'store_staff', 'store_manager'].contains(_role);
      return PageFrame(
        title: 'Team access',
        subtitle: 'Give a mobile number a role. It applies the next time they sign in.',
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _phone,
                  decoration: const InputDecoration(labelText: 'Mobile number', prefixText: '+91 '),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _name,
                  decoration: const InputDecoration(labelText: 'Name'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: _role,
                  decoration: const InputDecoration(labelText: 'Role'),
                  items: [
                    for (final r in ['rider', 'store_staff', 'store_manager', 'brand_user', 'ops', 'admin', 'customer'])
                      DropdownMenuItem(value: r, child: Text(humanize(r))),
                  ],
                  onChanged: (v) => setState(() => _role = v!),
                ),
                if (needsStore) ...[
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: _store,
                    decoration: const InputDecoration(labelText: 'Store'),
                    items: [
                      for (final s in stores)
                        DropdownMenuItem(value: s['code'] as String, child: Text('${s['code']} · ${s['name']}')),
                    ],
                    onChanged: (v) => setState(() => _store = v),
                  ),
                ],
                if (_role == 'brand_user') ...[
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: _brand,
                    decoration: const InputDecoration(labelText: 'Brand'),
                    items: [
                      for (final b in brands)
                        DropdownMenuItem(value: b['id'] as String, child: Text(b['name'] as String)),
                    ],
                    onChanged: (v) => setState(() => _brand = v),
                  ),
                ],
                const SizedBox(height: 20),
                BusyButton(
                  onPressed: () async {
                    final r = asJson(
                      await api('admin_set_role', {
                        'p_phone': _phone.text,
                        'p_role': _role,
                        'p_store_code': needsStore ? _store : null,
                        'p_brand': _role == 'brand_user' ? _brand : null,
                        'p_name': _name.text.trim().isEmpty ? null : _name.text.trim(),
                      }),
                    );
                    if (!context.mounted) return;
                    showNote(
                      context,
                      r['invited'] == true
                          ? 'Invited. They get this role when they first sign in.'
                          : 'Updated. It applies when they next open the app.',
                    );
                    _phone.clear();
                    _name.clear();
                  },
                  child: const Text('Save access'),
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

// Emergency order controls ------------------------------------------------------------------------------------------

/// For a stuck order: each button runs the real next step (as the store or the rider would) and asks why. The change
/// and the reason show in the timeline with who made it.
class _OrderOverride extends StatelessWidget {
  const _OrderOverride({required this.o, required this.reload});
  final Json o;
  final Future<void> Function() reload;

  String get _id => o['id'] as String;

  Future<void> _run(BuildContext context, String action, String question, {Json p = const {}}) async {
    final reason = await askText(context, question, hint: 'Why? This goes in the order timeline');
    if (reason == null || reason.trim().isEmpty || !context.mounted) return;
    await attempt(
      context,
      () => api('ops_order_action', {'p_order': _id, 'p_action': action, 'p_reason': reason.trim(), 'p': p}),
    );
    await reload();
  }

  Future<void> _assign(BuildContext context) async {
    final riders = asList(await api('ops_riders')).where((r) => r['kyc_status'] == 'approved').toList()
      ..sort((a, b) => ((b['online'] == true ? 1 : 0) - (a['online'] == true ? 1 : 0)));
    if (!context.mounted) return;
    final picked = await showDialog<Json>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Give this order to'),
        children: [
          for (final r in riders)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, asJson(r)),
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.circle, size: 12, color: r['online'] == true ? context.colors.ok : context.colors.line),
                title: Text(r['name'] as String? ?? 'Rider'),
                subtitle: Text(
                  '${r['store'] ?? 'No store'} · ${r['online'] == true ? 'online' : 'offline'}'
                  '${r['active_order'] != null ? ' · has ${r['active_order']}' : ''}',
                ),
              ),
            ),
        ],
      ),
    );
    if (picked == null || !context.mounted) return;
    await _run(context, 'assign', 'Give ${o['order_no']} to ${picked['name']}?', p: {'rider_id': picked['user_id']});
  }

  Future<void> _settle(BuildContext context) async {
    final items = asList(o['items']);
    final returned = <String, int>{};
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('What did the customer hand back?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final i in items)
                Row(
                  children: [
                    Expanded(child: Text('${i['title']} · ${i['size']} · ${i['colour']} (×${i['qty']})')),
                    IconButton(
                      tooltip: 'One less handed back',
                      icon: const Icon(Icons.remove_circle_outline_rounded),
                      onPressed: (returned[i['id']] ?? 0) == 0
                          ? null
                          : () => setState(() => returned[i['id'] as String] = returned[i['id']]! - 1),
                    ),
                    Text('${returned[i['id']] ?? 0}', style: mono(context, weight: FontWeight.w700)),
                    IconButton(
                      tooltip: 'One more handed back',
                      icon: const Icon(Icons.add_circle_outline_rounded),
                      onPressed: (returned[i['id']] ?? 0) >= (i['qty'] as num)
                          ? null
                          : () => setState(() => returned[i['id'] as String] = (returned[i['id']] ?? 0) + 1),
                    ),
                  ],
                ),
              const SizedBox(height: 8),
              Text('Leave everything at 0 if they kept it all.', style: context.text.bodySmall),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Settle')),
          ],
        ),
      ),
    );
    if (ok != true || !context.mounted) return;
    await _run(
      context,
      'settle',
      'Settle the try-on for ${o['order_no']}?',
      p: {
        'returned': [
          for (final e in returned.entries)
            if (e.value > 0) {'order_item_id': e.key, 'qty': e.value},
        ],
      },
    );
  }

  Future<void> _delivered(BuildContext context) async {
    var p = <String, dynamic>{};
    if (o['payment_method'] == 'pay_at_door' && o['payment_status'] != 'paid') {
      final paid = await showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('How did the customer pay?'),
          children: [
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, 'cash'),
              child: const ListTile(
                leading: Icon(Icons.payments_outlined),
                title: Text('Cash to the rider'),
                subtitle: Text('Counts toward the rider\'s cash limit until they deposit it'),
              ),
            ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, 'upi'),
              child: const ListTile(
                leading: Icon(Icons.qr_code_2_rounded),
                title: Text('UPI'),
                subtitle: Text('Marks the bill paid. Check the money arrived'),
              ),
            ),
          ],
        ),
      );
      if (paid == null) return;
      p = {'paid': paid};
    }
    if (!context.mounted) return;
    await _run(context, 'delivered', 'Mark ${o['order_no']} delivered?', p: p);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = o['status'] as String;
    if (const ['delivered', 'completed', 'return_requested', 'cancelled'].contains(status)) return const SizedBox.shrink();
    final d = asJson(o['delivery'] ?? {});
    final ds = d['status'] as String?;
    final hasRider = d['rider_name'] != null;
    final out = const ['out_for_delivery', 'arrived', 'trying_on'].contains(status);
    final tryOn = o['try_at_door'] == true;
    final settled = o['final_total'] != null;
    Widget step(String label, VoidCallback onTap, {IconData? icon}) =>
        OutlinedButton.icon(onPressed: onTap, icon: Icon(icon ?? Icons.arrow_forward_rounded, size: 18), label: Text(label));

    return Container(
      margin: const EdgeInsets.only(top: 20),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.warn.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.warn.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.build_circle_outlined, color: c.warn),
              const SizedBox(width: 8),
              Text('Emergency controls', style: context.text.titleSmall),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'For when a rider or the system is stuck. Each button runs the real step (stock, payment, rider pay) '
            'and asks why. It shows in the timeline with your name.',
            style: context.text.bodySmall,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (status == 'confirmed') step('Start picking', () => _run(context, 'start_picking', 'Start picking ${o['order_no']}?')),
              if (status == 'confirmed' || status == 'picking')
                step('Mark packed', () => _run(context, 'packed', 'Mark ${o['order_no']} packed without the scan?')),
              if (status == 'packed' && o['delivery_mode'] == 'rider')
                step('Mark dispatched', () => _run(context, 'dispatch', 'Mark ${o['order_no']} picked up by the rider?')),
              if (status == 'out_for_delivery') step('Mark arrived', () => _run(context, 'arrived', 'Mark the rider at the door?')),
              if (out && tryOn && !settled) step('Settle try-on', () => _settle(context), icon: Icons.checkroom_rounded),
              if (out && (!tryOn || settled)) step('Mark delivered', () => _delivered(context), icon: Icons.check_circle_outline_rounded),
              if (const ['pending', 'offered', 'assigned', 'picked_up', 'arrived'].contains(ds))
                step(hasRider ? 'Change rider' : 'Assign rider', () => _assign(context), icon: Icons.two_wheeler_rounded),
              if (ds == 'offered' || ds == 'assigned')
                step('Take rider off', () => _run(context, 'unassign', 'Take the rider off ${o['order_no']}?'),
                    icon: Icons.person_remove_outlined),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(foregroundColor: c.danger, side: BorderSide(color: c.danger.withValues(alpha: 0.6))),
                onPressed: () => _run(context, 'cancel', 'Cancel ${o['order_no']}?${out ? ' The rider brings the bag back to the store.' : ''}'),
                icon: const Icon(Icons.cancel_outlined, size: 18),
                label: const Text('Cancel order'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
