import 'dart:convert';
import 'dart:js_interop';

import 'package:csv/csv.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:web/web.dart' as web;

import 'ui.dart';

/// Documents a brand uploads before Vestra approves it: label, what it should show, icon.
/// Keys match brand_documents.doc_type.
const brandDocs = <String, (String, String, IconData)>{
  'gst_certificate': ('GST certificate', 'Form GST REG-06, all pages, with your GSTIN readable.', Icons.receipt_long_outlined),
  'pan_card': ('PAN card', 'The business PAN, or the owner\'s PAN for a sole proprietor.', Icons.credit_card_rounded),
  'cancelled_cheque': ('Cancelled cheque', 'Business account in the registered name. Your payouts go here.', Icons.account_balance_outlined),
  'brand_authorisation': ('Brand authorisation', 'Trademark certificate, or a letter from the brand owner allowing you to sell.', Icons.verified_outlined),
  'signed_agreement': ('Signed agreement', 'Every page of the Vestra seller agreement, signed and stamped.', Icons.draw_outlined),
};

Color _docColor(BuildContext context, String? s) => switch (s) {
  'approved' => context.colors.ok,
  'rejected' => context.colors.danger,
  'pending' => context.colors.warn,
  _ => context.colors.muted,
};

// Sign-up ---------------------------------------------------------------------------

/// Shown to a number that isn't on any Vestra team yet: apply to sell on Vestra.
class BrandSignUp extends StatefulWidget {
  const BrandSignUp({super.key, required this.me, required this.onDone});
  final Json me;
  final VoidCallback onDone;

  @override
  State<BrandSignUp> createState() => _BrandSignUpState();
}

class _BrandSignUpState extends State<BrandSignUp> {
  late final _f = {
    for (final k in ['full_name', 'name', 'legal_name', 'gstin', 'pan', 'email', 'address', 'city'])
      k: TextEditingController(text: k == 'full_name' ? widget.me['full_name'] as String? ?? '' : (k == 'city' ? 'Pune' : '')),
  };

  @override
  void dispose() {
    for (final c in _f.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget field(String key, String label, {String? hint, int lines = 1, TextCapitalization caps = TextCapitalization.words}) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: TextField(
            controller: _f[key],
            minLines: lines,
            maxLines: lines,
            textCapitalization: caps,
            decoration: InputDecoration(labelText: label, hintText: hint),
          ),
        );
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(28),
            children: [
              const Wordmark(size: 28, suffix: 'for brands'),
              const SizedBox(height: 20),
              Text('Sell on Vestra', style: context.text.headlineMedium),
              Text(
                'Your products in Vestra dark stores across Pune, delivered in under an hour. '
                'Tell us about your business; next you\'ll upload five documents and Vestra checks them.',
                style: context.text.bodyMedium?.copyWith(color: c.muted),
              ),
              const SizedBox(height: 20),
              field('full_name', 'Your name'),
              field('name', 'Brand name', hint: 'As shoppers will see it'),
              field('legal_name', 'Registered business name', hint: 'As on your GST certificate'),
              Row(
                children: [
                  Expanded(child: field('gstin', 'GSTIN', hint: '27ABCDE1234F1Z5', caps: TextCapitalization.characters)),
                  const SizedBox(width: 12),
                  Expanded(child: field('pan', 'PAN', hint: 'ABCDE1234F', caps: TextCapitalization.characters)),
                ],
              ),
              field('email', 'Email for invoices', caps: TextCapitalization.none),
              field('address', 'Business address', lines: 2, caps: TextCapitalization.sentences),
              field('city', 'City'),
              const SizedBox(height: 8),
              Text(
                'This number becomes your brand login. Use a separate number if you also shop on Vestra.',
                style: context.text.bodySmall,
              ),
              const SizedBox(height: 16),
              BusyButton(
                onPressed: () async {
                  await api('brand_apply', {
                    'p': {for (final e in _f.entries) e.key: e.value.text},
                  });
                  widget.onDone();
                },
                child: const Text('Apply'),
              ),
              const SizedBox(height: 8),
              TextButton(onPressed: signOut, child: const Text('Sign out')),
            ],
          ),
        ),
      ),
    );
  }
}

// Business details and documents ------------------------------------------------------

class BrandBusiness extends StatefulWidget {
  const BrandBusiness({super.key});

  @override
  State<BrandBusiness> createState() => _BrandBusinessState();
}

class _BrandBusinessState extends State<BrandBusiness> {
  final _f = <String, TextEditingController>{};

