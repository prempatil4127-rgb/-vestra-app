import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';

import 'picks.dart';

// Pop-ups behind the riders page: one order's full details, the order lists behind its numbers, and the orders over
// their SLA. Each loads on its own and shows a retry on failure, so a bad response never breaks the page.

String _late(dynamic at) {
  final t = parseTime(at);
  if (t == null) return '—';
  final s = t.difference(DateTime.now()).inSeconds;
  return s < 0 ? '${mins(-s)} late' : 'due in ${mins(s)}';
}

String _clock(dynamic at) {
  final t = parseTime(at)?.toLocal();
  if (t == null) return '—';
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  return '$h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'am' : 'pm'}';
}

String _phone(dynamic p) {
  final s = '${p ?? ''}';
  return s.length == 12 && s.startsWith('91') ? '+91 ${s.substring(2, 7)} ${s.substring(7)}' : s;
}

/// A wide dialog with a title row and a close button; the body scrolls.
class StoreSheet extends StatelessWidget {
  const StoreSheet({super.key, required this.title, this.subtitle, required this.child, this.width = 720});
  final String title;
  final String? subtitle;
  final Widget child;
  final double width;

  @override
  Widget build(BuildContext context) => Dialog(
        clipBehavior: Clip.antiAlias,
        insetPadding: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: width, maxHeight: MediaQuery.sizeOf(context).height * 0.88),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 8, 8),
              child: Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(title, style: context.text.titleLarge),
                    if (subtitle != null) Text(subtitle!, style: context.text.bodySmall),
                  ]),
                ),
                IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
              ]),
            ),
            const Divider(height: 1),
            Flexible(child: child),
          ]),
        ),
      );
}

/// Loads once, shows a loader, and a retry if it fails.
class _Load<T> extends StatefulWidget {
  const _Load({required this.load, required this.builder});
  final Future<T> Function() load;
  final Widget Function(BuildContext context, T data) builder;

  @override
  State<_Load<T>> createState() => _LoadState<T>();
}

class _LoadState<T> extends State<_Load<T>> {
  late Future<T> _f = widget.load();

  @override
  Widget build(BuildContext context) => FutureBuilder<T>(
        future: _f,
        builder: (context, s) {
          if (s.hasError) {
            return Padding(
              padding: const EdgeInsets.all(28),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.cloud_off_rounded, color: context.colors.muted, size: 32),
                const SizedBox(height: 8),
                Text('${s.error}', textAlign: TextAlign.center),
                const SizedBox(height: 8),
                OutlinedButton(onPressed: () => setState(() => _f = widget.load()), child: const Text('Try again')),
              ]),
            );
          }
          if (!s.hasData) return const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator()));
          return widget.builder(context, s.data as T);
        },
      );
}

class _Box extends StatelessWidget {
  const _Box({required this.icon, required this.title, required this.children, this.trailing});
  final IconData icon;
  final String title;
  final List<Widget> children;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: context.colors.bg, borderRadius: BorderRadius.circular(14)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(icon, size: 18, color: context.colors.accent),
            const SizedBox(width: 8),
            Expanded(child: Text(title.toUpperCase(), style: context.text.labelSmall)),
            ?trailing,
          ]),
          const SizedBox(height: 8),
          ...children,
        ]),
      );
}

Widget _line(BuildContext context, String label, String value, {bool strong = false, Color? color, Widget? after}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: 120, child: Text(label, style: context.text.bodySmall)),
        Expanded(
          child: Text(value,
              style: (strong ? context.text.titleSmall : context.text.bodyMedium)?.copyWith(color: color)),
        ),
        ?after,
      ]),
    );

Widget _copy(BuildContext context, String what, String text) => IconButton(
      tooltip: 'Copy $what',
      visualDensity: VisualDensity.compact,
      iconSize: 16,
      onPressed: text.isEmpty
          ? null
          : () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (context.mounted) showNote(context, '$what copied.');
            },
      icon: const Icon(Icons.copy_rounded),
    );

