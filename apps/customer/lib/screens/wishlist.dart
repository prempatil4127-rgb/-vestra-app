import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'collections.dart';
import 'effects.dart';
import 'shop.dart';

/// Everything the shopper hearted, as the shop's own cards (live price, stock and best coupon price).
class WishlistScreen extends StatelessWidget {
  const WishlistScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Saved'), actions: [
          TextButton.icon(
            icon: const Icon(Icons.collections_bookmark_outlined),
            label: const Text('Collections'),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CollectionsScreen())),
          ),
          const SizedBox(width: 6),
        ]),
        body: ListenableBuilder(
          listenable: app,
          builder: (context, _) => app.wished.isEmpty
              ? const MessagePanel(
                  icon: Icons.favorite_border_rounded,
                  title: 'Nothing saved yet',
                  body: 'Tap the heart on anything you like. It waits for you here.',
                )
              : FutureBuilder<List<Json>>(
                  // Keyed by the saved list, so un-hearting here refreshes the grid.
                  key: ValueKey(app.wished.join()),
                  future: api('browse', {'p_store': app.storeId, 'p_ids': app.wished, 'p_limit': 100}).then(asList),
                  builder: (context, snap) {
                    if (snap.hasError) return Center(child: Text('${snap.error}'));
                    if (!snap.hasData) return const SkeletonGrid();
                    final order = {for (final (i, id) in app.wished.indexed) id: i};
                    final cards = [...snap.data!]..sort((a, b) => (order[a['id']] ?? 0).compareTo(order[b['id']] ?? 0));
                    return GridView.builder(
                      padding: const EdgeInsets.all(16),
                      gridDelegate: productGridDelegate,
                      itemCount: cards.length,
                      itemBuilder: (context, i) => ProductCard(product: cards[i]),
                    );
                  },
                ),
        ),
      );
}