  @override
  void dispose() {
    for (final c in _f.values) {
      c.dispose();
    }
    super.dispose();
  }

  TextEditingController _c(String key, Json p) => _f.putIfAbsent(key, () => TextEditingController(text: p[key] as String? ?? ''));

  @override
  Widget build(BuildContext context) => Live<Json>(
    load: () async => asJson(await api('brand_profile')),
    builder: (context, p, reload) {
      final c = context.colors;
      final owner = p['is_owner'] == true;
      final locked = p['status'] != 'pending';
      final docs = asJson(p['documents']);
      Widget field(String key, String label, {bool lock = false, String? hint, int? width}) => SizedBox(
        width: (width ?? 300).toDouble(),
        child: TextField(
          controller: _c(key, p),
          enabled: owner && !(lock && locked && (p[key] as String?)?.isNotEmpty == true),
          decoration: InputDecoration(labelText: label, hintText: hint),
        ),
      );

      Future<void> upload(String type) async {
        final file = (await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['jpg', 'jpeg', 'png', 'webp'])).firstOrNull;
        if (file == null) return;
        final bytes = await file.readAsBytes();
        if (bytes.length > 5 * 1024 * 1024) throw ApiException('TOO_BIG', 'That file is over 5 MB. Use a smaller photo or scan.');
        final path = await uploadPrivate('kyc', bytes, file.name.split('.').last);
        await api('brand_save_document', {'p_type': type, 'p_path': path});
        await reload();
      }

      return PageFrame(
        title: 'Business details',
        subtitle: switch (p['status']) {
          'pending' => 'Vestra checks these before your brand goes live. ${p['docs_done']} of ${brandDocs.length} documents uploaded.',
          'suspended' => 'Your brand is paused. Write to Vestra to find out why.',
          _ => 'Approved${p['approved_at'] == null ? '' : ' on ${DateFormat('d MMM yyyy').format(DateTime.parse(p['approved_at'] as String).toLocal())}'}. '
              'Registration details are locked; bank and contact details can change.',
        },
        children: [
          if (!owner)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: StatusPill('Only the brand owner can change these', color: c.muted),
            ),
          const SectionLabel('Registration'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              field('name', 'Brand name', lock: true),
              field('legal_name', 'Registered business name', lock: true),
              field('gstin', 'GSTIN', lock: true, width: 200),
              field('pan', 'PAN', lock: true, width: 160),
            ],
          ),
          const SizedBox(height: 20),
          const SectionLabel('Contact and bank'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              field('email', 'Email for invoices'),
              field('address', 'Business address', width: 400),
              field('city', 'City', width: 160),
              field('bank_account_name', 'Account holder name'),
              field('bank_ifsc', 'IFSC', hint: 'HDFC0001234', width: 160),
              field('bank_account_last4', 'Account no., last 4 digits', width: 200),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Vestra reads the full account number from your cancelled cheque. We never store it in full.',
            style: context.text.bodySmall,
          ),
          if (owner) ...[
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: 200,
                child: BusyButton(
                  onPressed: () async {
                    await api('brand_update_profile', {
                      'p': {for (final e in _f.entries) e.key: e.value.text},
                    });
                    if (context.mounted) showNote(context, 'Saved.');
                    await reload();
                  },
                  child: const Text('Save details'),
                ),
              ),
            ),
          ],
          const SizedBox(height: 28),
          const SectionLabel('Documents'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 14,
            runSpacing: 14,
            children: [
              for (final MapEntry(key: type, value: (label, hint, icon)) in brandDocs.entries)
                _DocCard(
                  label: label,
                  hint: hint,
                  icon: icon,
                  doc: docs[type] == null ? null : asJson(docs[type]),
                  // The uploader's folder holds the file; other owners see the status only.
                  canView: docs[type] != null,
                  action: owner && docs[type]?['status'] != 'approved'
                      ? BusyButton(
                          outlined: true,
                          onPressed: () => upload(type),
                          child: Text(docs[type] == null ? 'Upload' : 'Upload again'),
                        )
                      : null,
                ),
            ],
          ),
          const SizedBox(height: 10),
          Text('Photos or scans as JPG, PNG or WebP, up to 5 MB each.', style: context.text.bodySmall),
        ],
      );
    },
  );
}

