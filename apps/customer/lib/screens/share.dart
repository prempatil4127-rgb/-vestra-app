import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:share_plus/share_plus.dart';
import 'package:vestra_core/vestra_core.dart';

/// Shares a product as a picture card (photo, brand, title, price) with a line of text, to WhatsApp, Instagram or
/// anywhere the phone offers.
Future<void> shareProduct(BuildContext context, Json product, {num? price}) => _shareCard(
      context,
      name: 'vestra-${product['id']}.png',
      text: '${product['title']} by ${product['brand']}${price == null ? '' : ', ${rupees(price)}'}, on Vestra. '
          'Delivered in minutes in Pune, and you can try it at the door.',
      card: _Card(
        images: [_firstImage(product)],
        kicker: product['brand'] as String? ?? '',
        title: product['title'] as String,
        line: price == null ? null : rupees(price),
      ),
    );

/// Shares a collection as one card with up to four of its photos.
Future<void> shareCollection(BuildContext context, String name, List<Json> products) => _shareCard(
      context,
      name: 'vestra-collection.png',
      text: 'My "$name" picks on Vestra: ${products.take(4).map((p) => p['title']).join(', ')}'
          '${products.length > 4 ? ' and more' : ''}.',
      card: _Card(
        images: [for (final p in products.take(4)) _firstImage(p)],
        kicker: 'My collection',
        title: name,
        line: '${products.length} piece${products.length == 1 ? '' : 's'}',
      ),
    );

/// Shares a creator's look as one card with up to four of its pieces.
Future<void> shareLook(BuildContext context, Json look, List<Json> pieces) {
  final handle = asJson(look['creator'])['handle'];
  return _shareCard(
    context,
    name: 'vestra-look-${look['id']}.png',
    text: '"${look['title']}" by @$handle on Vestra: ${pieces.take(4).map((p) => p['title']).join(', ')}. '
        'Delivered in minutes in Pune, and you can try it at the door.',
    card: _Card(
      images: [for (final p in pieces.take(4)) _firstImage(p)],
      kicker: 'Styled by @$handle',
      title: look['title'] as String,
      line: '${pieces.length} piece${pieces.length == 1 ? '' : 's'}',
    ),
  );
}

// browse() cards carry 'image'; product_detail() carries 'images', a list of paths.
String? _firstImage(Json p) => p['image'] as String? ?? (p['images'] as List?)?.firstOrNull as String?;

/// Shows the card, then turns it into a picture and opens the phone's share sheet.
Future<void> _shareCard(BuildContext context, {required Widget card, required String text, required String name}) =>
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => _SharePreview(card: card, text: text, name: name),
    );

class _SharePreview extends StatefulWidget {
  const _SharePreview({required this.card, required this.text, required this.name});
  final Widget card;
  final String text, name;

  @override
  State<_SharePreview> createState() => _SharePreviewState();
}

class _SharePreviewState extends State<_SharePreview> {
  final _key = GlobalKey();

  Future<void> _share() async {
    final box = _key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await box.toImage(pixelRatio: 3);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    await SharePlus.instance.share(ShareParams(
      text: widget.text,
      files: [XFile.fromData(png, mimeType: 'image/png', name: widget.name)],
      fileNameOverrides: [widget.name],
    ));
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Center(child: RepaintBoundary(key: _key, child: SizedBox(width: 280, child: widget.card))),
            const SizedBox(height: 18),
            BusyButton(onPressed: _share, child: const Text('Share')),
          ]),
        ),
      );
}

/// The picture that gets shared. Fixed light colours, so it looks the same whatever theme the phone uses.
class _Card extends StatelessWidget {
  const _Card({required this.images, required this.kicker, required this.title, this.line});
  final List<String?> images;
  final String kicker, title;
  final String? line;

  @override
  Widget build(BuildContext context) {
    const ink = Color(0xFF1B1320);
    const brand = Color(0xFFD81B60);
    Widget photo(String? path) => path == null
        ? const ColoredBox(color: Color(0xFFF3E8EE), child: Icon(Icons.checkroom_rounded, color: brand, size: 40))
        : Image.network(imageUrl(path), fit: BoxFit.cover);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [BoxShadow(color: Color(0x22000000), blurRadius: 18, offset: Offset(0, 6))],
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: AspectRatio(
            aspectRatio: 4 / 5,
            child: images.length < 2
                ? photo(images.firstOrNull)
                : GridView.count(
                    crossAxisCount: 2,
                    mainAxisSpacing: 3,
                    crossAxisSpacing: 3,
                    childAspectRatio: 4 / 5,
                    physics: const NeverScrollableScrollPhysics(),
                    children: [for (final i in images) photo(i)],
                  ),
          ),
        ),
        const SizedBox(height: 12),
        Text(kicker.toUpperCase(), style: const TextStyle(color: brand, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1)),
        const SizedBox(height: 2),
        Text(title, maxLines: 2, overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: ink, fontSize: 18, fontWeight: FontWeight.w800, height: 1.2)),
        const SizedBox(height: 10),
        Row(children: [
          if (line != null) Text(line!, style: const TextStyle(color: ink, fontSize: 16, fontWeight: FontWeight.w700)),
          const Spacer(),
          const Text('vestra', style: TextStyle(color: ink, fontSize: 18, fontWeight: FontWeight.w900, letterSpacing: -0.5)),
          const Text('.', style: TextStyle(color: brand, fontSize: 18, fontWeight: FontWeight.w900)),
        ]),
      ]),
    );
  }
}
