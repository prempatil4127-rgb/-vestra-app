import 'package:flutter/material.dart';
import 'package:vetsra_core/vetsra_core.dart';

import '../state.dart';
import 'address.dart';
import 'orders.dart';
import 'start.dart';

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
              const SizedBox(height: 20),
              const SectionLabel('Language'),
              const SizedBox(height: 8),
              SegmentedButton<String>(
                segments: [for (final e in languages.entries) ButtonSegment(value: e.key, label: Text(e.value))],
                selected: {me['language'] as String? ?? 'en'},
                showSelectedIcon: false,
                onSelectionChanged: (s) => attempt(context, () => app.updateProfile(me['full_name'] as String, s.first)),
              ),
              const SizedBox(height: 6),
              Text('Hindi and Marathi app text is coming soon. Support already replies in all three.',
                  style: context.text.bodySmall),
              const SizedBox(height: 20),
              Card(
                child: Column(children: [
                  _Link(icon: Icons.receipt_long_outlined, label: 'Your orders', page: const OrdersScreen()),
                  _Link(icon: Icons.location_on_outlined, label: 'Saved addresses', onTap: () => showAddressSheet(context)),
                  _Link(icon: Icons.notifications_none_rounded, label: 'Notifications', page: const NotificationsScreen()),
                  _Link(icon: Icons.support_agent_rounded, label: 'Help and support', page: const HelpScreen()),
                ]),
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
            ]),
          );
        },
      );
}

class _Link extends StatelessWidget {
  const _Link({required this.icon, required this.label, this.page, this.onTap});
  final IconData icon;
  final String label;
  final Widget? page;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(icon),
        title: Text(label, style: context.text.titleSmall),
        trailing: const Icon(Icons.chevron_right_rounded),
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
              ? const MessagePanel(icon: Icons.notifications_none_rounded, title: 'Nothing new')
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
        appBar: AppBar(title: const Text('Help and support')),
        floatingActionButton: FloatingActionButton.extended(
          icon: const Icon(Icons.edit_outlined),
          label: const Text('New message'),
          onPressed: () => showNewTicket(context),
        ),
        body: Live<List<Json>>(
          every: const Duration(seconds: 10),
          load: () async => asList(await api('my_tickets')),
          builder: (context, tickets, _) => tickets.isEmpty
              ? const MessagePanel(
                  icon: Icons.support_agent_rounded,
                  title: 'How can we help?',
                  body: 'Message us about an order, a refund or anything else. We usually reply within 10 minutes.',
                )
              : ListView.separated(
                  padding: const EdgeInsets.only(bottom: 90),
                  itemCount: tickets.length,
                  separatorBuilder: (_, _) => const Divider(),
                  itemBuilder: (context, i) {
                    final t = tickets[i];
                    final last = asList(t['messages']).lastOrNull;
                    return ListTile(
                      title: Text(t['subject'] as String, style: context.text.titleSmall),
                      subtitle: Text(last?['text'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: StatusPill(
                        t['status'] == 'pending' ? 'Replied' : humanize(t['status'] as String),
                        color: t['status'] == 'pending' ? context.colors.ok : context.colors.muted,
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

  Future<void> _send() async {
    if (_reply.text.trim().isEmpty) return;
    final t = asJson(await api('reply_ticket', {'p_ticket': _ticket['id'], 'p_message': _reply.text}));
    _reply.clear();
    setState(() => _ticket = t);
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
                    Text(m['text'] as String, style: context.text.bodyMedium),
                    const SizedBox(height: 4),
                    Text('${m['from'] == 'customer' ? 'You' : 'Vetsra support'} · ${clock(m['at'])}', style: context.text.bodySmall),
                  ]),
                ),
              ),
          ]),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 12),
            child: Row(children: [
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

/// New support message, optionally about one order.
Future<void> showNewTicket(BuildContext context, {String? orderId, String? orderNo}) {
  final message = TextEditingController();
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (sheet) => Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.viewInsetsOf(sheet).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(orderNo == null ? 'Message Vetsra support' : 'Help with $orderNo', style: sheet.text.titleLarge),
        const SizedBox(height: 12),
        TextField(
          controller: message,
          autofocus: true,
          minLines: 3,
          maxLines: 6,
          decoration: const InputDecoration(hintText: 'Tell us what happened'),
        ),
        const SizedBox(height: 12),
        BusyButton(
          onPressed: () async {
            await api('create_ticket', {
              'p_subject': orderNo == null ? 'Help' : 'Help with $orderNo',
              'p_message': message.text,
              'p_order': orderId,
            });
            if (sheet.mounted) Navigator.pop(sheet);
            if (context.mounted) showNote(context, 'Sent. We usually reply within 10 minutes.');
          },
          child: const Text('Send'),
        ),
      ]),
    ),
  ).whenComplete(message.dispose);
}
