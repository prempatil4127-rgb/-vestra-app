import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'effects.dart';
import 'home.dart';
import 'shop.dart';

/// Everything one brand has at the shopper's store, as the shop's own cards.
class BrandScreen extends StatelessWidget {
  const BrandScreen({super.key, required this.brandId, required this.name});
  final String brandId, name;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(name)),
        body: SearchWithin(
          hint: 'Search $name',
          scope: {'p_brand': brandId},
          browse: Live<List<Json>>(
            load: () async => asList(await api('browse', {'p_store': app.storeId, 'p_brand': brandId, 'p_limit': 100})),
            placeholder: const SkeletonGrid(),
            builder: (context, products, _) => products.isEmpty
                ? const MessagePanel(icon: Icons.checkroom_rounded, title: 'Nothing here right now', body: 'This brand is restocking. New pieces land every week, so check back soon.')
                : GridView.builder(
                    padding: const EdgeInsets.all(16),
                    gridDelegate: productGridDelegate,
                    itemCount: products.length,
                    itemBuilder: (context, i) => ProductCard(product: products[i]),
                  ),
          ),
        ),
      );
}
