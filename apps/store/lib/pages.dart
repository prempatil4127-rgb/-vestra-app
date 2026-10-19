import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'board.dart';
import 'counts.dart';
import 'picks.dart';
import 'riders.dart';
import 'stock.dart';

// Store Console's menu. Each role sees only its own pages (the plan's "what each role can do"); the server checks the
// role again on every call. Pages still to come say which phase brings them.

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

typedef _Entry = (String label, IconData icon, String? group, Set<String> roles, int phase, String what);

const List<_Entry> _menu = [
  ('My picks', Icons.shopping_basket_outlined, 'Orders', {_picker}, 1,
      'The orders given to you, a pick list in shelf order, scan each piece, pack and label.'),
  ('Live board', Icons.dashboard_outlined, 'Orders', {_assistant, _manager, _fleet}, 1,
      'Orders by stage and their timers, who is picking what, riders at the store, and alerts.'),
  ('Orders', Icons.receipt_long_outlined, 'Orders', {_assistant, _manager}, 1,
      'Every order at this store, its picker and timeline; move an order to another picker.'),
  ('Pickers', Icons.groups_outlined, 'Orders', {_assistant, _manager}, 1,
      'Who is clocked in, on a break or offline, and how fast each picker is today.'),
  ('Receiving', Icons.local_shipping_outlined, 'Stock', {_picker, _assistant, _manager}, 2,
      'Receive brand shipments, then put each item away on its shelf.'),
  ('Shelves & stock', Icons.inventory_2_outlined, 'Stock', {_picker, _assistant, _manager}, 2,
      'Stock on every shelf, moving stock between shelves, and items running low.'),
  ('Cycle counts', Icons.fact_check_outlined, 'Stock', {_picker, _assistant, _manager}, 3,
      'Today\'s shelves to count, blind counts, recounts and approving differences.'),
  ('Returns', Icons.assignment_return_outlined, 'Stock', {_picker, _assistant, _manager}, 2,
      'Pieces back from the door or after delivery: check, grade and put back on a shelf.'),
  ('Riders', Icons.two_wheeler_rounded, 'Riders', {_assistant, _manager, _fleet}, 4,
      'The store\'s riders: free, delivering, coming back, cash limit or SOS; assign and move orders.'),
  ('Rider cash', Icons.payments_outlined, 'Riders', {_assistant, _manager, _fleet}, 4,
      'Cash riders hold from pay-at-door orders, and taking it at the counter.'),
  ('Reports', Icons.insights_rounded, 'Store', {_assistant, _manager, _fleet}, 5,
      'Orders, sales, time per step, picker speed, stock accuracy and rider times; export to CSV.'),
  ('Store settings', Icons.tune_rounded, 'Store', {_assistant, _manager}, 5,
      'Store hours, pause and resume, and the rider-load auto-pause rules.'),
  ('Team', Icons.badge_outlined, 'Store', {_manager}, 5,
      'Add and remove pickers, assistant managers and fleet coordinators within your store\'s seats.'),
];

// Pages that are built so far.
final _built = <String, Widget Function(String role)>{
  'My picks': (_) => const MyPicksPage(),
  'Live board': (_) => const BoardPage(),
  'Orders': (_) => const OrdersPage(),
  'Pickers': (_) => const PickersPage(),
  'Receiving': (role) => ReceivingPage(manager: role == _manager),
  'Shelves & stock': (role) => ShelvesPage(manager: role == _manager),
  'Returns': (_) => const ReturnsPage(),
  'Cycle counts': (_) => const CountsPage(),
  'Riders': (role) => RidersPage(role: role),
  'Rider cash': (_) => const RiderCashPage(),
};

List<ConsolePage> storePages(Json me) {
  final role = me['role'] as String;
  final mine = _menu.where((e) => e.$4.contains(role)).toList();
  return [
    ConsolePage('Home', Icons.home_outlined, (_) => _Home(me: me, pages: mine)),
    for (final e in mine) ConsolePage(e.$1, e.$2, (_) => _built[e.$1]?.call(role) ?? _ComingSoon(entry: e), group: e.$3),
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
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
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
                      Text(e.$6, style: context.text.bodySmall),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (!_built.containsKey(e.$1)) StatusPill('Phase ${e.$5}', color: c.muted),
              ],
            ),
          ),
        const SizedBox(height: 12),
        Text(
          'Store Console is being built in phases. Until a page is ready, keep using the partner app\'s store mode '
          'for that work.',
          style: context.text.bodySmall,
        ),
      ],
    );
  }
}

class _ComingSoon extends StatelessWidget {
  const _ComingSoon({required this.entry});
  final _Entry entry;

  @override
  Widget build(BuildContext context) => PageFrame(
        title: entry.$1,
        subtitle: entry.$6,
        children: [
          MessagePanel(
            icon: entry.$2,
            title: 'Coming in phase ${entry.$5}',
            body: 'Until then, use the partner app\'s store mode for this.',
          ),
        ],
      );
}
