import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'creator.dart';
import 'effects.dart';
import 'shop.dart';

/// One look: the styled photo, its line, and every piece in it, in the order Ops set.
class LookScreen extends StatelessWidget {
  const LookScreen({super.key, required this.look});
  final Json look;

  @override
  Widget build(BuildContext context) {
    final ids = [for (final i in look['product_ids'] as List) i as String];
    final screen = MediaQuery.sizeOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(look['title'] as String)),
      bottomNavigationBar: const BagBar(),
      body: Live<List<Json>>(
        load: () async {
          final cards = asList(await api('browse', {'p_store': app.storeId, 'p_ids': ids, 'p_limit': ids.length}));
          return cards..sort((a, b) => ids.indexOf(a['id'] as String).compareTo(ids.indexOf(b['id'] as String)));
        },
        placeholder: const SkeletonGrid(padding: EdgeInsets.fromLTRB(16, 16, 16, 24)),
        builder: (context, pieces, _) => CustomScrollView(slivers: [
          SliverToBoxAdapter(
            child: SizedBox(
              height: math.min(screen.width * 1.25, screen.height * 0.55),
              child: lookPhoto(look),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (look['creator'] case final Json creator) ...[
                  Text('by @${creator['handle']}', style: context.text.titleSmall?.copyWith(color: context.colors.accent)),
                  const SizedBox(height: 6),
                ],
                if (look['line'] case final String line) ...[
                  Text(line, style: editorial(context, size: 24)),
                  const SizedBox(height: 6),
                ],
                Text('${pieces.length} piece${pieces.length == 1 ? '' : 's'} in this look', style: context.text.bodySmall),
              ]),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            sliver: SliverGrid.builder(
              gridDelegate: productGridDelegate,
              itemCount: pieces.length,
              itemBuilder: (context, i) => ProductCard(product: pieces[i]),
            ),
          ),
        ]),
      ),
    );
  }
}
