import 'package:flutter/material.dart';

import 'api.dart';
import 'format.dart';
import 'shell.dart';
import 'theme.dart';
import 'widgets.dart';

// Store tickets as every app shows them: a store raises one about what really happened with a product, a named rider
// or picker can reply, and Vestra's central team approves or rejects it. The server checks every step.

const ticketTeams = {
  'store_ops': 'Store operations',
  'rider_ops': 'Rider operations',
  'customer_support': 'Customer support',
  'finance': 'Finance',
};

const ticketReasons = {
  'damaged': 'Damaged',
  'torn': 'Torn',
  'missing': 'Missing',
  'used': 'Used / worn',
  'customer_not_genuine': 'Customer not genuine',
  'other': 'Something else',
};

String ticketStatusLabel(String? s) => switch (s) {
      'open' => 'Open · with Vestra',
      'approved' => 'Approved',
      'rejected' => 'Rejected',
      _ => 'Waived',
    };

Color ticketStatusColor(BuildContext context, String? s) {
  final c = context.colors;
  return switch (s) { 'open' => c.warn, 'approved' => c.danger, 'rejected' => c.muted, _ => c.ok };
}

/// Ticket photos in a row; tap one to see it full size.
class TicketPhotos extends StatelessWidget {
  const TicketPhotos({super.key, required this.paths, this.size = 64});
  final List<String> paths;
  final double size;

  @override
  Widget build(BuildContext context) => Wrap(spacing: 8, runSpacing: 8, children: [
        for (final path in paths)
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => showPhoto(context, PrivateImage(bucket: 'damage', path: path, fit: BoxFit.contain)),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox.square(dimension: size, child: PrivateImage(bucket: 'damage', path: path)),
            ),
          ),
      ]);
}

/// Everything on a ticket. [actions] go at the bottom; [onTap] opens it.
class TicketCard extends StatelessWidget {
  const TicketCard({super.key, required this.t, this.actions = const [], this.onTap, this.showStore = false});
  final Json t;
  final List<Widget> actions;
  final VoidCallback? onTap;
  final bool showStore;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = t['status'] as String?;
    final product = asJson(t['product'] ?? {});
    final person = t['person'] == null ? null : asJson(t['person']);
    final store = asJson(t['store'] ?? {});
    final photos = [...?(t['photos'] as List?)?.cast<String>()];
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text('${t['code']}', style: mono(context, weight: FontWeight.w800)),
                  StatusPill(ticketStatusLabel(status), color: ticketStatusColor(context, status)),
                  StatusPill(ticketReasons[t['reason']] ?? '${t['reason']}', color: c.accent),
                  Text(ticketTeams[t['team']] ?? '${t['team']}', style: context.text.bodySmall),
                  if (showStore) Text('${store['code']}', style: context.text.bodySmall),
                ]),
              ),
              if (t['amount'] != null)
                Text(rupees(t['amount'] as num), style: mono(context, size: 16, weight: FontWeight.w800, color: ticketStatusColor(context, status))),
            ]),
            const SizedBox(height: 8),
            Row(children: [
              SizedBox(
                width: 36,
                height: 46,
                child: ProductSwatch(hex: product['colour_hex'] as String?, category: product['category_slug'] as String?,
                    image: product['image'] as String?, radius: 6),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${product['title']} · ${product['size']} · ${product['colour']} · ${t['qty']} pc', style: context.text.titleSmall),
                  Text([
                    '${product['sku_code']}',
                    if (t['variance'] != null) '${asJson(t['variance'])['code']}',
                    if (t['order_no'] != null) 'order ${t['order_no']}',
                    if (person != null) '${person['code'] ?? ''} ${person['name'] ?? ''} (${person['role']})',
                  ].join(' · '), style: context.text.bodySmall),
                ]),
              ),
            ]),
            const SizedBox(height: 8),
            Text('${t['details']}', style: context.text.bodyMedium),
            if (t['amount'] != null)
              Text(t['mode'] == 'pct' ? 'Charge: ${t['pct']}% of the selling price' : 'Charge: fixed amount', style: context.text.bodySmall),
            Text('${t['source'] == 'pna' ? 'Raised automatically: not available while picking' : 'Raised by ${t['raised_by']}'} · ${dayAndTime(t['at'])}',
                style: context.text.bodySmall),
            if (photos.isNotEmpty) ...[
              const SizedBox(height: 8),
              TicketPhotos(paths: photos, size: 56),
            ],
            if (t['reply_note'] != null) ...[
              const SizedBox(height: 8),
              Text('${person?['name'] ?? 'Their'} side: ${t['reply_note']}', style: context.text.bodyMedium?.copyWith(color: c.warn)),
            ],
            if (t['decision_note'] != null) ...[
              const SizedBox(height: 4),
              Text('Vestra${t['decided_by'] != null ? ' (${t['decided_by']})' : ''}: ${t['decision_note']}', style: context.text.bodySmall),
            ],
            if (asList(t['warnings']).isNotEmpty) ...[
              const SizedBox(height: 6),
              Row(children: [
                Icon(Icons.warning_amber_rounded, size: 18, color: c.danger),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('Warning recorded: ${asList(t['warnings']).map((w) => '${w['code'] ?? ''} ${w['name'] ?? ''}'.trim()).join(', ')}',
                      style: context.text.bodySmall?.copyWith(color: c.danger)),
                ),
              ]),
            ],
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: actions),
            ],
          ]),
        ),
      ),
    );
  }
}

