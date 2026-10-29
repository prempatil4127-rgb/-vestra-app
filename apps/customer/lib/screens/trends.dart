import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'effects.dart';
import 'home.dart';
import 'shop.dart';

/// What's hot this week near the shopper, most-ordered first, narrowed by a vibe.
class TrendsScreen extends StatefulWidget {
  const TrendsScreen({super.key, this.occasion});
  final String? occasion;

  @override
  State<TrendsScreen> createState() => _TrendsScreenState();
}

class _TrendsScreenState extends State<TrendsScreen> {
  late String? _occasion = widget.occasion;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(),
      body: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Trending near you', style: editorial(context, size: 36)),
            const SizedBox(height: 6),
            Text('What people around ${app.address?['store_name'] ?? 'you'} ordered and saved most this week.',
                style: context.text.bodyMedium?.copyWith(color: c.muted)),
          ]),
        ),
        SizedBox(
          height: 48,
          child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 16), children: [
            for (final (key, name) in [(null, 'Everything'), ...occasionChoices()])
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text(name),
                  selected: _occasion == key,
                  onSelected: (_) => setState(() => _occasion = key),
                ),
              ),
          ]),
        ),
        Expanded(
          child: Live<List<Json>>(
            key: ValueKey('${app.storeId}|$_occasion'),
            load: () async => asList(await api('trending', {'p_store': app.storeId, 'p_occasion': _occasion, 'p_limit': 60})),
            placeholder: const SkeletonGrid(),
            builder: (context, products, _) => products.isEmpty
                ? const MessagePanel(icon: Icons.local_fire_department_rounded, title: 'Nothing trending here yet')
                : GridView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                    gridDelegate: productGridDelegate,
                    itemCount: products.length,
                    itemBuilder: (context, i) => Stack(children: [
                      Positioned.fill(child: ProductCard(product: products[i])),
                      if (i < 10)
                        Positioned(
                          left: 8,
                          bottom: 128,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(color: c.ink, borderRadius: BorderRadius.circular(8)),
                            child: Text('#${i + 1}', style: mono(context, size: 12, weight: FontWeight.w800, color: c.bg)),
                          ),
                        ),
                    ]),
                  ),
          ),
        ),
      ]),
    );
  }
}
