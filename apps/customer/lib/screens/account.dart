import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'address.dart';
import 'brands.dart';
import 'collections.dart';
import 'poll.dart';
import 'order.dart';
import 'orders.dart';
import 'product.dart';
import 'wallet.dart';
import 'wishlist.dart';

class AccountScreen extends StatelessWidget {
  const AccountScreen({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final me = app.me ?? {};
          final phone = me['phone'] as String? ?? '';
          return Scaffold(
            appBar: AppBar(title: const Text('Account')),
            body: ListView(padding: const EdgeInsets.all(16), children: [
              Text(me['full_name'] as String? ?? '', style: context.text.headlineSmall),
              if (phone.length == 12) Text('+91 ${phone.substring(2, 7)} ${phone.substring(7)}', style: mono(context, color: context.colors.muted)),
              // shortcut: the language choice is hidden until the app is translated into Hindi and Marathi.
              const SizedBox(height: 20),
              Card(
                child: Column(children: [
                  _Link(
                    icon: Icons.account_balance_wallet_outlined,
                    label: 'Vestra wallet',
                    detail: app.walletBalance > 0 ? rupees(app.walletBalance) : null,
                    page: const WalletScreen(),
                  ),
                  _Link(icon: Icons.people_alt_outlined, label: 'Invite friends', page: const ReferScreen()),
                  _Link(icon: Icons.favorite_border_rounded, label: 'Wishlist', page: const WishlistScreen()),
                  _Link(icon: Icons.collections_bookmark_outlined, label: 'Collections', page: const CollectionsScreen()),
                  _Link(icon: Icons.how_to_vote_outlined, label: "Vote on a friend's picks", onTap: () => openPollByCode(context)),
                  _Link(icon: Icons.storefront_outlined, label: 'All brands', page: const BrandsScreen()),
                  _Link(icon: Icons.receipt_long_outlined, label: 'Your orders', page: const OrdersScreen()),
                  _Link(icon: Icons.report_problem_outlined, label: 'Complaints & help', page: const HelpScreen()),
                  _Link(icon: Icons.currency_rupee_rounded, label: 'Refunds', page: const RefundsScreen()),
                  _Link(icon: Icons.location_on_outlined, label: 'Saved addresses', onTap: () => showAddressSheet(context)),
                  _Link(icon: Icons.notifications_none_rounded, label: 'Notifications', page: const NotificationsScreen()),
                  _Link(icon: Icons.tune_rounded, label: 'Notification settings', page: const AlertSettingsScreen()),
                  _Link(
                    icon: Icons.no_photography_outlined,
                    label: 'Delete my try-on photos',
                    onTap: () => attempt(context, () async {
                      if (!await confirm(context, 'Delete your try-on photos?',
                          'Your photos and AI try-on pictures are removed now. This can\'t be undone.',
                          yes: 'Delete', no: 'Keep')) {
                        return;
                      }
                      final paths = [for (final p in await api('tryon_forget') as List) '$p'];
                      await removePrivate('tryon', paths);
                      if (context.mounted) showNote(context, paths.isEmpty ? 'You have no try-on photos.' : 'Deleted.');
                    }),
                  ),
                ]),
              ),
              const SizedBox(height: 20),
              const SectionLabel('Appearance'),
              const SizedBox(height: 8),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'system', label: Text('Phone'), icon: Icon(Icons.brightness_auto_rounded)),
                  ButtonSegment(value: 'light', label: Text('Light'), icon: Icon(Icons.light_mode_rounded)),
                  ButtonSegment(value: 'dark', label: Text('Dark'), icon: Icon(Icons.dark_mode_rounded)),
                ],
                selected: {app.appearance},
                onSelectionChanged: (v) => attempt(context, () => app.setAppearance(v.first)),
              ),
              const SizedBox(height: 20),
              BusyButton(
                outlined: true,
                onPressed: () async {
                  if (!await confirm(context, 'Sign out?', 'Your bag will be emptied.', yes: 'Sign out', no: 'Stay')) return;
                  await signOut();
                  if (context.mounted) Navigator.of(context).popUntil((r) => r.isFirst);
                },
                child: const Text('Sign out'),
              ),
              const SizedBox(height: 8),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: context.colors.danger),
                onPressed: () => _deleteAccount(context),
                child: const Text('Delete my account'),
              ),
            ]),
          );
        },
      );
}

