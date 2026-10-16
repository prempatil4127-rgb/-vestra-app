import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:vestra_core/vestra_core.dart';

import 'ui.dart';

// What customers see on the home screen: banners, coupons, sections and categories.

String _linkName(String? slug, List<Json> tree) {
  for (final s in tree) {
    if (s['slug'] == slug) return '${s['name']}';
    for (final k in asList(s['children'])) {
      if (k['slug'] == slug) return '${s['name']} · ${k['name']}';
    }
  }
  return 'nothing';
}

// Offers & coupons -------------------------------------------------------------

class OffersPage extends StatelessWidget {
  const OffersPage({super.key});

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>, List<Json>)>(
    load: () async => (asList(await api('ops_offers')), asList(await api('ops_coupons')), asList(await api('categories_tree'))),
    builder: (context, d, reload) {
      final (offers, coupons, tree) = d;
      Future<void> editOffer([Json? o]) async {
        final saved = await showDialog<bool>(
          context: context,
          builder: (_) => _OfferDialog(offer: o, coupons: coupons, tree: tree),
        );
        if (saved == true) await reload();
      }

      Future<void> editCoupon([Json? cp]) async {
        if (await showDialog<bool>(context: context, builder: (_) => _CouponDialog(coupon: cp)) == true) await reload();
      }

      Future<void> save(String fn, Json p) async {
        await attempt(context, () => api(fn, {'p': p}));
        await reload();
      }

      return PageFrame(
        title: 'Offers & coupons',
        subtitle: 'Banners on the customer home screen, and discount codes. Changes show straight away.',
        actions: [
          OutlinedButton.icon(onPressed: editCoupon, icon: const Icon(Icons.add_rounded), label: const Text('New coupon')),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(140, 44)),
            onPressed: editOffer,
            icon: const Icon(Icons.add_rounded),
            label: const Text('New banner'),
          ),
        ],
        children: [
          const SectionLabel('Home banners'),
          const SizedBox(height: 10),
          if (offers.isEmpty) Text('No banners yet.', style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
          Wrap(
            spacing: 16,
            runSpacing: 16,
            children: [
              for (final o in offers)
                SizedBox(
                  width: 360,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Opacity(opacity: o['is_active'] == true ? 1 : 0.4, child: BannerPreview(offer: o)),
                      Row(
                        children: [
                          Switch(
                            value: o['is_active'] == true,
                            onChanged: (on) => save('ops_save_offer', {...o, 'is_active': on}),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              [
                                if (o['link'] != null) 'Opens ${_linkName(o['link'] as String?, tree)}',
                                if (o['coupon_code'] != null) 'Applies ${o['coupon_code']}',
                                if (o['link'] == null && o['coupon_code'] == null) 'Not linked to anything',
                              ].join(' · '),
                              style: context.text.bodySmall,
                            ),
                          ),
                          TextButton(onPressed: () => editOffer(o), child: const Text('Edit')),
                        ],
                      ),
                    ],
                  ),
                ),
            ],
          ),
          const SizedBox(height: 28),
          const SectionLabel('Coupons'),
          const SizedBox(height: 10),
          TableCard(
            empty: 'No coupons yet.',
            columns: const ['Code', 'Offer', 'Min order', 'Used', 'Valid till', 'Customers see it', 'Active', ''],
            rows: [
              for (final cp in coupons)
                DataRow(
                  cells: [
                    monoCell(context, cp['code'] as String),
                    DataCell(
                      Text(
                        cp['title'] as String? ??
                            (cp['kind'] == 'flat' ? '${rupees(cp['value'] as num)} off' : '${cp['value']}% off'),
                      ),
                    ),
                    monoCell(context, rupees(cp['min_order'] as num)),
                    monoCell(context, '${cp['used']}${cp['uses_left'] == null ? '' : ' · ${cp['uses_left']} left'}'),
                    DataCell(Text(DateFormat('d MMM y').format(parseTime(cp['valid_to'])!))),
                    DataCell(
                      Switch(
                        value: cp['is_public'] == true,
                        onChanged: (on) => save('ops_save_coupon', {...cp, 'is_public': on}),
                      ),
                    ),
                    DataCell(
                      Switch(
                        value: cp['is_active'] == true,
                        onChanged: (on) => save('ops_save_coupon', {...cp, 'is_active': on}),
                      ),
                    ),
                    DataCell(TextButton(onPressed: () => editCoupon(cp), child: const Text('Edit'))),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}

/// The banner as the customer app draws it.
class BannerPreview extends StatelessWidget {
  const BannerPreview({super.key, required this.offer});
  final Json offer;

  @override
  Widget build(BuildContext context) {
    final o = offer;
    final colour = hexColor(o['colour'] as String?, context.colors.accent);
    final image = o['image'] as String?;
    final radius = BorderRadius.circular(20);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [BoxShadow(color: colour.withValues(alpha: 0.45), blurRadius: 20, spreadRadius: -6, offset: const Offset(0, 10))],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: SizedBox(
          height: 160,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: colour),
              if (image != null)
                Image.network(
                  imageUrl(image),
                  fit: BoxFit.cover,
                  alignment: Alignment.centerRight,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [colour, colour.withValues(alpha: 0.85), colour.withValues(alpha: 0)],
                    stops: const [0, 0.45, 0.85],
                  ),
                ),
              ),
              // A soft sheen across the top-left corner.
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment(0.2, 0.5),
                    colors: [Color(0x38FFFFFF), Color(0x00FFFFFF)],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 110, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      (o['title'] as String?)?.isNotEmpty == true ? o['title'] as String : 'Banner title',
                      maxLines: 2,
                      style: context.text.titleLarge?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        height: 1.1,
                        shadows: [Shadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 8)],
                      ),
                    ),
                    if ((o['subtitle'] as String?)?.isNotEmpty == true)
                      Text(
                        o['subtitle'] as String,
                        maxLines: 2,
                        style: context.text.bodySmall?.copyWith(color: Colors.white.withValues(alpha: 0.92)),
                      ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(99),
                        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.15), blurRadius: 8, offset: const Offset(0, 3))],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            o['coupon_code'] != null ? 'Use ${o['coupon_code']}' : 'Shop now',
                            style: context.text.labelMedium?.copyWith(color: colour, fontWeight: FontWeight.w800),
                          ),
                          const SizedBox(width: 2),
                          Icon(Icons.arrow_forward_rounded, size: 15, color: colour),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

