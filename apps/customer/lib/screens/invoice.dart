import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:share_plus/share_plus.dart';
import 'package:vestra_core/vestra_core.dart';

/// The tax invoice for a delivered order: one part per brand (the seller of its pieces) and one for Vestra's own
/// services (delivery, try at the door). Shared as a picture.
class InvoiceScreen extends StatefulWidget {
  const InvoiceScreen({super.key, required this.orderId});
  final String orderId;

  @override
  State<InvoiceScreen> createState() => _InvoiceScreenState();
}

class _InvoiceScreenState extends State<InvoiceScreen> {
  final _key = GlobalKey();

  Future<void> _share(Json inv) async {
    final box = _key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final png = (await (await box.toImage(pixelRatio: 2.5)).toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    final name = 'invoice-${inv['order_no']}.png';
    await SharePlus.instance.share(ShareParams(
      text: 'Invoice for Vestra order ${inv['order_no']}',
      files: [XFile.fromData(png, mimeType: 'image/png', name: name)],
      fileNameOverrides: [name],
    ));
  }

  @override
  Widget build(BuildContext context) => Live<Json>(
        load: () async => asJson(await api('order_invoice', {'p_order': widget.orderId})),
        wrap: (w) => Scaffold(appBar: AppBar(title: const Text('Invoice')), body: w),
        builder: (context, inv, _) => Scaffold(
          appBar: AppBar(title: const Text('Invoice'), actions: [
            IconButton(tooltip: 'Share', icon: const Icon(Icons.ios_share_rounded), onPressed: () => attempt(context, () => _share(inv))),
          ]),
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: RepaintBoundary(key: _key, child: InvoicePaper(inv: inv)),
          ),
        ),
      );
}