class _Link extends StatelessWidget {
  const _Link({required this.icon, required this.label, this.page, this.onTap, this.detail});
  final IconData icon;
  final String label;

  /// Shown before the arrow, e.g. the wallet balance.
  final String? detail;
  final Widget? page;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(icon),
        title: Text(label, style: context.text.titleSmall),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (detail != null) Text(detail!, style: mono(context, weight: FontWeight.w700, color: context.colors.ok)),
          const Icon(Icons.chevron_right_rounded),
        ]),
        onTap: onTap ?? () => Navigator.push(context, MaterialPageRoute(builder: (_) => page!)),
      );
}

class NotificationsScreen extends StatelessWidget {
  const NotificationsScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Notifications')),
        body: Live<List<Json>>(
          load: () async {
            final list = asList(await api('my_notifications'));
            await api('mark_notifications_read');
            return list;
          },
          builder: (context, items, _) => items.isEmpty
              ? const MessagePanel(icon: Icons.notifications_none_rounded, title: 'You\'re all caught up', body: 'Order updates, price drops and replies from us show up here.')
              : ListView.separated(
                  itemCount: items.length,
                  separatorBuilder: (_, _) => const Divider(),
                  itemBuilder: (context, i) {
                    final n = items[i];
                    return ListTile(
                      leading: Icon(n['read'] == true ? Icons.notifications_none_rounded : Icons.notifications_active_rounded,
                          color: n['read'] == true ? context.colors.muted : context.colors.accent),
                      title: Text(n['title'] as String, style: context.text.titleSmall),
                      subtitle: Text('${n['body']}\n${dayAndTime(n['created_at'])}'),
                      isThreeLine: true,
                      // Stock and price alerts open the item; gift cards and friend rewards open the wallet.
                      onTap: n['data']?['product'] is String
                          ? () => Navigator.push(
                              context, MaterialPageRoute(builder: (_) => ProductScreen(id: n['data']['product'] as String)))
                          : '${n['kind']}'.startsWith('gift_card') || n['kind'] == 'referral_reward'
                              ? () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WalletScreen()))
                              : null,
                    );
                  },
                ),
        ),
      );
}

class HelpScreen extends StatelessWidget {
  const HelpScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Complaints & help'), actions: [
          // Shown once ops set whatsapp_support (a number with country code) in Console > Settings.
          if ('${app.settings['whatsapp_support'] ?? ''}'.replaceAll(RegExp(r'\D'), '') case final String number
              when number.length >= 10)
            TextButton.icon(
              icon: const Icon(Icons.chat_outlined),
              label: const Text('WhatsApp'),
              onPressed: () => launchUrl(Uri.parse('https://wa.me/$number?text=${Uri.encodeComponent('Hi Vestra, I need help.')}'),
                  mode: LaunchMode.externalApplication),
            ),
        ]),
        floatingActionButton: FloatingActionButton.extended(
          icon: const Icon(Icons.report_problem_outlined),
          label: const Text('Raise a complaint'),
          onPressed: () => showComplaint(context),
        ),
        body: Live<List<Json>>(
          every: const Duration(seconds: 10),
          load: () async => asList(await api('my_tickets')),
          builder: (context, tickets, _) => tickets.isEmpty
              ? const MessagePanel(
                  icon: Icons.support_agent_rounded,
                  title: 'How can we help?',
                  body: 'Raise a complaint about an order, a refund or anything else. We usually reply within 10 minutes.',
                )
              : ListView.separated(
                  padding: const EdgeInsets.only(bottom: 90),
                  itemCount: tickets.length,
                  separatorBuilder: (_, _) => const Divider(),
                  itemBuilder: (context, i) {
                    final t = tickets[i];
                    final last = asList(t['messages']).lastOrNull;
                    final kind = complaintKinds[t['kind']] ?? complaintKinds['other']!;
                    return ListTile(
                      leading: Icon(kind.$2, color: context.colors.accent),
                      title: Text(kind.$1, style: context.text.titleSmall),
                      subtitle: Text('${t['order_no'] ?? 'No order'} · ${last?['text'] ?? ''}',
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: StatusPill(
                        switch (t['status']) { 'pending' => 'Replied', 'resolved' => 'Resolved', _ => 'Open' },
                        color: t['status'] == 'open' ? context.colors.warn : context.colors.ok,
                      ),
                      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TicketScreen(ticket: t))),
                    );
                  },
                ),
        ),
      );
}

