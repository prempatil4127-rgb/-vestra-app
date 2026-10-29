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
            child: RepaintBoundary(key: _key, child: _Paper(inv: inv)),
          ),
        ),
      );
}

/// Black on white, like paper, whatever the phone's theme.
class _Paper extends StatelessWidget {
  const _Paper({required this.inv});
  final Json inv;

  static const _ink = Color(0xFF1B1320), _muted = Color(0xFF6B6170), _line = Color(0xFFE5DCE0);

  @override
  Widget build(BuildContext context) {
    TextStyle t(double size, {FontWeight w = FontWeight.w500, Color c = _ink}) => TextStyle(fontSize: size, fontWeight: w, color: c, height: 1.35);
    Widget row(String l, String r, {bool strong = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 1.5),
          child: Row(children: [
            Expanded(child: Text(l, style: t(12, w: strong ? FontWeight.w800 : FontWeight.w500))),
            Text(r, style: t(12, w: strong ? FontWeight.w800 : FontWeight.w600)),
          ]),
        );
    Widget part(String title, Json p, List<Json> items, {required bool goods}) => Container(
          margin: const EdgeInsets.only(top: 14),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(border: Border.all(color: _line), borderRadius: BorderRadius.circular(10)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title.toUpperCase(), style: t(10, w: FontWeight.w800, c: _muted)),
            const SizedBox(height: 4),
            Text(p['name'] as String? ?? '', style: t(14, w: FontWeight.w800)),
            Text('GSTIN: ${p['gstin'] ?? 'not given'} · Invoice ${p['invoice_no']}', style: t(11, c: _muted)),
            const Divider(color: _line, height: 18),
            for (final i in items) ...[
              Text(goods ? '${i['title']} · ${i['size'] == 'Free' ? '' : 'Size ${i['size']} · '}Qty ${i['qty']}' : '${i['title']}',
                  style: t(12, w: FontWeight.w700)),
              Text(goods ? 'HSN ${i['hsn'] ?? '—'} · GST ${i['rate']}%' : 'SAC ${i['sac']} · GST ${i['rate']}%', style: t(11, c: _muted)),
              if (goods) row('Price', rupees((i['price'] as num) * (i['qty'] as num))),
              if (goods && (i['discount'] as num) > 0) row('Coupon', '−${rupees(i['discount'] as num)}'),
              row('Taxable value', rupees(i['taxable'] as num)),
              row('CGST ${(i['rate'] as num) / 2}% + SGST ${(i['rate'] as num) / 2}%', rupees(i['tax'] as num)),
              const SizedBox(height: 8),
            ],
            if (goods) row('Total', rupees(p['total'] as num), strong: true),
          ]),
        );
    final services = asList(asJson(inv['services'])['items']);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text('vestra', style: t(22, w: FontWeight.w900)),
          Text('.', style: t(22, w: FontWeight.w900, c: const Color(0xFFD81B60))),
          const Spacer(),
          Text('TAX INVOICE', style: t(12, w: FontWeight.w800, c: _muted)),
        ]),
        const SizedBox(height: 10),
        row('Order', inv['order_no'] as String),
        row('Date', dayAndTime(inv['date'])),
        row('Place of supply', inv['place_of_supply'] as String),
        const SizedBox(height: 8),
        Text('Billed to', style: t(11, c: _muted)),
        Text('${asJson(inv['buyer'])['name'] ?? ''}\n${asJson(inv['buyer'])['address']}', style: t(12)),
        const SizedBox(height: 6),
        Text('Shipped from', style: t(11, c: _muted)),
        Text('${asJson(inv['dispatched_from'])['name']}, ${asJson(inv['dispatched_from'])['address']}', style: t(12)),
        for (final s in asList(inv['sellers'])) part('Sold by', s, asList(s['items']), goods: true),
        if (services.isNotEmpty) part('Services by', asJson(inv['services']), services, goods: false),
        const SizedBox(height: 14),
        row('Amount paid', rupees(inv['total'] as num), strong: true),
        const SizedBox(height: 6),
        Text('Prices include GST. This is a computer-generated invoice and needs no signature.', style: t(10, c: _muted)),
      ]),
    );
  }
}