/// One order in full: where it goes, the customer and rider, every item and every charge. [onTrack] opens the rider's
/// live map.
Future<void> showOrderDetail(BuildContext context, String orderId, {void Function(String riderId)? onTrack}) =>
    showDialog<void>(
      context: context,
      builder: (context) => _Load<Json>(
        load: () async => asJson(await api('store_order_detail', {'p_order': orderId})),
        builder: (context, o) {
          final c = context.colors;
          final a = asJson(o['address'] ?? {});
          final customer = asJson(o['customer'] ?? {});
          final rider = o['rider'] == null ? null : asJson(o['rider']);
          final items = [for (final i in asList(o['items'])) asJson(i)];
          num n(String k) => (o[k] as num?) ?? 0;
          final place = [
            if (a['flat'] != null) 'Flat ${a['flat']}',
            if (a['floor'] != null) 'Floor ${a['floor']}',
            a['tower'],
            a['society'],
            a['landmark'] == null ? null : 'near ${a['landmark']}',
          ].whereType<String>().where((s) => s.trim().isNotEmpty).join(', ');
          final status = o['status'] as String? ?? '';
          return StoreSheet(
            title: '${o['order_no']}',
            subtitle: [
              humanize(status),
              humanize(o['delivery_mode'] as String? ?? ''),
              if (o['try_at_door'] == true) 'try at door',
              'placed ${_clock(o['placed_at'])}',
            ].join(' · '),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Wrap(spacing: 8, runSpacing: 8, children: [
                  _Chip(Icons.route_rounded, o['km'] == null ? 'Distance —' : '${o['km']} km from store', c.drone),
                  if (status == 'delivered' || status == 'completed')
                    _Chip(Icons.task_alt_rounded, 'Delivered ${_clock(o['delivered_at'])}', c.ok)
                  else if (status == 'cancelled')
                    _Chip(Icons.cancel_outlined, 'Cancelled ${_clock(o['cancelled_at'])}', c.danger)
                  else
                    _Chip(Icons.schedule_rounded, _late(o['eta_at']),
                        (parseTime(o['eta_at'])?.isBefore(DateTime.now()) ?? false) ? c.danger : c.ok),
                  _Chip(Icons.payments_outlined,
                      '${humanize(o['payment_method'] as String? ?? '')} · ${humanize(o['payment_status'] as String? ?? '')}', c.accent),
                ]),
                if (o['cancel_reason'] != null) ...[
                  const SizedBox(height: 10),
                  Text('Cancelled: ${o['cancel_reason']}', style: context.text.bodyMedium?.copyWith(color: c.danger)),
                ],
                const SizedBox(height: 14),
                LayoutBuilder(builder: (context, box) {
                  final wide = box.maxWidth > 560;
                  final who = _Box(icon: Icons.person_outline_rounded, title: 'Customer', children: [
                    _line(context, 'Name', '${customer['name'] ?? 'Customer'}', strong: true),
                    _line(context, 'Mobile', _phone(customer['phone']), after: _copy(context, 'Mobile number', '${customer['phone'] ?? ''}')),
                    _line(context, 'Address', place.isEmpty ? '—' : place,
                        after: _copy(context, 'Address', place)),
                    if (a['label'] != null) _line(context, 'Saved as', '${a['label']}'),
                  ]);
                  final by = _Box(
                    icon: Icons.two_wheeler_rounded,
                    title: 'Rider',
                    trailing: rider != null && onTrack != null
                        ? TextButton.icon(
                            onPressed: () {
                              Navigator.pop(context);
                              onTrack(rider['id'] as String);
                            },
                            icon: const Icon(Icons.location_on_rounded, size: 16),
                            label: const Text('Track'),
                          )
                        : null,
                    children: rider == null
                        ? [Text('No rider yet.', style: context.text.bodyMedium)]
                        : [
                            _line(context, 'Name', '${rider['name']}', strong: true),
                            _line(context, 'Mobile', _phone(rider['phone']), after: _copy(context, 'Rider number', '${rider['phone'] ?? ''}')),
                            if (rider['vehicle_no'] != null) _line(context, 'Vehicle', '${rider['vehicle_no']}'),
                            _line(context, 'Delivery', humanize(rider['status'] as String? ?? '')),
                            if (o['picker'] != null) _line(context, 'Packed by', '${o['picker']}'),
                          ],
                  );
                  return wide
                      ? IntrinsicHeight(
                          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                            Expanded(child: who),
                            const SizedBox(width: 12),
                            Expanded(child: by),
                          ]),
                        )
                      : Column(children: [who, const SizedBox(height: 12), by]);
                }),
                const SizedBox(height: 12),
                _Box(icon: Icons.shopping_bag_outlined, title: 'Items · ${items.fold<num>(0, (s, i) => s + ((i['qty'] as num?) ?? 0))} pieces', children: [
                  for (final i in items)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Row(children: [
                        SizedBox(width: 40, height: 50, child: ProductSwatch(hex: i['colour_hex'] as String?, category: i['category'] as String?, image: i['image'] as String?, radius: 6)),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text('${i['title']}', style: context.text.titleSmall),
                            Text('${i['brand']} · ${i['size'] == 'Free' ? '' : '${i['size']} · '}${i['colour']} · ${i['sku_code']}',
                                style: context.text.bodySmall),
                          ]),
                        ),
                        Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                          Text(rupees(((i['unit_price'] as num?) ?? 0) * ((i['qty'] as num?) ?? 0)), style: mono(context, weight: FontWeight.w700)),
                          Text('${i['qty']} × ${rupees(i['unit_price'] as num?)}', style: context.text.bodySmall),
                          if (((i['returned_qty'] as num?) ?? 0) > 0)
                            Text('${i['returned_qty']} returned', style: context.text.bodySmall?.copyWith(color: c.warn)),
                        ]),
                      ]),
                    ),
                ]),
                const SizedBox(height: 12),
                _Box(icon: Icons.receipt_long_outlined, title: 'Bill', children: [
                  _line(context, 'Items', rupees(n('subtotal'))),
                  _line(context, 'Delivery fee', rupees(n('delivery_fee'))),
                  if (n('surge_fee') > 0) _line(context, 'Rush hour fee', rupees(n('surge_fee'))),
                  if (n('discount') > 0)
                    _line(context, 'Discount${o['coupon_code'] == null ? '' : ' (${o['coupon_code']})'}', '− ${rupees(n('discount'))}', color: c.ok),
                  const Divider(),
                  _line(context, 'Total', rupees(n('total')), strong: true),
                  if (o['final_total'] != null && n('final_total') != n('total'))
                    _line(context, 'After try-on', rupees(n('final_total')), strong: true, color: c.accent),
                ]),
              ]),
            ),
          );
        },
      ),
    );