class TicketScreen extends StatefulWidget {
  const TicketScreen({super.key, required this.ticket});
  final Json ticket;

  @override
  State<TicketScreen> createState() => _TicketScreenState();
}

class _TicketScreenState extends State<TicketScreen> {
  late Json _ticket = widget.ticket;
  final _reply = TextEditingController();

  @override
  void dispose() {
    _reply.dispose();
    super.dispose();
  }

  bool _uploading = false;

  Future<void> _send({List<String> photos = const []}) async {
    if (_reply.text.trim().isEmpty && photos.isEmpty) return;
    final t = asJson(await api('reply_ticket', {'p_ticket': _ticket['id'], 'p_message': _reply.text, 'p_photos': photos}));
    _reply.clear();
    setState(() => _ticket = t);
  }

  /// Sends a photo straight away, with whatever is typed as its caption.
  Future<void> _sendPhoto() async {
    setState(() => _uploading = true);
    try {
      final path = await pickPrivatePhoto(context, 'complaints');
      if (path != null) await _send(photos: [path]);
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final messages = asList(_ticket['messages']);
    return Scaffold(
      appBar: AppBar(title: Text(_ticket['subject'] as String)),
      body: Column(children: [
        Expanded(
          child: ListView(padding: const EdgeInsets.all(16), children: [
            if (_ticket['status'] == 'resolved')
              Container(
                margin: const EdgeInsets.only(bottom: 14),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: c.ok.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(12)),
                child: Text('Resolved. Reply here if you still need help and we\'ll pick it up again.',
                    style: context.text.bodyMedium),
              ),
            for (final m in messages)
              Align(
                alignment: m['from'] == 'customer' ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 320),
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: m['from'] == 'customer' ? c.tint : c.surface,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    if ((m['photos'] as List? ?? const []).isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: PhotoThumbs(bucket: 'complaints', paths: [for (final x in m['photos'] as List) x as String], size: 96),
                      ),
                    if ((m['text'] as String).isNotEmpty) Text(m['text'] as String, style: context.text.bodyMedium),
                    const SizedBox(height: 4),
                    Text('${m['from'] == 'customer' ? 'You' : 'Vestra support'} · ${clock(m['at'])}', style: context.text.bodySmall),
                  ]),
                ),
              ),
          ]),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
            child: Row(children: [
              IconButton(
                tooltip: 'Send a photo',
                icon: _uploading
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.add_a_photo_outlined),
                onPressed: _uploading ? null : () => attempt(context, _sendPhoto),
              ),
              Expanded(
                child: TextField(
                  controller: _reply,
                  minLines: 1,
                  maxLines: 4,
                  decoration: const InputDecoration(hintText: 'Write a reply'),
                ),
              ),
              IconButton(tooltip: 'Send', icon: Icon(Icons.send_rounded, color: c.accent), onPressed: () => attempt(context, _send)),
            ]),
          ),
        ),
      ]),
    );
  }
}