class _DocCard extends StatelessWidget {
  const _DocCard({required this.label, required this.hint, required this.icon, this.doc, this.action, this.canView = true, this.review});
  final String label;
  final String hint;
  final IconData icon;
  final Json? doc;
  final Widget? action;
  final bool canView;
  final Widget? review;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final d = doc;
    final status = d?['status'] as String?;
    return Container(
      width: 260,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: status == 'rejected' ? c.danger : c.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              height: 140,
              width: double.infinity,
              child: d == null || !canView
                  ? ColoredBox(color: c.tint, child: Icon(icon, color: c.muted, size: 36))
                  : InkWell(
                      onTap: () => showPhoto(context, PrivateImage(bucket: 'kyc', path: d['file_path'] as String, fit: BoxFit.contain)),
                      child: PrivateImage(bucket: 'kyc', path: d['file_path'] as String),
                    ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: Text(label, style: context.text.titleSmall)),
              if (status != null) StatusPill(humanize(status == 'pending' ? 'in_review' : status), color: _docColor(context, status)),
            ],
          ),
          Text(
            d == null
                ? hint
                : status == 'rejected'
                ? 'Sent back: ${d['note']}'
                : 'Uploaded ${dayAndTime(d['uploaded_at'])}',
            style: context.text.bodySmall?.copyWith(color: status == 'rejected' ? c.danger : null),
          ),
          if (action != null) ...[const SizedBox(height: 8), action!],
          ?review,
        ],
      ),
    );
  }
}

/// Vestra ops: one brand's details and documents, each with Approve / Send back, and the brand decision.
class BrandReview extends StatelessWidget {
  const BrandReview({super.key, required this.brandId});
  final String brandId;

  @override
  Widget build(BuildContext context) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 900, maxHeight: 780),
      child: Live<Json>(
        load: () async => asJson(await api('ops_brand_profile', {'p_brand': brandId})),
        wrap: (w) => SizedBox(height: 240, child: w),
        builder: (context, b, reload) {
          final c = context.colors;
          final docs = asJson(b['documents']);
          final approvedDocs = docs.values.where((d) => d['status'] == 'approved').length;
          Future<void> review(Json doc, String to) async {
            String? note;
            if (to == 'rejected') {
              note = await askText(context, 'What should the brand fix?', hint: 'e.g. The account number is cut off');
              if (note == null || note.trim().isEmpty) return;
            }
            if (!context.mounted) return;
            await attempt(context, () => api('ops_review_brand_doc', {'p_doc': doc['id'], 'p_status': to, 'p_note': note}));
            await reload();
          }

          String v(String k) => (b[k] as String?)?.isNotEmpty == true ? b[k] as String : '—';
          return ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(24),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(b['name'] as String, style: context.text.headlineSmall),
                        Text('${v('legal_name')} · GSTIN ${v('gstin')} · PAN ${v('pan')}', style: context.text.bodySmall),
                        Text(
                          '${v('email')} · ${v('address')}, ${v('city')} · '
                          '${b['bank_ifsc'] == null ? 'No bank details yet' : 'Bank ${v('bank_account_name')}, ${v('bank_ifsc')}, ••••${v('bank_account_last4')}'}',
                          style: context.text.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  StatusPill(humanize(b['status'] as String), color: _docColor(context, b['status'] == 'approved' ? 'approved' : 'pending')),
                  IconButton(tooltip: 'Close', icon: const Icon(Icons.close_rounded), onPressed: () => Navigator.pop(context)),
                ],
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 14,
                runSpacing: 14,
                children: [
                  for (final MapEntry(key: type, value: (label, _, icon)) in brandDocs.entries)
                    _DocCard(
                      label: label,
                      hint: 'Not uploaded yet',
                      icon: icon,
                      doc: docs[type] == null ? null : asJson(docs[type]),
                      review: docs[type]?['status'] == 'pending'
                          ? Row(
                              children: [
                                TextButton(onPressed: () => review(asJson(docs[type]), 'approved'), child: const Text('Looks good')),
                                TextButton(
                                  style: TextButton.styleFrom(foregroundColor: c.danger),
                                  onPressed: () => review(asJson(docs[type]), 'rejected'),
                                  child: const Text('Send back'),
                                ),
                              ],
                            )
                          : null,
                    ),
                ],
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Check the GSTIN on the certificate matches, the cheque is in the registered name, and the agreement is signed on every page.',
                      style: context.text.bodySmall,
                    ),
                  ),
                  if (b['status'] != 'approved')
                    FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size(150, 44)),
                      onPressed: approvedDocs == brandDocs.length
                          ? () async {
                              await attempt(context, () => api('ops_set_brand', {'p_brand': brandId, 'p_status': 'approved'}));
                              await reload();
                            }
                          : null,
                      child: const Text('Approve brand'),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    ),
  );
}