const _bannerColours = ['#D6246E', '#24152B', '#B86E00', '#1F7A5C', '#2E5AAC', '#9C3D6B', '#C62828', '#5B6340'];

class _OfferDialog extends StatefulWidget {
  const _OfferDialog({this.offer, required this.coupons, required this.tree});
  final Json? offer;
  final List<Json> coupons;
  final List<Json> tree;

  @override
  State<_OfferDialog> createState() => _OfferDialogState();
}

class _OfferDialogState extends State<_OfferDialog> {
  late final Json o = widget.offer ?? {};
  late final _title = TextEditingController(text: o['title'] as String?);
  late final _subtitle = TextEditingController(text: o['subtitle'] as String?);
  late final _sort = TextEditingController(text: '${o['sort'] ?? 0}');
  late String _colour = o['colour'] as String? ?? _bannerColours.first;
  late String? _image = o['image'] as String?;
  late String? _link = o['link'] as String?;
  late String? _coupon = o['coupon_code'] as String?;
  late bool _active = o['is_active'] as bool? ?? true;

  @override
  void dispose() {
    for (final c in [_title, _subtitle, _sort]) {
      c.dispose();
    }
    super.dispose();
  }

  Json get _value => {
    'id': o['id'],
    'title': _title.text.trim(),
    'subtitle': _subtitle.text.trim(),
    'colour': _colour,
    'image': _image,
    'link': _link,
    'coupon_code': _coupon,
    'sort': int.tryParse(_sort.text) ?? 0,
    'is_active': _active,
  };

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.offer == null ? 'New banner' : 'Edit banner'),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BannerPreview(offer: _value),
            const SizedBox(height: 16),
            TextField(
              controller: _title,
              maxLength: 60,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: 'Title, e.g. The festive edit'),
            ),
            TextField(
              controller: _subtitle,
              maxLength: 120,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: 'Line under it (optional)'),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final hex in _bannerColours)
                  InkResponse(
                    onTap: () => setState(() => _colour = hex),
                    child: CircleAvatar(
                      radius: 15,
                      backgroundColor: hex == _colour ? context.colors.ink : Colors.transparent,
                      child: CircleAvatar(radius: 12, backgroundColor: hexColor(hex)),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            ImageField(value: _image, onChanged: (v) => setState(() => _image = v), hint: 'Wide photo, about 1200 × 640'),
            const SizedBox(height: 14),
            DropdownButtonFormField<String?>(
              initialValue: _link,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Tapping it opens'),
              items: [
                const DropdownMenuItem(value: null, child: Text('Nothing (coupon only)')),
                for (final s in widget.tree) ...[
                  DropdownMenuItem(value: s['slug'] as String, child: Text('${s['name']} (whole section)')),
                  for (final k in asList(s['children']))
                    DropdownMenuItem(value: k['slug'] as String, child: Text('${s['name']} · ${k['name']}')),
                ],
              ],
              onChanged: (v) => setState(() => _link = v),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String?>(
              initialValue: _coupon,
              decoration: const InputDecoration(labelText: 'Coupon it applies'),
              items: [
                const DropdownMenuItem(value: null, child: Text('No coupon')),
                for (final cp in widget.coupons)
                  DropdownMenuItem(value: cp['code'] as String, child: Text(cp['code'] as String)),
              ],
              onChanged: (v) => setState(() => _coupon = v),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _sort,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'Position (lower shows first)'),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _active,
              onChanged: (v) => setState(() => _active = v),
              title: const Text('Show on the home screen'),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size(90, 44)),
        onPressed: () async {
          final ok = await attempt(context, () => api('ops_save_offer', {'p': _value}));
          if (ok != null && context.mounted) Navigator.pop(context, true);
        },
        child: const Text('Save'),
      ),
    ],
  );
}

