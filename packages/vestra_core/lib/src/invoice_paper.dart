import 'package:flutter/material.dart';

import 'api.dart';
import 'format.dart';

/// An order's tax invoice (from order_invoice): one part per brand and one for Vestra's services.
/// Black on white, like paper, whatever the phone's theme.
class InvoicePaper extends StatelessWidget {
  const InvoicePaper({super.key, required this.inv});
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