/// Raise a complaint: pick the order (when not opened from one), say what went wrong, add details.
Future<void> showComplaint(BuildContext context, {String? orderId, String? orderNo}) => showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _Complaint(orderId: orderId, orderNo: orderNo, parent: context),
    );

class _Complaint extends StatefulWidget {
  const _Complaint({this.orderId, this.orderNo, required this.parent});
  final String? orderId;
  final String? orderNo;
  final BuildContext parent;

  @override
  State<_Complaint> createState() => _ComplaintState();
}

class _ComplaintState extends State<_Complaint> {
  late String? _order = widget.orderId;
  late String? _orderNo = widget.orderNo;
  String? _kind;
  final _details = TextEditingController();
  final List<String> _photos = [];
  bool _uploading = false;

  Future<void> _addPhoto() async {
    setState(() => _uploading = true);
    try {
      final path = await pickPrivatePhoto(context, 'complaints');
      if (path != null) setState(() => _photos.add(path));
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  @override
  void dispose() {
    _details.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final label = complaintKinds[_kind]!.$1;
    await api('create_ticket', {
      'p_subject': _orderNo == null ? label : '$label · $_orderNo',
      'p_message': _details.text,
      'p_order': _order,
      'p_kind': _kind,
      'p_photos': _photos,
    });
    if (mounted) Navigator.pop(context);
    if (widget.parent.mounted) showNote(widget.parent, 'Complaint raised. We usually reply within 10 minutes.');
  }

  @override
  Widget build(BuildContext context) {
    final kinds = complaintKinds.entries.where((e) => _order != null || e.key == 'payment' || e.key == 'other');
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(widget.orderNo == null ? 'Raise a complaint' : 'Complaint about ${widget.orderNo}',
              style: context.text.titleLarge),
          if (widget.orderId == null) ...[
            const SizedBox(height: 12),
            Live<List<Json>>(
              load: () async => asList(await api('my_orders', {'p_limit': 10})),
              wrap: (w) => SizedBox(height: 56, child: w),
              builder: (context, orders, _) => DropdownButtonFormField<String?>(
                initialValue: _order,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Which order?'),
                items: [
                  const DropdownMenuItem(value: null, child: Text('Not about an order')),
                  for (final o in orders)
                    DropdownMenuItem(
                      value: o['id'] as String,
                      child: Text('${o['order_no']} · ${dayAndTime(o['placed_at'])} · ${rupees(o['total'] as num)}'),
                    ),
                ],
                onChanged: (v) => setState(() {
                  _order = v;
                  _orderNo = orders.where((o) => o['id'] == v).firstOrNull?['order_no'] as String?;
                  if (v == null && _kind != 'payment') _kind = null;
                }),
              ),
            ),
          ],
          const SizedBox(height: 14),
          const SectionLabel('What went wrong?'),
          const SizedBox(height: 6),
          RadioGroup<String>(
            groupValue: _kind,
            onChanged: (v) => setState(() => _kind = v),
            child: Column(children: [
              for (final e in kinds)
                RadioListTile<String>(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: e.key,
                  title: Text(e.value.$1, style: context.text.titleSmall),
                  secondary: Icon(e.value.$2, color: context.colors.muted),
                ),
            ]),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _details,
            minLines: 3,
            maxLines: 6,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(hintText: 'Tell us what happened: which item, what you noticed'),
          ),
          const SizedBox(height: 12),
          Text('Photos help us sort it out faster (up to 3)', style: context.text.bodySmall),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final (i, path) in _photos.indexed)
              Stack(children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: SizedBox.square(dimension: 72, child: PrivateImage(bucket: 'complaints', path: path)),
                ),
                Positioned(
                  top: 0,
                  right: 0,
                  child: IconButton.filledTonal(
                    visualDensity: VisualDensity.compact,
                    iconSize: 14,
                    tooltip: 'Remove photo',
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => setState(() => _photos.removeAt(i)),
                  ),
                ),
              ]),
            if (_photos.length < 3)
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: _uploading ? null : () => attempt(context, _addPhoto),
                child: Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    border: Border.all(color: context.colors.line, width: 1.5),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: _uploading
                      ? const Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)))
                      : Icon(Icons.add_a_photo_outlined, color: context.colors.accent),
                ),
              ),
          ]),
          const SizedBox(height: 14),
          BusyButton(
            onPressed: _kind == null || _details.text.trim().isEmpty || _uploading ? null : _send,
            child: const Text('Raise complaint'),
          ),
        ]),
      ),
    );
  }
}

