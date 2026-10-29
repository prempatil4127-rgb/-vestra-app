import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'order.dart';

Color statusColor(BuildContext context, String status) {
  final c = context.colors;
  return switch (status) {
    'delivered' || 'completed' => c.ok,
    'cancelled' => c.muted,
    'placed' || 'return_requested' => c.warn,
    _ => c.accent,
  };
}

class OrdersScreen extends StatelessWidget {
  const OrdersScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Your orders')),
        body: Live<List<Json>>(
          load: () async => asList(await api('my_orders', {'p_limit': 50})),
          builder: (context, orders, reload) => orders.isEmpty
              ? const MessagePanel(
                  icon: Icons.receipt_long_outlined,
                  title: 'No orders yet',
                  body: 'When you order, you can follow your rider here, right to your door.',
                )
              : RefreshIndicator(
                  onRefresh: reload,
                  child: ListView.separated(
                    padding: const EdgeInsets.all(16),
                    itemCount: orders.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, i) {
                      final o = orders[i];
                      final first = asJson(o['first_item'] ?? {});
                      return Card(
                        child: InkWell(
                          borderRadius: BorderRadius.circular(16),
                          onTap: () async {
                            await Navigator.push(context, MaterialPageRoute(builder: (_) => OrderScreen(id: o['id'] as String)));
                            await reload();
                          },
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Row(children: [
                              SizedBox(
                                width: 56,
                                height: 68,
                                child: ProductSwatch(
                                  hex: first['colour_hex'] as String?,
                                  category: first['category'] as String?,
                                  image: first['image'] as String?,
                                  radius: 10,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Text(first['title'] as String? ?? o['order_no'] as String,
                                      style: context.text.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  Text(
                                    '${o['item_count']} item${o['item_count'] == 1 ? '' : 's'} · ${dayAndTime(o['placed_at'])}',
                                    style: context.text.bodySmall,
                                  ),
                                  const SizedBox(height: 6),
                                  StatusPill(humanize(o['status'] as String), color: statusColor(context, o['status'] as String)),
                                ]),
                              ),
                              Text(rupees(o['total'] as num), style: mono(context, weight: FontWeight.w700)),
                            ]),
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ),
      );
}