class _Chip extends StatelessWidget {
  const _Chip(this.icon, this.text, this.color);
  final IconData icon;
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(20)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 6),
          Text(text, style: context.text.bodySmall?.copyWith(color: color, fontWeight: FontWeight.w700)),
        ]),
      );
}

/// A clickable order line used in every list here.
class OrderLine extends StatelessWidget {
  const OrderLine({super.key, required this.orderNo, required this.lines, required this.onTap, this.right, this.color});
  final String orderNo;
  final List<String> lines;
  final VoidCallback onTap;
  final Widget? right;
  final Color? color;

  @override
  Widget build(BuildContext context) => Material(
        color: context.colors.bg,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(orderNo, style: mono(context, size: 14, weight: FontWeight.w800, color: color ?? context.colors.accent)),
                  for (final l in lines) Text(l, style: context.text.bodySmall),
                ]),
              ),
              if (right != null) Flexible(child: right!),
              Icon(Icons.chevron_right_rounded, color: context.colors.muted),
            ]),
          ),
        ),
      );
}

const orderViews = {
  'delivered': 'Delivered today',
  'undelivered': 'Not delivered yet',
  'late': 'Running late',
  'cancelled_by_customer': 'Cancelled by customers today',
};

/// The orders behind one of the riders page's numbers.
Future<void> showOrderList(BuildContext context, String view, {void Function(String riderId)? onTrack}) => showDialog<void>(
      context: context,
      builder: (context) => StoreSheet(
        title: orderViews[view] ?? 'Orders',
        child: _Load<List<Json>>(
          load: () async => asList(await api('store_order_list', {'p_view': view})).map(asJson).toList(),
          builder: (context, orders) => orders.isEmpty
              ? const Padding(padding: EdgeInsets.all(32), child: Text('No orders here.', textAlign: TextAlign.center))
              : ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.all(16),
                  itemCount: orders.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, i) {
                    final o = orders[i];
                    final status = o['status'] as String? ?? '';
                    return OrderLine(
                      orderNo: '${o['order_no']}',
                      color: view == 'late' ? context.colors.danger : null,
                      lines: [
                        [
                          humanize(status),
                          '${o['items']} piece${o['items'] == 1 ? '' : 's'}',
                          rupees(o['total'] as num?),
                          if (o['customer'] != null) '${o['customer']}',
                          o['rider'] == null ? 'no rider' : 'rider ${o['rider']}',
                        ].join(' · '),
                        switch (view) {
                          'delivered' => 'Delivered at ${_clock(o['delivered_at'])}',
                          'cancelled_by_customer' => 'Cancelled at ${_clock(o['cancelled_at'])}${o['cancel_reason'] == null ? '' : ': ${o['cancel_reason']}'}',
                          _ => _late(o['eta_at']),
                        },
                      ],
                      onTap: () => showOrderDetail(context, o['id'] as String, onTrack: onTrack),
                    );
                  },
                ),
        ),
      ),
    );