class RefundsScreen extends StatelessWidget {
  const RefundsScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Refunds')),
        body: Live<List<Json>>(
          load: () async => asList(await api('my_refunds')),
          builder: (context, refunds, reload) => refunds.isEmpty
              ? const MessagePanel(
                  icon: Icons.currency_rupee_rounded,
                  title: 'No refunds to show',
                  body: 'When you return or cancel something, you can follow the money back here.',
                )
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  itemCount: refunds.length,
                  separatorBuilder: (_, _) => const Divider(),
                  itemBuilder: (context, i) {
                    final r = refunds[i];
                    final c = context.colors;
                    final (label, color, note) = switch (r['status']) {
                      _ when r['needs_choice'] == true => ('Pick how', c.warn, 'You paid in cash, so pick where it goes'),
                      'processing' when r['upi'] != null => ('On its way', c.accent, 'We\'re sending it to ${r['upi']}'),
                      'processed' => ('Sent', c.ok, r['to_wallet'] == true ? 'Back in your Vestra wallet' : 'Back in your account'),
                      'pending_approval' => ('Being checked', c.warn, 'Usually done within a few hours'),
                      'failed' => ('Failed', c.danger, 'We\'ll retry or contact you'),
                      _ => ('On its way', c.accent, 'UPI refunds usually arrive within 2 hours'),
                    };
                    return ListTile(
                      leading: CircleAvatar(
                        backgroundColor: color.withValues(alpha: 0.14),
                        child: Icon(Icons.currency_rupee_rounded, color: color),
                      ),
                      title: Text('${rupees(r['amount'] as num)} · ${r['order_no']}', style: context.text.titleSmall),
                      subtitle: Text('${r['reason']}\n$note · ${dayAndTime(r['created_at'])}'),
                      isThreeLine: true,
                      trailing: r['needs_choice'] == true
                          ? FilledButton(
                              onPressed: () async {
                                if (await _pickRefund(context, r) == true) await reload();
                              },
                              child: const Text('Pick'),
                            )
                          : StatusPill(label, color: color),
                      onTap: () =>
                          Navigator.push(context, MaterialPageRoute(builder: (_) => OrderScreen(id: r['order_id'] as String))),
                    );
                  },
                ),
        ),
      );
}

/// A cash refund can't go back to cash: the shopper picks the Vestra wallet (instant) or a UPI ID we pay to.
Future<bool?> _pickRefund(BuildContext context, Json r) {
  final upi = TextEditingController();
  Future<void> pick(BuildContext sheet, String? to) async {
    final ok = await attempt(sheet, () => api('choose_refund', {'p_refund': r['id'], 'p_upi': to}));
    if (ok != null && sheet.mounted) Navigator.pop(sheet, true);
  }

  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    builder: (sheet) => Padding(
      padding: EdgeInsets.fromLTRB(16, 8, 16, 16 + MediaQuery.viewInsetsOf(sheet).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Where should ${rupees(r['amount'] as num)} go?', style: sheet.text.titleLarge),
        const SizedBox(height: 4),
        Text('You paid in cash, so we can\'t send it back the same way.', style: sheet.text.bodySmall),
        const SizedBox(height: 16),
        FilledButton(onPressed: () => pick(sheet, null), child: const Text('Vestra wallet, right now')),
        const SizedBox(height: 20),
        TextField(
          controller: upi,
          keyboardType: TextInputType.emailAddress,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'Or your UPI ID', hintText: 'name@bank'),
        ),
        const SizedBox(height: 8),
        OutlinedButton(onPressed: () => pick(sheet, upi.text), child: const Text('Send to this UPI ID')),
        const SizedBox(height: 4),
        Text('We pay UPI refunds by hand, usually within a working day.', style: sheet.text.bodySmall),
      ]),
    ),
  ).whenComplete(upi.dispose);
}