class _CouponDialog extends StatefulWidget {
  const _CouponDialog({this.coupon});
  final Json? coupon;

  @override
  State<_CouponDialog> createState() => _CouponDialogState();
}

class _CouponDialogState extends State<_CouponDialog> {
  late final Json cp = widget.coupon ?? {};
  late final _code = TextEditingController(text: cp['code'] as String?);
  late final _title = TextEditingController(text: cp['title'] as String?);
  late String _kind = cp['kind'] as String? ?? 'flat';
  late final _value = TextEditingController(
    text: cp['value'] == null ? '' : (_kind == 'flat' ? '${(cp['value'] as num) / 100}' : '${cp['value']}'),
  );
  late final _min = TextEditingController(text: cp['min_order'] == null ? '' : '${(cp['min_order'] as num) / 100}');
  late final _max = TextEditingController(text: cp['max_discount'] == null ? '' : '${(cp['max_discount'] as num) / 100}');
  late final _uses = TextEditingController(text: cp['uses_left'] == null ? '' : '${cp['uses_left']}');
  late final _perUser = TextEditingController(text: '${cp['per_user_limit'] ?? 1}');
  late DateTime _validTo = parseTime(cp['valid_to']) ?? DateTime.now().add(const Duration(days: 30));
  late bool _public = cp['is_public'] as bool? ?? true;
  late bool _active = cp['is_active'] as bool? ?? true;

  @override
  void dispose() {
    for (final c in [_code, _title, _value, _min, _max, _uses, _perUser]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final value = _kind == 'flat' ? paiseFrom(_value.text) : int.tryParse(_value.text.trim());
    if (value == null) throw ApiException('FORM', _kind == 'flat' ? 'Enter the discount in rupees.' : 'Enter the discount in %.');
    await api('ops_save_coupon', {
      'p': {
        'code': _code.text.trim().toUpperCase(),
        'title': _title.text.trim(),
        'kind': _kind,
        'value': value,
        'min_order': paiseFrom(_min.text) ?? 0,
        'max_discount': _kind == 'percent' ? paiseFrom(_max.text) : null,
        'uses_left': int.tryParse(_uses.text.trim()),
        'per_user_limit': int.tryParse(_perUser.text.trim()) ?? 1,
        'valid_to': DateTime(_validTo.year, _validTo.month, _validTo.day, 23, 59).toUtc().toIso8601String(),
        'is_public': _public,
        'is_active': _active,
      },
    });
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    Widget field(TextEditingController c, String label, {String? hint}) => Expanded(
      child: TextField(
        controller: c,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(labelText: label, hintText: hint),
      ),
    );
    return AlertDialog(
      title: Text(widget.coupon == null ? 'New coupon' : 'Edit ${cp['code']}'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _code,
                enabled: widget.coupon == null,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(labelText: 'Code, e.g. DIWALI15'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _title,
                maxLength: 80,
                decoration: const InputDecoration(labelText: 'What customers read, e.g. 15% off home decor'),
              ),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'flat', label: Text('Flat ₹ off')),
                  ButtonSegment(value: 'percent', label: Text('% off')),
                ],
                selected: {_kind},
                onSelectionChanged: (s) => setState(() => _kind = s.first),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  field(_value, _kind == 'flat' ? 'Discount (₹)' : 'Discount (%)'),
                  const SizedBox(width: 12),
                  field(_min, 'Minimum order (₹)', hint: '0'),
                  if (_kind == 'percent') ...[const SizedBox(width: 12), field(_max, 'Max discount (₹)')],
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  field(_uses, 'Total uses', hint: 'Unlimited'),
                  const SizedBox(width: 12),
                  field(_perUser, 'Uses per customer'),
                ],
              ),
              const SizedBox(height: 12),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Valid till'),
                subtitle: Text(DateFormat('EEE, d MMM y').format(_validTo)),
                trailing: const Icon(Icons.calendar_month_outlined),
                onTap: () async {
                  final d = await showDatePicker(
                    context: context,
                    initialDate: _validTo,
                    firstDate: DateTime.now(),
                    lastDate: DateTime.now().add(const Duration(days: 730)),
                  );
                  if (d != null) setState(() => _validTo = d);
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _public,
                onChanged: (v) => setState(() => _public = v),
                title: const Text('List it for customers'),
                subtitle: const Text('Off: it still works when typed, e.g. for influencer codes'),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _active,
                onChanged: (v) => setState(() => _active = v),
                title: const Text('Active'),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        SizedBox(width: 110, child: BusyButton(onPressed: _save, child: const Text('Save'))),
      ],
    );
  }
}

