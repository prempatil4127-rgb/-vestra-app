import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:vestra_scan/vestra_scan.dart';

// Tickets: the store manager or assistant tells Vestra what really happened with a product (damaged, torn, missing,
// used, a customer who isn't genuine...), with photos, optionally naming the rider or picker and a charge. Vestra's
// central team approves or rejects each one. The server checks everything.

class TicketsPage extends StatefulWidget {
  const TicketsPage({super.key});

  @override
  State<TicketsPage> createState() => _TicketsPageState();
}

class _TicketsPageState extends State<TicketsPage> {
  String? _status;
  String? _query;

  @override
  Widget build(BuildContext context) => Live<Json>(
        key: ValueKey('$_status|$_query'),
        every: const Duration(seconds: 30),
        load: () async => asJson(await api('store_ticket_list', {'p_status': _status, 'p_query': _query})),
        builder: (context, d, reload) {
          final c = context.colors;
          final tickets = asList(d['tickets']);
          return PageFrame(
            title: 'Tickets',
            subtitle: 'Tell Vestra what really happened with a product. Vestra approves or rejects each ticket.',
            actions: [
              FilledButton.icon(
                onPressed: () async {
                  if (await raiseTicket(context) && context.mounted) await reload();
                },
                icon: const Icon(Icons.add_rounded),
                label: const Text('Raise a ticket'),
              ),
            ],
            children: [
              Wrap(spacing: 10, runSpacing: 10, children: [
                StatTile('Open with Vestra', '${d['open']}', tone: (d['open'] as num) > 0 ? c.warn : null,
                    onTap: () => setState(() => _status = 'open')),
              ]),
              const SizedBox(height: 16),
              ScanField(hint: 'Search a TKT, VAR or order ID, staff code, or scan an item', onScan: (code) => setState(() => _query = code)),
              const SizedBox(height: 10),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final s in {null: 'All', 'open': 'Open', 'closed': 'Decided'}.entries)
                  ChoiceChip(label: Text(s.value), selected: _status == s.key, onSelected: (_) => setState(() => _status = s.key)),
                if (_query != null) InputChip(label: Text(_query!), onDeleted: () => setState(() => _query = null)),
              ]),
              const SizedBox(height: 12),
              if (tickets.isEmpty) Text('No tickets here.', style: context.text.bodySmall),
              for (final t in tickets) TicketCard(t: t),
            ],
          );
        },
      );
}

/// Opens the ticket form, pre-filled from a variance when given. Returns whether a ticket was raised.
Future<bool> raiseTicket(BuildContext context, {Json? variance}) async =>
    await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => _RaiseTicketScreen(variance: variance))) ?? false;

class _RaiseTicketScreen extends StatefulWidget {
  const _RaiseTicketScreen({this.variance});
  final Json? variance;

  @override
  State<_RaiseTicketScreen> createState() => _RaiseTicketScreenState();
}

class _RaiseTicketScreenState extends State<_RaiseTicketScreen> {
  String? _team;
  String? _reason;
  Json? _item; // sku_id, title, size, colour, colour_hex, sku_code, image, price
  int _qty = 1;
  final _order = TextEditingController();
  String? _person;
  String _charge = 'none'; // none, pct, amount
  final _value = TextEditingController();
  final _details = TextEditingController();
  final _photos = <String>[];
  bool _uploading = false;
  Json _form = const {}; // people, default_pct, piece_cost
  List<Json> _found = const [];
  String? _message;

  @override
  void initState() {
    super.initState();
    final v = widget.variance;
    if (v != null) {
      final lines = asList(v['lines']);
      final line = lines.where((l) => (l['change'] as num) < 0).firstOrNull ?? lines.firstOrNull;
      if (line != null) {
        _item = line;
        _qty = (line['change'] as num).abs().toInt().clamp(1, 9999);
      }
      _team = v['source'] == 'rider_damage' ? 'rider_ops' : 'store_ops';
      _reason = v['source'] == 'missing_at_pick' ? 'missing' : 'damaged';
    }
    _loadForm();
  }

  @override
  void dispose() {
    _order.dispose();
    _value.dispose();
    _details.dispose();
    super.dispose();
  }