// Team ------------------------------------------------------------------------------

class BrandTeam extends StatelessWidget {
  const BrandTeam({super.key});

  @override
  Widget build(BuildContext context) => Live<(Json, Json)>(
    load: () async => (asJson(await api('brand_team')), asJson(await api('brand_profile'))),
    builder: (context, data, reload) {
      final (t, p) = data;
      final owner = p['is_owner'] == true;
      Future<void> remove(String phone, String who) async {
        if (!await confirm(context, 'Remove $who?', 'They won\'t be able to sign in to your brand portal any more.', yes: 'Remove')) {
          return;
        }
        if (!context.mounted) return;
        await attempt(context, () => api('brand_remove_member', {'p_phone': phone}));
        await reload();
      }

      return PageFrame(
        title: 'Team',
        subtitle: 'Owners manage the team, business details and payouts. Staff manage products and stock.',
        actions: [
          if (owner)
            FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size(140, 44)),
              icon: const Icon(Icons.person_add_alt_rounded),
              label: const Text('Add person'),
              onPressed: () async {
                if (await showDialog<bool>(context: context, builder: (_) => const _InviteDialog()) == true) await reload();
              },
            ),
        ],
        children: [
          TableCard(
            columns: const ['Name', 'Mobile', 'Role', 'Since', ''],
            rows: [
              for (final m in asList(t['members']))
                DataRow(
                  cells: [
                    DataCell(Text('${m['name'] ?? 'No name'}${m['is_me'] == true ? ' (you)' : ''}')),
                    monoCell(context, '+${m['phone']}'),
                    DataCell(StatusPill(humanize(m['role'] as String), color: m['role'] == 'owner' ? context.colors.accent : null)),
                    DataCell(Text(DateFormat('d MMM yyyy').format(DateTime.parse(m['since'] as String).toLocal()))),
                    DataCell(
                      owner && m['is_me'] != true
                          ? TextButton(onPressed: () => remove(m['phone'] as String, m['name'] as String? ?? 'this person'), child: const Text('Remove'))
                          : const SizedBox(),
                    ),
                  ],
                ),
              for (final i in asList(t['invited']))
                DataRow(
                  cells: [
                    DataCell(Text('${i['name'] ?? ''}')),
                    monoCell(context, '+${i['phone']}'),
                    DataCell(StatusPill('Invited · ${humanize(i['role'] as String).toLowerCase()}', color: context.colors.warn)),
                    const DataCell(Text('Hasn\'t signed in yet')),
                    DataCell(
                      owner
                          ? TextButton(onPressed: () => remove(i['phone'] as String, i['name'] as String? ?? 'this invite'), child: const Text('Cancel invite'))
                          : const SizedBox(),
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

class _InviteDialog extends StatefulWidget {
  const _InviteDialog();

  @override
  State<_InviteDialog> createState() => _InviteDialogState();
}

class _InviteDialogState extends State<_InviteDialog> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  String _role = 'staff';

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Add a person'),
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(controller: _name, autofocus: true, decoration: const InputDecoration(labelText: 'Name')),
          const SizedBox(height: 12),
          TextField(
            controller: _phone,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(labelText: 'Mobile number', prefixText: '+91 '),
          ),
          const SizedBox(height: 16),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'staff', label: Text('Staff')),
              ButtonSegment(value: 'owner', label: Text('Owner')),
            ],
            selected: {_role},
            onSelectionChanged: (s) => setState(() => _role = s.first),
          ),
          const SizedBox(height: 8),
          Text('They sign in to Vestra Console with this number and a code sent by SMS.', style: context.text.bodySmall),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      SizedBox(
        width: 120,
        child: BusyButton(
          onPressed: () async {
            await api('brand_invite', {'p_phone': _phone.text, 'p_name': _name.text, 'p_role': _role});
            if (context.mounted) Navigator.pop(context, true);
          },
          child: const Text('Add'),
        ),
      ),
    ],
  );
}

// Payout statement ---------------------------------------------------------------------

/// One payout: Vestra's commission invoice, the deductions, and every kept item in the period.
class PayoutStatement extends StatelessWidget {
  const PayoutStatement({super.key, required this.payoutId});
  final String payoutId;

  @override
  Widget build(BuildContext context) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 960, maxHeight: 820),
      child: Live<Json>(
        load: () async => asJson(await api('brand_payout_statement', {'p_payout': payoutId})),
        wrap: (w) => SizedBox(height: 240, child: w),
        builder: (context, s, _) {
          final x = asJson(s['payout']);
          final b = asJson(s['brand']);
          final gst = asJson(s['gst']);
          final lines = asList(s['lines']);
          Widget row(String label, num paise, {bool minus = false, bool bold = false}) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              children: [
                Expanded(child: Text(label, style: bold ? context.text.titleSmall : context.text.bodyMedium)),
                Text('${minus ? '− ' : ''}${rupees(paise)}', style: mono(context, weight: bold ? FontWeight.w700 : FontWeight.w500)),
              ],
            ),
          );
          return ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(24),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Payout ${_period(x)}', style: context.text.headlineSmall),
                        Text(
                          '${b['legal_name'] ?? b['name']} · GSTIN ${b['gstin'] ?? 'not added'} · '
                          'Commission invoice ${x['invoice_no'] ?? 'issued when Vestra approves this payout'}',
                          style: context.text.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.print_outlined),
                    label: const Text('Invoice'),
                    onPressed: () => _openInvoice(s),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.download_rounded),
                    label: const Text('CSV'),
                    onPressed: () => _downloadCsv(s),
                  ),
                  IconButton(tooltip: 'Close', icon: const Icon(Icons.close_rounded), onPressed: () => Navigator.pop(context)),
                ],
              ),
              const SizedBox(height: 18),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
                child: Column(
                  children: [
                    row('Sales (kept items)', x['gross_sales'] as num),
                    row('Vestra commission, ${s['commission_pct']}%', x['commission'] as num, minus: true),
                    if (gst.containsKey('igst')) row('IGST on commission, 18%', gst['igst'] as num, minus: true),
                    if (gst.containsKey('cgst')) ...[
                      row('CGST on commission, 9%', gst['cgst'] as num, minus: true),
                      row('SGST on commission, 9%', gst['sgst'] as num, minus: true),
                    ],
                    row('TCS under GST (section 52)', x['tcs'] as num, minus: true),
                    row('TDS (section 194-O)', x['tds'] as num, minus: true),
                    const Divider(height: 18),
                    row('You receive', x['net'] as num, bold: true),
                    if (x['bank_ref'] != null) ...[
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Text(
                          'Sent to ${b['bank_ifsc'] ?? ''} ••••${b['bank_account_last4'] ?? ''} · UTR ${x['bank_ref']}',
                          style: context.text.bodySmall,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Text(
                'TCS and TDS are deposited against your GSTIN and PAN; claim them in your GST and income tax returns. '
                'The GST on commission is input tax credit for you.',
                style: context.text.bodySmall,
              ),
              const SizedBox(height: 20),
              SectionLabel('Kept items · ${lines.length}'),
              const SizedBox(height: 8),
              TableCard(
                empty: 'No kept items in this period.',
                columns: const ['Order', 'Delivered', 'Product', 'Kept', 'Price', 'Amount'],
                rows: [
                  for (final l in lines)
                    DataRow(
                      cells: [
                        monoCell(context, l['order_no'] as String),
                        DataCell(Text(l['delivered_on'] as String)),
                        DataCell(Text('${l['title']} · ${l['size']} · ${l['colour']}\n${l['sku_code']}', style: context.text.bodySmall)),
                        monoCell(context, '${l['kept']}'),
                        monoCell(context, rupees(l['unit_price'] as num)),
                        monoCell(context, rupees(l['amount'] as num)),
                      ],
                    ),
                ],
              ),
            ],
          );
        },
      ),
    ),
  );
}