/// Orders with a step over its SLA time, one card each with every step that ran over.
Future<void> showSlaList(BuildContext context, List<Json> steps, List<Json> orders, {void Function(String riderId)? onTrack}) =>
    showDialog<void>(
      context: context,
      builder: (context) {
        final c = context.colors;
        final byOrder = <String, List<Json>>{};
        for (final s in steps) {
          byOrder.putIfAbsent('${s['order_no']}', () => []).add(s);
        }
        return StoreSheet(
          title: 'SLA breaches',
          subtitle: '${byOrder.length} order${byOrder.length == 1 ? '' : 's'} · ${steps.length} step${steps.length == 1 ? '' : 's'} over the time limit',
          child: byOrder.isEmpty
              ? const Padding(padding: EdgeInsets.all(32), child: Text('Every order is within its SLA.', textAlign: TextAlign.center))
              : ListView(shrinkWrap: true, padding: const EdgeInsets.all(16), children: [
                  for (final e in byOrder.entries) ...[
                    OrderLine(
                      orderNo: e.key,
                      color: c.danger,
                      lines: [
                        (() {
                          final o = orders.where((o) => o['order_no'] == e.key).firstOrNull;
                          return [
                            if (o != null) humanize(o['status'] as String? ?? ''),
                            if (o != null) _late(o['eta_at']),
                            if (o != null) o['rider'] == null ? 'no rider' : 'rider ${o['rider']['name']}',
                          ].join(' · ');
                        })(),
                      ],
                      right: Wrap(spacing: 6, runSpacing: 6, alignment: WrapAlignment.end, children: [
                        for (final s in e.value)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(color: c.danger.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(8)),
                            child: Text(
                              '${humanize(s['step'] as String? ?? '')} +${mins(((s['elapsed_s'] as num?) ?? 0) - ((s['budget_s'] as num?) ?? 0))}',
                              style: context.text.labelSmall?.copyWith(color: c.danger, fontWeight: FontWeight.w700),
                            ),
                          ),
                      ]),
                      onTap: () => showOrderDetail(context, '${e.value.first['order_id']}', onTrack: onTrack),
                    ),
                    const SizedBox(height: 8),
                  ],
                ]),
        );
      },
    );
