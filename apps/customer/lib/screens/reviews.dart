import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

/// A review photo's public link (review photos live in their own public bucket).
String reviewPhotoUrl(String path) => '$supabaseUrl/storage/v1/object/public/reviews/$path';

/// Stars, a few words and up to 4 photos for one piece from a delivered order. Pops true once saved.
class ReviewSheet extends StatefulWidget {
  const ReviewSheet({super.key, required this.item, this.rating = 0});
  final Json item;
  final int rating;

  @override
  State<ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends State<ReviewSheet> {
  late int _stars = widget.rating;
  final _words = TextEditingController();
  final _photos = <String>[];
  static const _labels = ['', 'Didn\'t like it', 'Not great', 'It\'s okay', 'Really nice', 'Love it'];

  @override
  void dispose() {
    _words.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final i = widget.item;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Rate ${i['title']}', style: context.text.titleLarge),
            Text(i['size'] == 'Free' ? '${i['colour']}' : 'Size ${i['size']} · ${i['colour']}', style: context.text.bodySmall),
            const SizedBox(height: 12),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              for (var s = 1; s <= 5; s++)
                IconButton(
                  tooltip: '$s star${s == 1 ? '' : 's'}',
                  iconSize: 40,
                  onPressed: () => setState(() => _stars = s),
                  icon: AnimatedScale(
                    scale: s <= _stars ? 1.1 : 1,
                    duration: const Duration(milliseconds: 160),
                    child: Icon(s <= _stars ? Icons.star_rounded : Icons.star_outline_rounded,
                        color: s <= _stars ? c.drone : c.muted),
                  ),
                ),
            ]),
            Text(_labels[_stars], textAlign: TextAlign.center, style: context.text.titleSmall),
            const SizedBox(height: 12),
            TextField(
              controller: _words,
              maxLength: 1000,
              minLines: 2,
              maxLines: 5,
              decoration: const InputDecoration(hintText: 'How was the fit and fabric? (optional)'),
            ),
            const SizedBox(height: 4),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final p in _photos)
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.network(reviewPhotoUrl(p), width: 72, height: 72, fit: BoxFit.cover),
                ),
              if (_photos.length < 4)
                InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => attempt(context, () async {
                    final path = await pickPrivatePhoto(context, 'reviews');
                    if (path != null) setState(() => _photos.add(path));
                  }),
                  child: Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(border: Border.all(color: c.line, width: 1.5), borderRadius: BorderRadius.circular(12)),
                    child: Icon(Icons.add_a_photo_outlined, color: c.muted),
                  ),
                ),
            ]),
            const SizedBox(height: 4),
            Text('Photos of you wearing it help others the most.', style: context.text.bodySmall),
            const SizedBox(height: 16),
            BusyButton(
              onPressed: _stars == 0
                  ? null
                  : () async {
                      await api('write_review', {
                        'p_order_item': i['id'],
                        'p_rating': _stars,
                        'p_body': _words.text,
                        'p_photos': _photos,
                      });
                      if (context.mounted) Navigator.pop(context, true);
                    },
              child: const Text('Post review'),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Ratings and reviews on a product page: the average, the star split, photos first.
class ProductReviews extends StatelessWidget {
  const ProductReviews({super.key, required this.product});
  final String product;

  @override
  Widget build(BuildContext context) => Live<Json>(
        load: () async => asJson(await api('product_reviews', {'p_product': product, 'p_limit': 10})),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, r, _) {
          final rating = r['rating'] as Json?;
          if (rating == null) return const SizedBox.shrink();
          final c = context.colors;
          final count = (rating['count'] as num).toInt();
          final stars = asJson(r['stars'] ?? const {});
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Ratings & reviews', style: context.text.titleLarge),
              const SizedBox(height: 10),
              Row(children: [
                Column(children: [
                  Text('${rating['avg']}', style: mono(context, size: 34, weight: FontWeight.w800)),
                  Row(children: [
                    for (var s = 1; s <= 5; s++)
                      Icon(s <= (rating['avg'] as num).round() ? Icons.star_rounded : Icons.star_outline_rounded,
                          size: 16, color: c.drone),
                  ]),
                  Text('$count review${count == 1 ? '' : 's'}', style: context.text.bodySmall),
                ]),
                const SizedBox(width: 20),
                Expanded(
                  child: Column(children: [
                    for (var s = 5; s >= 1; s--)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(children: [
                          SizedBox(width: 14, child: Text('$s', style: context.text.bodySmall)),
                          const SizedBox(width: 6),
                          Expanded(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: ((stars['$s'] as num?) ?? 0) / count,
                                minHeight: 6,
                                color: c.drone,
                                backgroundColor: c.line,
                              ),
                            ),
                          ),
                        ]),
                      ),
                  ]),
                ),
              ]),
              for (final x in asList(r['items'])) _ReviewTile(review: x),
            ]),
          );
        },
      );
}

class _ReviewTile extends StatelessWidget {
  const _ReviewTile({required this.review});
  final Json review;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final r = review;
    final photos = [for (final p in r['photos'] as List) '$p'];
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          for (var s = 1; s <= 5; s++)
            Icon(s <= (r['rating'] as num) ? Icons.star_rounded : Icons.star_outline_rounded, size: 16, color: c.drone),
          const SizedBox(width: 8),
          Expanded(
            child: Text('${r['name']} · bought size ${r['size']}', style: context.text.bodySmall, overflow: TextOverflow.ellipsis),
          ),
        ]),
        if (r['body'] != null) ...[const SizedBox(height: 6), Text('${r['body']}', style: context.text.bodyMedium)],
        if (photos.isNotEmpty) ...[
          const SizedBox(height: 10),
          SizedBox(
            height: 88,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: photos.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, i) => ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.network(reviewPhotoUrl(photos[i]), width: 88, height: 88, fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => Container(width: 88, color: c.line)),
              ),
            ),
          ),
        ],
      ]),
    );
  }
}