/// One ticket, full screen. [central] is Vestra Console: approve or reject an open ticket, waive an approved charge.
class TicketScreen extends StatefulWidget {
  const TicketScreen({super.key, required this.id, this.central = false});
  final String id;
  final bool central;

  @override
  State<TicketScreen> createState() => _TicketScreenState();
}

class _TicketScreenState extends State<TicketScreen> {
  late Future<Json> _t = _load();

  Future<Json> _load() async => asJson(await api(widget.central ? 'ops_store_ticket' : 'store_ticket', {'p_ticket': widget.id}));

  Future<void> _act(String fn, String title, [Json extra = const {}]) async {
    final note = (await askText(context, title))?.trim();
    if (note == null || note.isEmpty || !mounted) return;
    final r = await attempt(context, () => api(fn, {'p_ticket': widget.id, 'p_note': note, ...extra}));
    if (r != null && mounted) setState(() => _t = _load());
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Json>(
        future: _t,
        builder: (context, snap) {
          final t = snap.data;
          final charged = t?['amount'] != null && t?['person'] != null;
          return Scaffold(
            appBar: AppBar(title: Text(t == null ? 'Ticket' : '${t['code']} · ${asJson(t['store'])['name']}')),
            body: snap.hasError
                ? MessagePanel(icon: Icons.block_rounded, title: 'Can\'t open this ticket', body: '${snap.error}',
                    action: 'Back', onAction: () => Navigator.pop(context))
                : t == null
                    ? const Loader()
                    : ListView(padding: const EdgeInsets.all(16), children: [
                        TicketCard(t: t, showStore: widget.central, actions: [
                          if (widget.central && t['status'] == 'open') ...[
                            FilledButton(
                              onPressed: () => _act('ops_store_ticket_decide',
                                  charged ? 'Approve: the charge is deducted now. Why?' : 'Approve: why is it genuine?', {'p_approve': true}),
                              child: Text(charged ? 'Approve, deduct ${rupees(t['amount'] as num)}' : 'Approve'),
                            ),
                            OutlinedButton(
                              onPressed: () => _act('ops_store_ticket_decide', 'Reject: why isn\'t it genuine?', {'p_approve': false}),
                              child: const Text('Reject'),
                            ),
                          ],
                          if (widget.central && t['status'] == 'approved' && charged)
                            OutlinedButton(
                              onPressed: () => _act('ops_store_ticket_waive', 'Waive the deduction: why?'),
                              child: const Text('Waive deduction'),
                            ),
                        ]),
                        if (widget.central && t['status'] == 'open' && t['person'] != null && t['reply_note'] == null)
                          Text('${asJson(t['person'])['name']} hasn\'t replied yet.', style: context.text.bodySmall),
                      ]),
          );
        },
      );
}

/// Tickets that name the signed-in rider or picker (from `my_charges`), with a one-time reply on open ones.
class MyTicketsList extends StatelessWidget {
  const MyTicketsList({super.key, required this.data, required this.onChanged});
  final Json data;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final tickets = [for (final t in asList(data['tickets'])) t];
    Future<void> reply(Json t) async {
      final why = (await askText(context, 'Your side of ${t['code']}', hint: 'Vestra reads this before deciding', multiline: true))?.trim();
      if (why == null || why.isEmpty || !context.mounted) return;
      await attempt(context, () => api('my_store_ticket_reply', {'p_ticket': t['id'], 'p_note': why}));
      await onChanged();
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (data['staff_code'] != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text('Your code: ${data['staff_code']}', style: mono(context, weight: FontWeight.w700)),
        ),
      if (tickets.isEmpty) Text('No tickets about you.', style: context.text.bodySmall),
      for (final t in tickets)
        TicketCard(t: t, actions: [
          if (t['can_reply'] == true) TextButton(onPressed: () => reply(t), child: const Text('Reply with your side')),
        ]),
    ]);
  }
}

/// Whether a rider earnings line is a ticket's deduction (or its waiver), listed with the ticket rather than as a fee
/// or bonus. Older damage charges were noted by VAR ID.
bool isTicketEarning(dynamic note) => '$note'.startsWith('Ticket TKT-') || '$note'.startsWith('Damage VAR-');