  Future<void> _loadForm() async {
    final f = await attempt(context, () async => asJson(await api('store_ticket_people', {'p_sku': _item?['sku_id']})));
    if (f != null && mounted) setState(() => _form = f);
  }

  Future<void> _find(String code) async {
    final found = await attempt(context, () async => asList(await api('store_stock', {'p_query': code})));
    if (found == null || !mounted) return;
    setState(() {
      _found = found;
      _message = found.isEmpty ? 'Nothing matches $code.' : null;
      if (found.length == 1) _pick(found.first);
    });
  }

  void _pick(Json item) {
    setState(() {
      _item = item;
      _found = const [];
    });
    _loadForm();
  }

  Future<void> _addPhoto() async {
    setState(() => _uploading = true);
    final path = await attempt(context, () => pickPrivatePhoto(context, 'damage'));
    if (!mounted) return;
    setState(() {
      _uploading = false;
      if (path != null) _photos.add(path);
    });
  }

  // The charge in paise, or null when there's none or the number isn't valid.
  int? get _amount {
    if (_person == null || _charge == 'none' || _item == null) return null;
    final n = num.tryParse(_value.text.trim());
    if (n == null || n <= 0) return null;
    return _charge == 'pct' ? ((_form['piece_price'] as num? ?? 0) * _qty * n / 100).round() : (n * 100).round();
  }