/// Which alerts the shopper gets. Order, payment and refund messages always go out.
class AlertSettingsScreen extends StatelessWidget {
  const AlertSettingsScreen({super.key});

  static const _alerts = [
    ('price_drop', Icons.trending_down_rounded, 'Price drops', 'When something in your wishlist gets cheaper.'),
    ('back_in_stock', Icons.inventory_2_outlined, 'Back in stock', 'When a size you asked for is back.'),
    ('tryon_ready', Icons.auto_awesome_outlined, 'AI try-on ready', 'When your try-on picture is done.'),
    ('referral_reward', Icons.card_giftcard_rounded, 'Rewards', 'When you earn wallet money for inviting a friend.'),
  ];

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Notification settings')),
        body: ListenableBuilder(
          listenable: app,
          builder: (context, _) => ListView(padding: const EdgeInsets.all(16), children: [
            Card(
              child: Column(children: [
                SwitchListTile(
                  value: true,
                  onChanged: null,
                  secondary: const Icon(Icons.local_shipping_outlined),
                  title: Text('Orders and payments', style: context.text.titleSmall),
                  subtitle: const Text('Always on, so you know where your order and money are.'),
                ),
                for (final (kind, icon, title, body) in _alerts)
                  SwitchListTile(
                    value: !app.mutedAlerts.contains(kind),
                    onChanged: (on) => attempt(context, () => app.setAlert(kind, on)),
                    secondary: Icon(icon),
                    title: Text(title, style: context.text.titleSmall),
                    subtitle: Text(body),
                  ),
              ]),
            ),
          ]),
        ),
      );
}

/// Removes the account and personal data. Past orders stay for the records, without the shopper's name.
Future<void> _deleteAccount(BuildContext context) async {
  // Why they're leaving, kept without who it was. Skipping is fine.
  final reason = await showModalBottomSheet<(String?,)>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 16), children: [
        Text('Why are you leaving?', style: context.text.titleLarge),
        const SizedBox(height: 4),
        Text('It helps us get better. You can skip this.', style: context.text.bodySmall?.copyWith(color: context.colors.muted)),
        const SizedBox(height: 8),
        for (final r in const ['I don\'t use it enough', 'Too few brands or sizes', 'Delivery was slow', 'Prices are too high',
            'I have another account', 'Something else'])
          ListTile(title: Text(r), trailing: const Icon(Icons.chevron_right_rounded), onTap: () => Navigator.pop(context, (r,))),
        TextButton(onPressed: () => Navigator.pop(context, (null,)), child: const Text('Skip')),
      ]),
    ),
  );
  if (reason == null || !context.mounted) return;
  final wallet = app.walletBalance > 0 ? ' The ${rupees(app.walletBalance)} in your Vestra wallet will be lost.' : '';
  if (!await confirm(context, 'Delete your account?',
      'Your name, addresses, wishlist, collections, saved bag and try-on photos are deleted. Past orders are kept '
      'for our records, without your name.$wallet This can\'t be undone.',
      yes: 'Delete account', no: 'Keep it')) {
    return;
  }
  if (!context.mounted) return;
  final photos = await attempt(context, () => api('delete_my_account', {'p_reason': reason.$1}));
  if (photos == null) return;
  await removePrivate('tryon', [for (final p in photos as List) '$p']);
  await signOut();
  if (context.mounted) Navigator.of(context).popUntil((r) => r.isFirst);
}
