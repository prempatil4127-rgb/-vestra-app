import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'brand.dart';

/// Every brand with pieces at the shopper's store, A to Z, with a search box.
class BrandsScreen extends StatefulWidget {
  const BrandsScreen({super.key});

  @override
  State<BrandsScreen> createState() => _BrandsScreenState();
}

class _BrandsScreenState extends State<BrandsScreen> {
  String _q = '';

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('All brands')),
        body: Live<List<Json>>(
          load: () async => asList(await api('shop_brands', {'p_store': app.storeId})),
          builder: (context, brands, _) {
            final shown = [for (final b in brands) if ((b['name'] as String).toLowerCase().contains(_q)) b];
            return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
              TextField(
                onChanged: (v) => setState(() => _q = v.trim().toLowerCase()),
                decoration: const InputDecoration(hintText: 'Search brands', prefixIcon: Icon(Icons.search_rounded)),
              ),
              const SizedBox(height: 8),
              if (shown.isEmpty)
                const MessagePanel(icon: Icons.storefront_outlined, title: 'No brand by that name', body: 'Check the spelling, or try a shorter name.'),
              for (final (i, b) in shown.indexed) ...[
                if (i == 0 || _letter(b) != _letter(shown[i - 1]))
                  Padding(padding: const EdgeInsets.fromLTRB(4, 16, 0, 4), child: SectionLabel(_letter(b))),
                Card(
                  margin: const EdgeInsets.only(bottom: 6),
                  child: ListTile(
                    leading: CircleAvatar(
                      backgroundColor: context.colors.accent.withValues(alpha: 0.12),
                      child: Text(_letter(b), style: context.text.titleMedium?.copyWith(color: context.colors.accent)),
                    ),
                    title: Text(b['name'] as String, style: context.text.titleSmall),
                    subtitle: Text.rich(TextSpan(children: [
                      TextSpan(text: '${b['pieces']} piece${b['pieces'] == 1 ? '' : 's'}'),
                      if ((b['off'] as num? ?? 0) >= 10)
                        TextSpan(
                            text: ' · Up to ${b['off']}% off',
                            style: TextStyle(color: context.colors.accent, fontWeight: FontWeight.w700)),
                    ])),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.push(context,
                        MaterialPageRoute(builder: (_) => BrandScreen(brandId: b['id'] as String, name: b['name'] as String))),
                  ),
                ),
              ],
            ]);
          },
        ),
      );

  static String _letter(Json b) {
    final first = (b['name'] as String).trim().characters.first.toUpperCase();
    return RegExp('[A-Z]').hasMatch(first) ? first : '#';
  }
}
