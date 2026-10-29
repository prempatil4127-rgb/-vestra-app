import 'dart:convert';

import 'package:csv/csv.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:vestra_core/vestra_core.dart';

import 'brand_account.dart';
import 'ui.dart';

final brandPages = [
  ConsolePage('Dashboard', Icons.speed_rounded, (_) => const _Dashboard()),
  ConsolePage('Products', Icons.checkroom_rounded, (_) => const _Products(), group: 'Products'),
  ConsolePage('Bulk upload', Icons.upload_file_rounded, (_) => const _BulkUpload(), group: 'Products'),
  ConsolePage('Send stock', Icons.local_shipping_outlined, (_) => const _SendStock(), group: 'Stock'),
  ConsolePage('Inventory', Icons.inventory_2_outlined, (_) => const _Inventory(), group: 'Stock'),
  ConsolePage('Sales', Icons.insights_rounded, (_) => const _Sales(), group: 'Money'),
  ConsolePage('Payouts', Icons.account_balance_outlined, (_) => const _Payouts(), group: 'Money'),
  ConsolePage('Team', Icons.group_outlined, (_) => const BrandTeam(), group: 'Account'),
  ConsolePage('Business details', Icons.storefront_outlined, (_) => const BrandBusiness(), group: 'Account'),
];

Color _statusColor(BuildContext context, String s) => switch (s) {
  'live' || 'received' || 'paid' => context.colors.ok,
  'rejected' => context.colors.danger,
  'in_review' || 'notified' || 'draft' => context.colors.warn,
  _ => context.colors.muted,
};

// Dashboard ------------------------------------------------------------------

class _Dashboard extends StatelessWidget {
  const _Dashboard();

  @override
  Widget build(BuildContext context) => Live<Json>(
    load: () async => asJson(await api('brand_dashboard')),
    builder: (context, d, _) {
      final b = asJson(d['brand']);
      final s = asJson(d['sales']);
      final p = asJson(d['products']);
      final c = context.colors;
      return PageFrame(
        title: b['name'] as String,
        subtitle: b['status'] == 'approved'
            ? 'Selling on Vestra · ${b['commission_pct']}% commission'
            : 'Your brand is ${humanize(b['status'] as String).toLowerCase()}. Vestra will approve it after checking your documents.',
        children: [
          if (b['status'] == 'pending')
            Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: c.tint, borderRadius: BorderRadius.circular(16)),
              child: Row(
                children: [
                  Icon(Icons.fact_check_outlined, color: c.accent),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Finish setting up: add your bank details and upload five documents in Business details. '
                      'You can add products in the meantime; they go live after Vestra approves your brand.',
                      style: context.text.bodyMedium,
                    ),
                  ),
                ],
              ),
            ),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              StatTile('Sales, 7 days', rupees(s['gross_7d'] as num)),
              StatTile('Sales, 30 days', rupees(s['gross_30d'] as num)),
              StatTile('Pieces sold, 30 days', '${s['units_30d']}'),
              StatTile('Return rate', '${s['return_rate_30d']}%', tone: (s['return_rate_30d'] as num) > 25 ? c.warn : null),
              StatTile('Live products', '${p['live']}'),
              StatTile('Low on stock', '${d['low_stock']}', tone: (d['low_stock'] as num) > 0 ? c.warn : null),
            ],
          ),
          if ((p['rejected'] as num) > 0 || (p['in_review'] as num) > 0) ...[
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              children: [
                if ((p['in_review'] as num) > 0) StatusPill('${p['in_review']} in review', color: c.warn),
                if ((p['rejected'] as num) > 0) StatusPill('${p['rejected']} need changes', color: c.danger),
                if ((p['draft'] as num) > 0) StatusPill('${p['draft']} drafts', color: c.muted),
              ],
            ),
          ],
          const SizedBox(height: 24),
          const SectionLabel('Best sellers, 30 days'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'No sales yet. Send stock to a store to start selling.',
            columns: const ['Product', 'Pieces sold'],
            rows: [
              for (final t in asList(d['top']))
                DataRow(cells: [DataCell(Text(t['title'] as String)), monoCell(context, '${t['units']}')]),
            ],
          ),
        ],
      );
    },
  );
}

// Products -------------------------------------------------------------------

class _Products extends StatefulWidget {
  const _Products();

  @override
  State<_Products> createState() => _ProductsState();
}

