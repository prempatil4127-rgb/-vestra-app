import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'board.dart';
import 'counts.dart';
import 'reports.dart';
import 'restock.dart';
import 'riders.dart';
import 'settings.dart';
import 'stock.dart';
import 'tickets.dart';
import 'variance.dart';

// Store Console's menu. Each role sees only its own pages (the plan's "what each role can do"); the server checks the
// role again on every call.

const _picker = 'store_staff';
const _assistant = 'assistant_store_manager';
const _manager = 'store_manager';
const _fleet = 'fleet_coordinator';

String roleLabel(dynamic role) => switch (role) {
  _picker => 'Picker',
  _assistant => 'Assistant manager',
  _manager => 'Store manager',
  _fleet => 'Fleet coordinator',
  _ => humanize(role as String?),
};

typedef _Entry = (String label, IconData icon, String? group, Set<String> roles, String what);

const List<_Entry> _menu = [
  (
    'Live board',
    Icons.dashboard_outlined,
    'Orders',
    {_assistant, _manager, _fleet},
    'Orders by stage and their timers, who is picking what, riders at the store, and alerts.',
  ),
  (
    'Orders',
    Icons.receipt_long_outlined,
    'Orders',
    {_assistant, _manager},
    'Every order at this store, its picker and timeline; move an order to another picker.',
  ),
  (
    'Pickers',
    Icons.groups_outlined,
    'Orders',
    {_assistant, _manager},
    'Who is clocked in, on a break or offline, their hours online and each picker\'s PPT score today and this week.',
  ),
  (
    'Receiving',
    Icons.local_shipping_outlined,
    'Stock',
    {_picker, _assistant, _manager},
    'Receive brand shipments, then put each item away on its shelf.',
  ),
  (
    'Shelves & stock',
    Icons.inventory_2_outlined,
    'Stock',
    {_picker, _assistant, _manager},
    'Stock on every shelf, moving stock between shelves, and items running low.',
  ),
  (
    'Cycle counts',
    Icons.fact_check_outlined,
    'Stock',
    {_picker, _assistant, _manager},
    'Today\'s shelves to count, blind counts, recounts and approving differences.',
  ),
  (
    'Restock',
    Icons.add_shopping_cart_rounded,
    'Stock',
    {_assistant, _manager},
    'What to reorder: sales over the last 14 days against the stock left, most urgent first.',
  ),
  (
    'Tickets',
    Icons.confirmation_number_outlined,
    'Stock',
    {_assistant, _manager},
    'Raise a ticket to Vestra about what really happened with a product: damage, missing, used, a customer not genuine.',
  ),
  (
    'Store variance',
    Icons.difference_outlined,
    'Stock',
    {_assistant, _manager},
    'Every count difference and damage by its VAR ID: approve or decline, and charge damage to a picker or rider.',
  ),
  (
    'Returns',
    Icons.assignment_return_outlined,
    'Stock',
    {_picker, _assistant, _manager},
    'Pieces back from the door or after delivery: check, grade and put back on a shelf.',
  ),
  (
    'Riders',
    Icons.two_wheeler_rounded,
    'Riders',
    {_assistant, _manager, _fleet},
    'The store\'s riders: free, delivering, coming back, cash limit or SOS; assign and move orders.',
  ),
  (
    'Rider cash',
    Icons.payments_outlined,
    'Riders',
    {_assistant, _manager, _fleet},
    'Cash riders hold from pay-at-door orders, and taking it at the counter.',
  ),
  (
    'Reports',
    Icons.insights_rounded,
    'Store',
    {_assistant, _manager, _fleet},
    'Orders, sales, time per step, picker speed, stock accuracy and rider times; export to CSV.',
  ),
  (
    'Store settings',
    Icons.tune_rounded,
    'Store',
    {_assistant, _manager},
    'Store hours, whether the store is paused, and rider-load auto-pause, as Vestra has set them.',
  ),
  (
    'Team',
    Icons.badge_outlined,
    'Store',
    {_manager},
    'Add and remove pickers, assistant managers and fleet coordinators within your store\'s seats.',
  ),
  ('My tickets', Icons.receipt_outlined, 'Store', {_picker, _assistant, _manager}, 'Tickets that name you, and replying with your side.'),
];

final _pages = <String, Widget Function(Json me)>{
  'Live board': (_) => const BoardPage(),
  'Orders': (_) => const OrdersPage(),
  'Pickers': (_) => const PickersPage(),
  'Receiving': (me) => ReceivingPage(manager: me['role'] == _manager),
  'Shelves & stock': (me) => ShelvesPage(manager: me['role'] == _manager),
  'Returns': (_) => const ReturnsPage(),
  'Cycle counts': (_) => const CountsPage(),
  'Store variance': (_) => const VariancePage(),
  'Restock': (me) => RestockPage(storeName: '${asJson(me['store'])['name']}'),
  'Tickets': (_) => const TicketsPage(),
  'My tickets': (_) => const MyTicketsPage(),
  'Riders': (me) => RidersPage(role: me['role'] as String),
  'Rider cash': (_) => const RiderCashPage(),
  'Reports': (me) => ReportsPage(storeName: '${asJson(me['store'])['name']}'),
  'Store settings': (_) => const StoreSettingsPage(),
  'Team': (me) => TeamPage(storeId: '${asJson(me['store'])['id']}'),
};

List<ConsolePage> storePages(Json me) {
  final role = me['role'] as String;
  final mine = _menu.where((e) => e.$4.contains(role)).toList();
  return [
    ConsolePage('Home', Icons.home_outlined, (_) => _Home(me: me, pages: mine)),
    for (final e in mine) ConsolePage(e.$1, e.$2, (_) => _pages[e.$1]!(me), group: e.$3),
  ];
}

class _Home extends StatelessWidget {
  const _Home({required this.me, required this.pages});
  final Json me;
  final List<_Entry> pages;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final store = asJson(me['store']);
    final first = (me['full_name'] as String?)?.split(' ').first;
    return PageFrame(
      title: first == null ? 'Welcome' : 'Hello, $first',
      subtitle: '${store['name']} · ${store['code']} · ${roleLabel(me['role'])}',
      children: [
        const SectionLabel('What you can do here'),
        const SizedBox(height: 8),
        for (final e in pages)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Material(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => openPage(context, e.$1),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(e.$2, color: c.accent),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(e.$1, style: context.text.titleSmall),
                            const SizedBox(height: 2),
                            Text(e.$5, style: context.text.bodySmall),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(Icons.chevron_right_rounded, color: c.muted),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