// Categories --------------------------------------------------------------------

class CategoriesPage extends StatelessWidget {
  const CategoriesPage({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('categories_tree')),
    builder: (context, tree, reload) {
      final c = context.colors;
      Future<void> edit({Json? category, String? parent}) async {
        final saved = await showDialog<bool>(
          context: context,
          builder: (_) => _CategoryDialog(category: category, parentSlug: parent),
        );
        if (saved == true) await reload();
      }

      Widget thumb(Json k, double w, double h) => ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          width: w,
          height: h,
          color: c.tint,
          child: k['image'] == null
              ? Icon(Icons.image_outlined, color: c.muted)
              : Image.network(imageUrl(k['image'] as String), fit: BoxFit.cover),
        ),
      );

      return PageFrame(
        title: 'Categories',
        subtitle: 'Sections and categories customers browse. Without its own picture, a category shows its newest product photo.',
        actions: [
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(140, 44)),
            onPressed: edit,
            icon: const Icon(Icons.add_rounded),
            label: const Text('New section'),
          ),
        ],
        children: [
          for (final s in tree)
            Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      thumb(s, 56, 56),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(s['name'] as String, style: context.text.titleLarge),
                            Text(s['slug'] as String, style: mono(context, size: 12, color: c.muted)),
                          ],
                        ),
                      ),
                      TextButton(onPressed: () => edit(category: s), child: const Text('Edit')),
                      const SizedBox(width: 6),
                      OutlinedButton.icon(
                        onPressed: () => edit(parent: s['slug'] as String),
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('Category'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 12,
                    runSpacing: 12,
                    children: [
                      for (final k in asList(s['children']))
                        InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => edit(category: k),
                          child: Container(
                            width: 140,
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              border: Border.all(color: c.line),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                thumb(k, 124, 96),
                                const SizedBox(height: 6),
                                Text(k['name'] as String, style: context.text.titleSmall),
                                Text(k['own_image'] == null ? 'Product photo' : 'Own picture', style: context.text.bodySmall),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      );
    },
  );
}

class _CategoryDialog extends StatefulWidget {
  const _CategoryDialog({this.category, this.parentSlug});
  final Json? category;
  final String? parentSlug;

  @override
  State<_CategoryDialog> createState() => _CategoryDialogState();
}

class _CategoryDialogState extends State<_CategoryDialog> {
  late final Json k = widget.category ?? {};
  late final _name = TextEditingController(text: k['name'] as String?);
  late final _sort = TextEditingController(text: k['sort'] == null ? '' : '${k['sort']}');
  late String? _image = k['own_image'] as String?;

  @override
  void dispose() {
    _name.dispose();
    _sort.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      widget.category != null
          ? 'Edit ${k['name']}'
          : widget.parentSlug == null
          ? 'New section'
          : 'New category',
    ),
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            decoration: InputDecoration(labelText: widget.parentSlug == null ? 'Name, e.g. Kids' : 'Name, e.g. Wall art'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _sort,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Position (lower shows first)'),
          ),
          const SizedBox(height: 14),
          ImageField(value: _image, onChanged: (v) => setState(() => _image = v), hint: 'Square photo'),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size(90, 44)),
        onPressed: () async {
          final ok = await attempt(
            context,
            () => api('ops_save_category', {
              'p': {
                'id': k['id'],
                'name': _name.text,
                'parent_slug': widget.parentSlug,
                'image': _image,
                'sort': int.tryParse(_sort.text.trim()),
              },
            }),
          );
          if (ok != null && context.mounted) Navigator.pop(context, true);
        },
        child: const Text('Save'),
      ),
    ],
  );
}