class _ProductsState extends State<_Products> {
  String? _status;
  int _version = 0;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey('$_status|$_version'),
    load: () async => asList(await api('brand_products', {'p_status': _status})),
    builder: (context, products, reload) => PageFrame(
      title: 'Products',
      actions: [
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size(140, 44)),
          icon: const Icon(Icons.add_rounded),
          label: const Text('New product'),
          onPressed: () async {
            await Navigator.push(context, MaterialPageRoute(builder: (_) => const ProductEditor()));
            setState(() => _version++);
          },
        ),
      ],
      children: [
        Wrap(
          spacing: 8,
          children: [
            for (final s in [null, 'draft', 'in_review', 'live', 'rejected'])
              ChoiceChip(
                label: Text(s == null ? 'All' : humanize(s)),
                selected: _status == s,
                onSelected: (_) => setState(() => _status = s),
              ),
          ],
        ),
        const SizedBox(height: 14),
        TableCard(
          empty: 'No products yet. Add one, or upload a spreadsheet.',
          columns: const ['Product', 'Category', 'Sizes', 'Price', 'Stock', 'Status', ''],
          rows: [
            for (final p in products)
              DataRow(
                cells: [
                  DataCell(
                    Row(
                      children: [
                        SizedBox(
                          width: 32,
                          height: 40,
                          child: ProductSwatch(
                            hex: asList(p['skus']).firstOrNull?['colour_hex'] as String?,
                            category: p['category_slug'] as String?,
                            image: (p['images'] as List?)?.firstOrNull as String?,
                            radius: 6,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(p['title'] as String),
                      ],
                    ),
                  ),
                  DataCell(Text(p['category'] as String)),
                  DataCell(Text(asList(p['skus']).map((s) => s['size']).toSet().join(', '))),
                  monoCell(
                    context,
                    asList(p['skus']).isEmpty
                        ? '—'
                        : rupees(asList(p['skus']).map((s) => s['price'] as num).reduce((a, b) => a < b ? a : b)),
                  ),
                  monoCell(context, '${asList(p['skus']).fold<num>(0, (n, s) => n + (s['stock'] as num))}'),
                  DataCell(
                    Tooltip(
                      message: p['review_note'] as String? ?? '',
                      child: StatusPill(
                        humanize(p['status'] as String),
                        color: _statusColor(context, p['status'] as String),
                      ),
                    ),
                  ),
                  DataCell(
                    TextButton(
                      onPressed: () async {
                        await Navigator.push(context, MaterialPageRoute(builder: (_) => ProductEditor(product: p)));
                        await reload();
                      },
                      child: Text(p['status'] == 'draft' || p['status'] == 'rejected' ? 'Edit' : 'Prices'),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

const _occasions = ['party', 'festive', 'haldi', 'work', 'college', 'brunch', 'date', 'casual', 'travel', 'daily'];

/// Create or edit a product. Drafts and sent-back products are fully editable; live products only change
/// price, MRP and whether a size is on sale.
class ProductEditor extends StatefulWidget {
  const ProductEditor({super.key, this.product});
  final Json? product;

  @override
  State<ProductEditor> createState() => _ProductEditorState();
}

class _SkuRow {
  _SkuRow([Json? s])
    : id = s?['id'] as String?,
      size = TextEditingController(text: s?['size'] as String?),
      colour = TextEditingController(text: s?['colour'] as String?),
      hex = TextEditingController(text: s?['colour_hex'] as String? ?? '#'),
      mrp = TextEditingController(text: s == null ? '' : '${(s['mrp'] as num) / 100}'),
      price = TextEditingController(text: s == null ? '' : '${(s['price'] as num) / 100}'),
      barcode = TextEditingController(text: s?['barcode'] as String?),
      code = TextEditingController(text: s?['sku_code'] as String?),
      active = s?['is_active'] as bool? ?? true;
  final String? id;
  final TextEditingController size, colour, hex, mrp, price, barcode, code;
  bool active;

  void dispose() {
    for (final c in [size, colour, hex, mrp, price, barcode, code]) {
      c.dispose();
    }
  }
}

class _ProductEditorState extends State<ProductEditor> {
  late final Json p = widget.product ?? {};
  late final _title = TextEditingController(text: p['title'] as String?);
  late final _description = TextEditingController(text: p['description'] as String?);
  late final _fabric = TextEditingController(text: p['fabric'] as String?);
  late final _care = TextEditingController(text: p['care'] as String?);
  late final _hsn = TextEditingController(text: p['hsn_code'] as String?);
  late final _gst = TextEditingController(text: '${p['gst_rate'] ?? 5}');
  late final _country = TextEditingController(text: p['country_of_origin'] as String? ?? 'India');
  late final _maker = TextEditingController(text: p['manufacturer'] as String?);
  late final _packer = TextEditingController(text: p['packer'] as String?);
  late final _importer = TextEditingController(text: p['importer'] as String?);
  late bool _noReturns = p['no_returns'] == true;
  late String? _category = p['category_slug'] as String?;
  late String _gender = p['gender'] as String? ?? 'women';
  late final Set<String> _occ = {for (final o in (p['occasions'] as List? ?? [])) o as String};
  late final List<_SkuRow> _skus = [for (final s in asList(p['skus'])) _SkuRow(s)];
  late String? _id = p['id'] as String?;
  late String _status = p['status'] as String? ?? 'draft';
  late final List<String> _images = [for (final i in (p['images'] as List? ?? const [])) i as String];
  String? _folder;
  bool _uploading = false;

  bool get _editable => _status == 'draft' || _status == 'rejected';

  @override
  void initState() {
    super.initState();
    if (_skus.isEmpty) _skus.add(_SkuRow());
  }

  @override
  void dispose() {
    for (final c in [_title, _description, _fabric, _care, _hsn, _gst, _country, _maker, _packer, _importer]) {
      c.dispose();
    }
    for (final s in _skus) {
      s.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final skus = <Json>[];
    for (final s in _skus) {
      final mrp = paiseFrom(s.mrp.text);
      final price = paiseFrom(s.price.text);
      if (s.size.text.trim().isEmpty || s.colour.text.trim().isEmpty || mrp == null || price == null) {
        throw ApiException('FORM', 'Every row needs a size, a colour, an MRP and a price.');
      }
      skus.add({
        'id': s.id,
        'size': s.size.text.trim(),
        'colour': s.colour.text.trim(),
        'colour_hex': RegExp(r'^#[0-9A-Fa-f]{6}$').hasMatch(s.hex.text.trim()) ? s.hex.text.trim() : null,
        'mrp': mrp,
        'price': price,
        'barcode': s.barcode.text.trim(),
        'sku_code': s.code.text.trim(),
      });
    }
    final saved = asJson(
      await api('brand_save_product', {
        'p': {
          'id': _id,
          'title': _title.text,
          'category_slug': _category,
          'description': _description.text.trim().isEmpty ? null : _description.text.trim(),
          'fabric': _fabric.text.trim().isEmpty ? null : _fabric.text.trim(),
          'care': _care.text.trim().isEmpty ? null : _care.text.trim(),
          'gender': _gender,
          'occasions': _occ.toList(),
          'hsn_code': _hsn.text.trim(),
          'gst_rate': double.tryParse(_gst.text) ?? 5,
          'no_returns': _noReturns,
          'country_of_origin': _country.text.trim(),
          'manufacturer': _maker.text.trim(),
          'packer': _packer.text.trim(),
          'importer': _importer.text.trim(),
          'skus': skus,
        },
      }),
    );
    await api('brand_set_images', {'p_product': saved['id'], 'p_images': _images});
    setState(() {
      _id = saved['id'] as String;
      _status = saved['status'] as String;
    });
    if (mounted) showNote(context, 'Saved as a draft.');
  }

  /// Uploads into the brand's own folder, which the storage rules require.
  Future<void> _addPhoto() async {
    setState(() => _uploading = true);
    try {
      _folder ??= asList(asJson(await api('me'))['brands']).first['id'] as String;
      final path = await pickAndUploadImage(_folder!);
      if (path != null) setState(() => _images.add(path));
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _savePrices() async {
    for (final s in _skus) {
      await api('brand_update_sku', {
        'p_sku': s.id,
        'p_price': paiseFrom(s.price.text),
        'p_mrp': paiseFrom(s.mrp.text),
        'p_is_active': s.active,
      });
    }
    if (mounted) showNote(context, 'Prices updated. Customers see them straight away.');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(
        title: Text(_id == null ? 'New product' : (_title.text.isEmpty ? 'Product' : _title.text)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: StatusPill(humanize(_status), color: _statusColor(context, _status)),
          ),
        ],
      ),
      body: Live<List<Json>>(
        load: () async => asList(await api('categories_tree')),
        builder: (context, tree, _) => ListView(
          padding: const EdgeInsets.fromLTRB(28, 8, 28, 40),
          children: [
            if (p['review_note'] != null && _status == 'rejected')
              Container(
                margin: const EdgeInsets.only(bottom: 16),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: c.danger.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text('Vestra asked for changes: ${p['review_note']}', style: context.text.bodyMedium),
              ),
            if (!_editable)
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Text(
                  'This product is ${humanize(_status).toLowerCase()}. You can change prices and switch sizes on or off here. '
                  'For other changes, message Vestra support.',
                  style: context.text.bodyMedium?.copyWith(color: c.muted),
                ),
              ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _title,
                    enabled: _editable,
                    decoration: const InputDecoration(labelText: 'Title, e.g. Satin Slip Dress'),
                  ),
                  const SizedBox(height: 16),
                  Text('Photos', style: context.text.titleSmall),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      for (final (i, img) in _images.indexed)
                        Stack(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: SizedBox(
                                width: 96,
                                height: 120,
                                child: Image.network(
                                  imageUrl(img),
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, _, _) => Icon(Icons.broken_image_outlined, color: c.muted),
                                ),
                              ),
                            ),
                            if (i == 0) const Positioned(left: 4, bottom: 4, child: StatusPill('Cover')),
                            if (_editable)
                              Positioned(
                                top: 2,
                                right: 2,
                                child: IconButton.filledTonal(
                                  visualDensity: VisualDensity.compact,
                                  iconSize: 16,
                                  tooltip: 'Remove',
                                  icon: const Icon(Icons.close_rounded),
                                  onPressed: () => setState(() => _images.removeAt(i)),
                                ),
                              ),
                          ],
                        ),
                      if (_editable && _images.length < 8)
                        InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: _uploading ? null : () => attempt(context, _addPhoto),
                          child: Container(
                            width: 96,
                            height: 120,
                            decoration: BoxDecoration(
                              border: Border.all(color: c.line, width: 1.5),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: _uploading
                                ? const Loader()
                                : Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(Icons.add_a_photo_outlined, color: c.accent),
                                      const SizedBox(height: 4),
                                      Text('Add photo', style: context.text.bodySmall),
                                    ],
                                  ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Up to 8 photos; the first is the cover. JPG, PNG or WebP under 5 MB. Saved with the draft.',
                    style: context.text.bodySmall,
                  ),
                  if (_id != null) _TryOnPicture(productId: _id!),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<String>(
                    initialValue: _category,
                    decoration: const InputDecoration(labelText: 'Category'),
                    items: [
                      for (final parent in tree)
                        for (final child in asList(parent['children']))
                          DropdownMenuItem(
                            value: child['slug'] as String,
                            child: Text('${parent['name']} · ${child['name']}'),
                          ),
                    ],
                    onChanged: _editable ? (v) => setState(() => _category = v) : null,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _description,
                    enabled: _editable,
                    minLines: 2,
                    maxLines: 5,
                    decoration: const InputDecoration(labelText: 'Description'),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _fabric,
                          enabled: _editable,
                          decoration: const InputDecoration(labelText: 'Fabric'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _care,
                          enabled: _editable,
                          decoration: const InputDecoration(labelText: 'Care'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          initialValue: _gender,
                          decoration: const InputDecoration(labelText: 'For'),
                          items: [
                            for (final g in ['women', 'men', 'unisex'])
                              DropdownMenuItem(value: g, child: Text(humanize(g))),
                          ],
                          onChanged: _editable ? (v) => setState(() => _gender = v!) : null,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _hsn,
                          enabled: _editable,
                          decoration: const InputDecoration(labelText: 'HSN code'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _gst,
                          enabled: _editable,
                          decoration: const InputDecoration(labelText: 'GST %'),
                        ),
                      ),
                    ],
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: _noReturns,
                    onChanged: _editable ? (v) => setState(() => _noReturns = v) : null,
                    title: const Text('No returns'),
                    subtitle: const Text('For innerwear, opened beauty and similar. Shoppers can\'t return, swap or hand it back at the door.'),
                  ),
                  const SizedBox(height: 14),
                  // The law asks for these on the product page. Needed before the product can go to review.
                  const SectionLabel('Who made it (shown to shoppers)'),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _country,
                    enabled: _editable,
                    decoration: const InputDecoration(labelText: 'Country of origin'),
                  ),
                  const SizedBox(height: 12),
                  for (final (controller, label) in [
                    (_maker, 'Manufacturer: name and full address with PIN code'),
                    (_packer, 'Packer: name and address (if not the manufacturer)'),
                    (_importer, 'Importer: name and address (if made outside India)'),
                  ]) ...[
                    TextField(
                      controller: controller,
                      enabled: _editable,
                      maxLength: 400,
                      minLines: 1,
                      maxLines: 3,
                      decoration: InputDecoration(labelText: label),
                    ),
                    const SizedBox(height: 4),
                  ],
                  const SizedBox(height: 14),
                  const SectionLabel('Occasions'),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final o in _occasions)
                        FilterChip(
                          label: Text(humanize(o)),
                          selected: _occ.contains(o),
                          onSelected: _editable ? (on) => setState(() => on ? _occ.add(o) : _occ.remove(o)) : null,
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),
            const SectionLabel('Sizes and colours'),
            const SizedBox(height: 8),
            for (final (n, s) in _skus.indexed)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
                child: Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      width: 90,
                      child: TextField(
                        controller: s.size,
                        enabled: _editable,
                        decoration: const InputDecoration(labelText: 'Size'),
                      ),
                    ),
                    SizedBox(
                      width: 140,
                      child: TextField(
                        controller: s.colour,
                        enabled: _editable,
                        decoration: const InputDecoration(labelText: 'Colour'),
                      ),
                    ),
                    SizedBox(
                      width: 120,
                      child: TextField(
                        controller: s.hex,
                        enabled: _editable,
                        decoration: const InputDecoration(labelText: 'Colour code'),
                      ),
                    ),
                    SizedBox(
                      width: 110,
                      child: TextField(
                        controller: s.mrp,
                        decoration: const InputDecoration(labelText: 'MRP ₹'),
                      ),
                    ),
                    SizedBox(
                      width: 110,
                      child: TextField(
                        controller: s.price,
                        decoration: const InputDecoration(labelText: 'Price ₹'),
                      ),
                    ),
                    SizedBox(
                      width: 160,
                      child: TextField(
                        controller: s.barcode,
                        enabled: _editable,
                        decoration: const InputDecoration(labelText: 'Barcode (optional)'),
                      ),
                    ),
                    SizedBox(
                      width: 170,
                      child: TextField(
                        controller: s.code,
                        enabled: _editable,
                        decoration: const InputDecoration(labelText: 'SKU code (optional)'),
                      ),
                    ),
                    if (!_editable)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Switch(value: s.active, onChanged: (v) => setState(() => s.active = v)),
                          Text(s.active ? 'On sale' : 'Hidden', style: context.text.bodySmall),
                        ],
                      ),
                    if (_editable && _skus.length > 1)
                      IconButton(
                        tooltip: 'Remove row',
                        icon: const Icon(Icons.delete_outline_rounded),
                        onPressed: () => setState(() => _skus.removeAt(n).dispose()),
                      ),
                  ],
                ),
              ),
            if (_editable)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('Add a size or colour'),
                  onPressed: () => setState(() {
                    final last = _skus.lastOrNull;
                    _skus.add(
                      _SkuRow(
                        {
                          if (last != null) 'colour': last.colour.text,
                          if (last != null) 'colour_hex': last.hex.text,
                          if (last != null && paiseFrom(last.mrp.text) != null) 'mrp': paiseFrom(last.mrp.text),
                          if (last != null && paiseFrom(last.price.text) != null) 'price': paiseFrom(last.price.text),
                        }..removeWhere((_, v) => v == null),
                      ),
                    );
                  }),
                ),
              ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                if (_editable) ...[
                  SizedBox(
                    width: 200,
                    child: BusyButton(outlined: true, onPressed: _save, child: const Text('Save draft')),
                  ),
                  SizedBox(
                    width: 240,
                    child: BusyButton(
                      onPressed: () async {
                        await _save();
                        await api('brand_submit_product', {'p_product': _id});
                        setState(() => _status = 'in_review');
                        if (context.mounted) showNote(context, 'Sent to Vestra for review. Usually done within a day.');
                      },
                      child: const Text('Save and send for review'),
                    ),
                  ),
                ] else
                  SizedBox(
                    width: 200,
                    child: BusyButton(onPressed: _savePrices, child: const Text('Save prices')),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// Bulk upload ----------------------------------------------------------------

const _template =
    'title,category_slug,size,colour,colour_hex,mrp,price,sku_code,barcode,weight_g,hsn_code,gst_rate,gender,occasions,fabric,description,'
    'country_of_origin,manufacturer,packer,importer';

class _BulkUpload extends StatefulWidget {
  const _BulkUpload();

  @override
  State<_BulkUpload> createState() => _BulkUploadState();
}

class _BulkUploadState extends State<_BulkUpload> {
  List<Json>? _rows;
  String? _file;
  Json? _result;

  Future<void> _pick() async {
    final file = (await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['csv'])).firstOrNull;
    if (file == null) return;
    final table = Csv().decode(utf8.decode(await file.readAsBytes(), allowMalformed: true));
    if (table.length < 2) throw ApiException('EMPTY_FILE', 'The file needs a header row and at least one product row.');
    final header = [for (final h in table.first) h.toString().trim().toLowerCase()];
    final rows = [
      for (final r in table.skip(1))
        if (r.any((v) => v.toString().trim().isNotEmpty))
          {for (var i = 0; i < header.length && i < r.length; i++) header[i]: r[i].toString().trim()},
    ];
    setState(() {
      _rows = rows;
      _file = file.name;
      _result = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rows = _rows;
    final errors = asList(_result?['errors']);
    return PageFrame(
      title: 'Bulk upload',
      subtitle: 'Add many products at once from a spreadsheet saved as CSV. Prices are in rupees. One row per size and colour.',
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionLabel('Column headers (first row)'),
              const SizedBox(height: 6),
              SelectableText(_template, style: mono(context, size: 12)),
              const SizedBox(height: 8),
              Text(
                'Category codes look like women-dresses, men-tees, beauty-lips. Separate occasions with |, e.g. party|festive. '
                'Manufacturer is needed before review (name and address with PIN code); importer too if made outside India.',
                style: context.text.bodySmall,
              ),
              TextButton.icon(
                icon: const Icon(Icons.copy_rounded),
                label: const Text('Copy headers'),
                onPressed: () async {
                  await Clipboard.setData(const ClipboardData(text: _template));
                  if (context.mounted) showNote(context, 'Copied. Paste into the first row of your sheet.');
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            SizedBox(
              width: 200,
              child: BusyButton(outlined: true, onPressed: _pick, child: const Text('Choose CSV file')),
            ),
            const SizedBox(width: 12),
            if (_file != null) Text('$_file · ${rows!.length} rows', style: context.text.bodyMedium),
          ],
        ),
        if (rows != null && rows.isNotEmpty) ...[
          const SizedBox(height: 16),
          TableCard(
            columns: const ['#', 'Title', 'Category', 'Size', 'Colour', 'MRP', 'Price'],
            rows: [
              for (final (i, r) in rows.take(8).indexed)
                DataRow(
                  cells: [
                    monoCell(context, '${i + 1}'),
                    DataCell(Text(r['title'] as String? ?? '')),
                    DataCell(Text(r['category_slug'] as String? ?? '')),
                    DataCell(Text(r['size'] as String? ?? '')),
                    DataCell(Text(r['colour'] as String? ?? '')),
                    monoCell(context, r['mrp'] as String? ?? ''),
                    monoCell(context, r['price'] as String? ?? ''),
                  ],
                ),
            ],
          ),
          if (rows.length > 8)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('…and ${rows.length - 8} more', style: context.text.bodySmall),
            ),
          const SizedBox(height: 16),
          SizedBox(
            width: 260,
            child: BusyButton(
              onPressed: () async {
                final r = asJson(await api('brand_bulk_import', {'p_rows': rows}));
                setState(() => _result = r);
              },
              child: Text('Check and import ${rows.length} rows'),
            ),
          ),
        ],
        if (_result?['ok'] == true) ...[
          const SizedBox(height: 16),
          Text(
            'Imported ${_result!['products']} products with ${_result!['skus']} sizes as drafts. Open Products to send them for review.',
            style: context.text.titleSmall?.copyWith(color: c.ok),
          ),
        ],
        if (errors.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(
            'Nothing was imported. Fix these rows and upload again:',
            style: context.text.titleSmall?.copyWith(color: c.danger),
          ),
          const SizedBox(height: 8),
          TableCard(
            columns: const ['Row', 'Column', 'Problem'],
            rows: [
              for (final e in errors)
                DataRow(
                  cells: [
                    monoCell(context, '${(e['row'] as num) + 1}'),
                    monoCell(context, e['field'] as String),
                    DataCell(Text(e['message'] as String)),
                  ],
                ),
            ],
          ),
          Text('Row numbers match your spreadsheet (the header is row 1).', style: context.text.bodySmall),
        ],
      ],
    );
  }
}

// Send stock -----------------------------------------------------------------

class _SendStock extends StatefulWidget {
  const _SendStock();

  @override
  State<_SendStock> createState() => _SendStockState();
}

class _SendStockState extends State<_SendStock> {
  String? _store;
  final Map<String, TextEditingController> _qty = {};
  DateTime _expected = DateTime.now().add(const Duration(days: 1));
  int _version = 0;

  @override
  void dispose() {
    for (final c in _qty.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    key: ValueKey(_version),
    load: () async => (asList(await api('list_stores')), asList(await api('brand_shipments'))),
    builder: (context, data, _) {
      final (stores, shipments) = data;
      return PageFrame(
        title: 'Send stock',
        subtitle: 'Tell a store what you\'re sending. The store scans it in when it arrives.',
        children: [
          Wrap(
            spacing: 8,
            children: [
              for (final s in stores.where((s) => s['is_active'] == true))
                ChoiceChip(
                  label: Text('${s['code']} · ${s['name']}'),
                  selected: _store == s['id'],
                  onSelected: (_) => setState(() {
                    _store = s['id'] as String;
                    _qty.clear();
                  }),
                ),
            ],
          ),
          const SizedBox(height: 16),
          if (_store != null)
            Live<List<Json>>(
              key: ValueKey(_store),
              load: () async => asList(await api('brand_suggest_stock', {'p_store': _store})),
              builder: (context, suggestions, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TableCard(
                    empty: 'This store has enough of everything for now.',
                    columns: const ['Product', 'Size', 'Colour', 'In store', 'Sold, 14 days', 'Send'],
                    rows: [
                      for (final s in suggestions)
                        DataRow(
                          cells: [
                            DataCell(Text(s['title'] as String)),
                            DataCell(Text(s['size'] as String)),
                            DataCell(Text(s['colour'] as String)),
                            monoCell(context, '${s['available']}'),
                            monoCell(context, '${s['sold_14d']}'),
                            DataCell(
                              SizedBox(
                                width: 70,
                                child: TextField(
                                  controller: _qty.putIfAbsent(
                                    s['sku_id'] as String,
                                    () => TextEditingController(text: '${s['suggested']}'),
                                  ),
                                  keyboardType: TextInputType.number,
                                  style: mono(context),
                                ),
                              ),
                            ),
                          ],
                        ),
                    ],
                  ),
                  if (suggestions.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.event_outlined),
                          label: Text('Arrives ${DateFormat('d MMM').format(_expected)}'),
                          onPressed: () async {
                            final d = await showDatePicker(
                              context: context,
                              firstDate: DateTime.now(),
                              lastDate: DateTime.now().add(const Duration(days: 30)),
                              initialDate: _expected,
                            );
                            if (d != null) setState(() => _expected = d);
                          },
                        ),
                        const SizedBox(width: 12),
                        SizedBox(
                          width: 220,
                          child: BusyButton(
                            onPressed: () async {
                              final items = [
                                for (final e in _qty.entries)
                                  if ((int.tryParse(e.value.text) ?? 0) > 0)
                                    {'sku_id': e.key, 'qty': int.parse(e.value.text)},
                              ];
                              if (items.isEmpty) throw ApiException('NO_ITEMS', 'Enter how many pieces to send.');
                              await api('brand_create_shipment', {
                                'p_store': _store,
                                'p_items': items,
                                'p_expected': DateFormat('yyyy-MM-dd').format(_expected),
                              });
                              if (context.mounted) {
                                showNote(context, 'Shipment created. The store will scan it in on arrival.');
                              }
                              setState(() => _version++);
                            },
                            child: const Text('Create shipment'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          const SizedBox(height: 28),
          const SectionLabel('Your shipments'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'No shipments yet.',
            columns: const ['Store', 'Created', 'Expected', 'Pieces', 'Received', 'Damaged', 'Status'],
            rows: [
              for (final s in shipments)
                DataRow(
                  cells: [
                    DataCell(Text(s['store'] as String)),
                    DataCell(Text(dayAndTime(s['created_at']))),
                    DataCell(Text(s['expected_at'] as String? ?? '—')),
                    monoCell(context, '${s['pieces'] ?? 0}'),
                    monoCell(context, '${s['received'] ?? 0}'),
                    monoCell(context, '${s['damaged'] ?? 0}'),
                    DataCell(
                      StatusPill(humanize(s['status'] as String), color: _statusColor(context, s['status'] as String)),
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}

// Inventory, sales, payouts --------------------------------------------------

class _Inventory extends StatelessWidget {
  const _Inventory();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('brand_inventory')),
    builder: (context, rows, _) => PageFrame(
      title: 'Inventory',
      subtitle: 'Live stock in each Vestra store.',
      children: [
        TableCard(
          empty: 'No stock in Vestra stores yet.',
          columns: const ['Store', 'Product', 'Size', 'Colour', 'SKU', 'On shelf', 'Held for orders', 'Sold, 14 days'],
          rows: [
            for (final r in rows)
              DataRow(
                cells: [
                  DataCell(Text(r['store'] as String)),
                  DataCell(Text(r['title'] as String)),
                  DataCell(Text(r['size'] as String)),
                  DataCell(Text(r['colour'] as String)),
                  monoCell(context, r['sku_code'] as String),
                  monoCell(
                    context,
                    '${r['on_hand']}',
                    color: (r['on_hand'] as num) - (r['reserved'] as num) <= 2 ? context.colors.warn : null,
                  ),
                  monoCell(context, '${r['reserved']}'),
                  monoCell(context, '${r['sold_14d']}'),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

class _Sales extends StatelessWidget {
  const _Sales();

  @override
  Widget build(BuildContext context) => Live<Json>(
    load: () async => asJson(await api('brand_sales', {'p_days': 30})),
    builder: (context, s, _) => PageFrame(
      title: 'Sales',
      subtitle: 'Delivered orders in the last 30 days.',
      children: [
        const SectionLabel('Why customers return'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final r in asList(s['return_reasons']))
              StatusPill('${r['reason']} · ${r['count']}', color: context.colors.warn),
            if (asList(s['return_reasons']).isEmpty) Text('No returns.', style: context.text.bodySmall),
          ],
        ),
        const SizedBox(height: 20),
        const SectionLabel('Returns by product'),
        const SizedBox(height: 8),
        TableCard(
          empty: 'No deliveries yet.',
          columns: const ['Product', 'Sold', 'Returned', 'Return rate', 'Main reason', 'Sizes sent back'],
          rows: [
            for (final p in asList(s['by_product']))
              DataRow(
                cells: [
                  DataCell(Text(p['title'] as String)),
                  monoCell(context, '${p['sold']}'),
                  monoCell(context, '${p['returned']}'),
                  monoCell(
                    context,
                    '${p['return_rate'] ?? 0}%',
                    color: ((p['return_rate'] as num?) ?? 0) > 25 ? context.colors.warn : null,
                  ),
                  DataCell(Text(p['top_reason'] as String? ?? '—')),
                  DataCell(
                    Text(
                      asJson(p['sizes_returned']).entries.map((e) => '${e.key} × ${e.value}').join(', ').ifEmpty('—'),
                    ),
                  ),
                ],
              ),
          ],
        ),
        const SizedBox(height: 20),
        const SectionLabel('Delivered items'),
        const SizedBox(height: 8),
        TableCard(
          empty: 'No deliveries yet.',
          columns: const ['Order', 'Delivered', 'Product', 'Size', 'Kept', 'Returned', 'Price'],
          rows: [
            for (final l in asList(s['lines']))
              DataRow(
                cells: [
                  monoCell(context, l['order_no'] as String),
                  DataCell(Text(dayAndTime(l['delivered_at']))),
                  DataCell(Text(l['title'] as String)),
                  DataCell(Text('${l['size']} · ${l['colour']}')),
                  monoCell(context, '${(l['qty'] as num) - (l['returned_qty'] as num)}'),
                  monoCell(context, '${l['returned_qty']}'),
                  monoCell(context, rupees(l['unit_price'] as num)),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

class _Payouts extends StatelessWidget {
  const _Payouts();

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('brand_payouts')),
    builder: (context, rows, _) => PageFrame(
      title: 'Payouts',
      subtitle: 'Paid weekly to your registered bank account. Owners can open each statement and Vestra\'s commission invoice.',
      children: [
        TableCard(
          empty: 'Your first payout appears after your first full week of sales.',
          columns: const ['Week (open statement)', 'Sales', 'Commission', 'GST on commission', 'TCS', 'TDS', 'You receive', 'Status'],
          rows: [
            for (final p in rows)
              DataRow(
                cells: [
                  DataCell(
                    TextButton.icon(
                      style: TextButton.styleFrom(padding: EdgeInsets.zero, alignment: Alignment.centerLeft),
                      icon: const Icon(Icons.receipt_long_outlined, size: 18),
                      label: Text(_week(p)),
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (_) => PayoutStatement(payoutId: p['id'] as String),
                      ),
                    ),
                  ),
                  monoCell(context, rupees(p['gross_sales'] as num)),
                  monoCell(context, rupees(p['commission'] as num)),
                  monoCell(context, rupees(p['commission_gst'] as num)),
                  monoCell(context, rupees(p['tcs'] as num)),
                  monoCell(context, rupees(p['tds'] as num)),
                  monoCell(context, rupees(p['net'] as num)),
                  DataCell(
                    StatusPill(humanize(p['status'] as String), color: _statusColor(context, p['status'] as String)),
                  ),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

extension on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}

/// "6–12 Oct 2026", or "28 Sep – 4 Oct 2026" across months.
String _week(Json p) {
  final a = DateTime.parse(p['period_start'] as String);
  final b = DateTime.parse(p['period_end'] as String);
  return a.month == b.month && a.year == b.year
      ? '${a.day}–${DateFormat('d MMM yyyy').format(b)}'
      : '${DateFormat('d MMM').format(a)} – ${DateFormat('d MMM yyyy').format(b)}';
}

/// The flat-lay picture shoppers try on with AI. Separate from the product photos, and can change any time, even
/// on a live product: just the piece on a plain background, no model wearing it.
class _TryOnPicture extends StatelessWidget {
  const _TryOnPicture({required this.productId});
  final String productId;

  static const _categories = {'tops': 'Top', 'bottoms': 'Bottom', 'one-pieces': 'Full outfit (dress, jumpsuit)'};

  @override
  Widget build(BuildContext context) => Live<Json>(
        load: () async => asJson(await api('product_detail', {'p_product': productId})),
        builder: (context, p, reload) {
          final c = context.colors;
          final image = p['tryon_image'] as String?;
          final category = p['tryon_category'] as String? ?? 'tops';
          Future<void> save(String? img, String cat) async {
            await api('brand_set_tryon', {'p_product': productId, 'p_image': img ?? '', 'p_category': cat});
            await reload();
          }

          return Container(
            margin: const EdgeInsets.only(top: 16),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: c.accent.withValues(alpha: 0.06), borderRadius: BorderRadius.circular(14)),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  width: 96,
                  height: 120,
                  color: c.surface,
                  child: image == null
                      ? Icon(Icons.auto_awesome_outlined, color: c.muted)
                      : Image.network(imageUrl(image), fit: BoxFit.contain),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('AI try-on picture', style: context.text.titleSmall),
                  const SizedBox(height: 4),
                  Text('Shoppers see this piece on their own photo. Upload a flat-lay: just the piece, laid flat or on a '
                      'hanger, on a plain background. No model wearing it.', style: context.text.bodySmall),
                  const SizedBox(height: 10),
                  Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    DropdownButton<String>(
                      value: category,
                      items: [for (final e in _categories.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                      onChanged: image == null ? null : (v) => attempt(context, () => save(image, v!)),
                    ),
                    FilledButton.tonalIcon(
                      icon: const Icon(Icons.upload_rounded),
                      label: Text(image == null ? 'Upload flat-lay' : 'Replace'),
                      onPressed: () => attempt(context, () async {
                        final brands = asList(asJson(await api('me'))['brands']);
                        final path = await pickAndUploadImage(brands.isEmpty ? 'vestra' : brands.first['id'] as String);
                        if (path != null) await save(path, category);
                      }),
                    ),
                    if (image != null)
                      TextButton(onPressed: () => attempt(context, () => save(null, category)), child: const Text('Turn off')),
                  ]),
                ]),
              ),
            ]),
          );
        },
      );
}