  num? get _cap => _form['piece_cost'] == null ? null : (_form['piece_cost'] as num) * _qty;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final people = asList(_form['people']);
    final amount = _amount;
    final over = amount != null && _cap != null && amount > _cap!;
    final chargeOk = _person == null || _charge == 'none' || (amount != null && !over);
    final ready = _team != null && _reason != null && _item != null && chargeOk && _photos.isNotEmpty && _details.text.trim().isNotEmpty;
    final v = widget.variance;
    return Scaffold(
      appBar: AppBar(title: Text(v == null ? 'Raise a ticket' : 'Raise a ticket · ${v['code']}')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Wrap(spacing: 12, runSpacing: 12, children: [
          SizedBox(
            width: 260,
            child: DropdownButtonFormField<String>(
              initialValue: _team,
              decoration: const InputDecoration(labelText: 'Send to'),
              items: [for (final e in ticketTeams.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
              onChanged: (x) => setState(() => _team = x),
            ),
          ),
          SizedBox(
            width: 260,
            child: DropdownButtonFormField<String>(
              initialValue: _reason,
              decoration: const InputDecoration(labelText: 'What happened'),
              items: [for (final e in ticketReasons.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
              onChanged: (x) => setState(() => _reason = x),
            ),
          ),
        ]),
        const SizedBox(height: 18),
        const SectionLabel('Product'),
        const SizedBox(height: 8),
        if (_item == null) ...[
          ScanField(hint: 'Scan or type the item or SKU', onScan: _find),
          if (_message != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(_message!, style: context.text.bodySmall)),
          for (final i in _found.take(8))
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: SizedBox(width: 32, height: 40, child: ProductSwatch(hex: i['colour_hex'] as String?, image: i['image'] as String?, radius: 6)),
              title: Text('${i['title']} · ${i['size']} · ${i['colour']}'),
              subtitle: Text('${i['sku_code']}'),
              onTap: () => _pick(i),
            ),
        ] else
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(12)),
            child: Row(children: [
              SizedBox(
                width: 40,
                height: 50,
                child: ProductSwatch(hex: _item!['colour_hex'] as String?, image: _item!['image'] as String?,
                    category: _item!['category_slug'] as String?, radius: 6),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text('${_item!['title']} · ${_item!['size']} · ${_item!['colour']}\n${_item!['sku_code']}',
                    style: context.text.titleSmall),
              ),
              IconButton(tooltip: 'One less', onPressed: _qty > 1 ? () => setState(() => _qty--) : null, icon: const Icon(Icons.remove_rounded)),
              Text('$_qty pc', style: mono(context, size: 16, weight: FontWeight.w800)),
              IconButton(tooltip: 'One more', onPressed: () => setState(() => _qty++), icon: const Icon(Icons.add_rounded)),
              if (v == null) IconButton(tooltip: 'Change item', onPressed: () => setState(() => _item = null), icon: const Icon(Icons.close_rounded)),
            ]),
          ),
        const SizedBox(height: 12),
        if (v == null)
          SizedBox(
            width: 260,
            child: TextField(controller: _order, decoration: const InputDecoration(labelText: 'Order number (optional)')),
          ),
        const SizedBox(height: 18),
        const SectionLabel('Who'),
        const SizedBox(height: 8),
        DropdownButtonFormField<String?>(
          initialValue: _person,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Rider or picker (optional)'),
          items: [
            const DropdownMenuItem(value: null, child: Text('No one on our team')),
            for (final p in people)
              DropdownMenuItem(
                value: p['id'] as String,
                child: Text('${p['code'] ?? '-'} · ${p['name'] ?? 'No name'} · ${p['kind'] == 'rider' ? 'rider' : 'store team'}',
                    overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (x) => setState(() {
            _person = x;
            if (x == null) _charge = 'none';
          }),
        ),
        if (_person != null) ...[
          const SizedBox(height: 12),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'none', label: Text('No charge')),
              ButtonSegment(value: 'pct', label: Text('% of price')),
              ButtonSegment(value: 'amount', label: Text('₹ amount')),
            ],
            selected: {_charge},
            onSelectionChanged: (s) => setState(() {
              _charge = s.first;
              _value.text = _charge == 'pct' ? '${_form['default_pct'] ?? 50}' : '';
            }),
          ),
          if (_charge != 'none') ...[
            const SizedBox(height: 10),
            SizedBox(
              width: 320,
              child: TextField(
                controller: _value,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: _charge == 'pct' ? 'Percent of the selling price' : 'Amount (₹)',
                  helperText: [
                    if (amount != null) 'Charge ${rupees(amount)}',
                    if (_cap != null) 'up to the cost, ${rupees(_cap!)}',
                  ].join(' · '),
                  errorText: over ? 'More than the cost, ${rupees(_cap!)}' : null,
                ),
              ),
            ),
          ],
        ],
        const SizedBox(height: 18),
        const SectionLabel('Photos (1 to 3)'),
        const SizedBox(height: 8),
        Row(children: [
          TicketPhotos(paths: _photos, size: 64),
          if (_photos.isNotEmpty) const SizedBox(width: 8),
          if (_photos.length < 3)
            OutlinedButton.icon(
              onPressed: _uploading ? null : _addPhoto,
              icon: _uploading
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.add_a_photo_outlined),
              label: const Text('Add photo'),
            ),
        ]),
        const SizedBox(height: 18),
        TextField(
          controller: _details,
          maxLines: 4,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(labelText: 'What actually happened?', hintText: 'Where, when, how, and who saw it'),
        ),
        const SizedBox(height: 8),
        Text('Vestra reviews the ticket (and the rider\'s or picker\'s reply). Nothing is deducted until Vestra approves it.',
            style: context.text.bodySmall?.copyWith(color: c.muted)),
        const SizedBox(height: 16),
        BusyButton(
          onPressed: !ready
              ? null
              : () async {
                  final r = await attempt(context, () => api('store_ticket_raise', {
                        'p_team': _team,
                        'p_reason': _reason,
                        'p_sku': _item!['sku_id'],
                        'p_qty': _qty,
                        'p_photos': _photos,
                        'p_details': _details.text.trim(),
                        'p_variance': v?['id'],
                        'p_order_no': _order.text.trim().isEmpty ? null : _order.text.trim(),
                        'p_person': _person,
                        if (_charge == 'pct') 'p_pct': num.parse(_value.text.trim()),
                        if (_charge == 'amount') 'p_amount': amount,
                      }));
                  if (r == null || !context.mounted) return;
                  showNote(context, '${asJson(r)['code']} sent to ${ticketTeams[_team]}.');
                  Navigator.pop(context, true);
                },
          child: const Text('Send to Vestra'),
        ),
      ]),
    );
  }
}

/// Tickets that name the signed-in person, and replying to an open one.
class MyTicketsPage extends StatelessWidget {
  const MyTicketsPage({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 60),
        load: () async => asJson(await api('my_charges')),
        builder: (context, d, reload) => PageFrame(
          title: 'My tickets',
          subtitle: 'Tickets that name you. Reply once with your side; nothing is deducted until Vestra approves a ticket.',
          children: [MyTicketsList(data: d, onChanged: reload)],
        ),
      );
}