String _period(Json x) {
  final f = DateFormat('d MMM yyyy');
  return '${f.format(DateTime.parse(x['period_start'] as String))} to ${f.format(DateTime.parse(x['period_end'] as String))}';
}

String _r(num paise) => (paise / 100).toStringAsFixed(2);

void _downloadCsv(Json s) {
  final x = asJson(s['payout']);
  final rows = [
    ['Order', 'Delivered on', 'Product', 'Size', 'Colour', 'SKU', 'Kept', 'Unit price (Rs)', 'Amount (Rs)'],
    for (final l in asList(s['lines']))
      [l['order_no'], l['delivered_on'], l['title'], l['size'], l['colour'], l['sku_code'], l['kept'], _r(l['unit_price'] as num), _r(l['amount'] as num)],
    [],
    ['Sales', _r(x['gross_sales'] as num)],
    ['Commission', _r(x['commission'] as num)],
    ['GST on commission', _r(x['commission_gst'] as num)],
    ['TCS', _r(x['tcs'] as num)],
    ['TDS', _r(x['tds'] as num)],
    ['Net payout', _r(x['net'] as num)],
  ];
  _save('vestra-payout-${x['period_start']}-to-${x['period_end']}.csv', Csv().encode(rows), 'text/csv');
}

/// Opens Vestra's commission tax invoice as a printable page (Print → Save as PDF in the browser).
void _openInvoice(Json s) {
  final x = asJson(s['payout']);
  final b = asJson(s['brand']);
  final gst = asJson(s['gst']);
  const esc = HtmlEscape();
  String e(Object? v) => esc.convert('${v ?? ''}');
  final taxRows = gst.containsKey('igst')
      ? '<tr><td>IGST @ 18%</td><td class=n>${_r(gst['igst'] as num)}</td></tr>'
      : '<tr><td>CGST @ 9%</td><td class=n>${_r(gst['cgst'] as num)}</td></tr>'
          '<tr><td>SGST @ 9%</td><td class=n>${_r(gst['sgst'] as num)}</td></tr>';
  final html = '''<!doctype html><html><head><meta charset="utf-8"><title>Vestra invoice ${e(x['invoice_no'] ?? 'draft')}</title>
<style>body{font:14px/1.5 system-ui,sans-serif;color:#24152B;max-width:760px;margin:40px auto;padding:0 20px}
h1{font-size:22px;margin:0}table{width:100%;border-collapse:collapse;margin:16px 0}td,th{padding:8px;border-bottom:1px solid #EADFE3;text-align:left}
.n{text-align:right;font-variant-numeric:tabular-nums}.muted{color:#7A6A7D}.tot td{font-weight:700;border-top:2px solid #24152B}
.draft{color:#B86E00;font-weight:600}@media print{.noprint{display:none}}</style></head><body>
<p class=noprint><button onclick="print()">Print or save as PDF</button></p>
<h1>Tax invoice</h1>
<p>${x['invoice_no'] == null ? '<span class=draft>Draft: Vestra issues the invoice number when this payout is approved.</span>' : 'Invoice no. <b>${e(x['invoice_no'])}</b>'}<br>
Service: marketplace commission (SAC 998599) for sales from ${e(_period(x))}</p>
<table><tr><th>From</th><th>To</th></tr><tr><td>Vestra (supplier)<br><span class=muted>Pune, Maharashtra (state code 27)</span></td>
<td>${e(b['legal_name'] ?? b['name'])}<br><span class=muted>${e(b['address'])} ${e(b['city'])}<br>GSTIN ${e(b['gstin'])} · PAN ${e(b['pan'])}</span></td></tr></table>
<table><tr><th>Description</th><th class=n>Amount (Rs)</th></tr>
<tr><td>Commission at ${e(s['commission_pct'])}% on sales of Rs ${_r(x['gross_sales'] as num)}</td><td class=n>${_r(x['commission'] as num)}</td></tr>
$taxRows
<tr class=tot><td>Invoice total</td><td class=n>${_r((x['commission'] as num) + (x['commission_gst'] as num))}</td></tr></table>
<h3>Payout settlement</h3>
<table><tr><td>Sales (kept items)</td><td class=n>${_r(x['gross_sales'] as num)}</td></tr>
<tr><td>Less invoice total</td><td class=n>− ${_r((x['commission'] as num) + (x['commission_gst'] as num))}</td></tr>
<tr><td>Less TCS under GST, section 52</td><td class=n>− ${_r(x['tcs'] as num)}</td></tr>
<tr><td>Less TDS, section 194-O</td><td class=n>− ${_r(x['tds'] as num)}</td></tr>
<tr class=tot><td>Net payout</td><td class=n>${_r(x['net'] as num)}</td></tr></table>
<p class=muted>Generated by Vestra Console on ${e(DateFormat('d MMM yyyy').format(DateTime.now()))}.</p></body></html>''';
  final url = _blobUrl(html, 'text/html');
  web.window.open(url, '_blank');
}

String _blobUrl(String text, String type) =>
    web.URL.createObjectURL(web.Blob([text.toJS].toJS, web.BlobPropertyBag(type: '$type;charset=utf-8')));

void _save(String name, String text, String type) {
  final url = _blobUrl(text, type);
  (web.HTMLAnchorElement()
        ..href = url
        ..download = name)
      .click();
  web.URL.revokeObjectURL(url);
}
