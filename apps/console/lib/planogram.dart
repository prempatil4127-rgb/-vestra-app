import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:web/web.dart' as web;

import 'planogram_excel.dart';

// Planogram: each store's racks and their bins (VS-A1-01-1A …), which catalog goes in which series (A clothing, B
// beauty, S footwear, J jewellery …), and which category sits on which rack columns. Store Console puts stock away only
// into the bin this plan picks. Central edits it here, or lets auto-plan place categories by demand.

const _palette = [
  Color(0xFF6C8CFF), Color(0xFF39B98A), Color(0xFFE59A3B), Color(0xFFD45B9C), Color(0xFF8E6CF0),
  Color(0xFF3DB2D6), Color(0xFFCF6B4E), Color(0xFF9BBF3C), Color(0xFFB9852F), Color(0xFF5E9E9B),
];

void _download(String name, List<int> bytes) {
  final url = web.URL.createObjectURL(web.Blob([Uint8List.fromList(bytes).toJS].toJS,
      web.BlobPropertyBag(type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet')));
  (web.HTMLAnchorElement()
        ..href = url
        ..download = name)
      .click();
  web.URL.revokeObjectURL(url);
}

Color _catColor(String? id) => id == null ? Colors.transparent : _palette[id.hashCode.abs() % _palette.length];

class PlanogramPage extends StatefulWidget {
  const PlanogramPage({super.key});

  @override
  State<PlanogramPage> createState() => _PlanogramPageState();
}

class _PlanogramPageState extends State<PlanogramPage> {
  String? _store;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => [for (final s in asList(await api('list_stores'))) asJson(s)],
        builder: (context, stores, _) {
          final id = _store ?? stores.firstOrNull?['id'] as String?;
          return PageFrame(
            title: 'Planogram',
            subtitle: 'Racks, bins and which category goes where, store by store. Store Console puts stock away only into '
                'the bin this plan picks, one item per bin.',
            children: [
              Container(
                padding: const EdgeInsets.fromLTRB(16, 6, 12, 6),
                decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
                child: Row(children: [
                  Icon(Icons.store_mall_directory_outlined, color: context.colors.accent),
                  const SizedBox(width: 12),
                  Text('Store', style: context.text.labelLarge),
                  const SizedBox(width: 16),
                  Expanded(
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        value: id,
                        isExpanded: true,
                        hint: const Text('No stores yet'),
                        items: [
                          for (final s in stores)
                            DropdownMenuItem(value: s['id'] as String, child: Text('${s['code']} · ${s['name']}', overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: (v) => setState(() => _store = v),
                      ),
                    ),
                  ),
                ]),
              ),
              const SizedBox(height: 20),
              if (id != null)
                _Plan(key: ValueKey(id), storeId: id,
                    storeCode: '${stores.firstWhere((s) => s['id'] == id)['code']}'),
            ],
          );
        },
      );
}

class _Plan extends StatelessWidget {
  const _Plan({super.key, required this.storeId, required this.storeCode});
  final String storeId;
  final String storeCode;

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 30),
        load: () async => asJson(await api('ops_planogram', {'p_store': storeId})),
        builder: (context, p, reload) {
          final c = context.colors;
          final catalogs = [for (final x in asList(p['catalogs'])) asJson(x)];
          final categories = [for (final x in asList(p['categories'])) asJson(x)];
          final racks = [for (final x in asList(p['racks'])) asJson(x)];
          final unplaced = [for (final x in asList(p['unplaced'])) asJson(x)];
          final series = {for (final k in catalogs) k['series'] as String?, for (final r in racks) r['series'] as String?}
              .whereType<String>().toList()..sort();

          Future<void> run(Future<Object?> Function() call) async {
            await attempt(context, call);
            await reload();
          }

          Future<void> addRack([String? preset]) async {
            final r = await showDialog<Json>(context: context, builder: (_) => _AddRack(series: series, preset: preset));
            if (r == null || !context.mounted) return;
            await run(() => api('ops_add_rack', {'p_store': storeId, ...r}));
          }

          Future<void> setSeries(Json k) async {
            final v = await askText(context, '${k['name']} goes in series', hint: 'One letter, like A. Leave empty for the default.',
                initial: k['custom'] == true ? '${k['series']}' : '');
            if (v == null || !context.mounted) return;
            await run(() => api('ops_set_series', {'p_store': storeId, 'p_catalog': k['id'], 'p_series': v.trim()}));
          }

          Future<void> autoPlan() async {
            final r = await attempt(context, () async => asJson(await api('ops_planogram_auto', {'p_store': storeId})));
            if (r == null || !context.mounted) return;
            final plan = [for (final x in asList(r['plan'])) asJson(x)];
            final ok = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Auto-plan'),
                content: SizedBox(
                  width: 520,
                  child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(
                      'Each series\' columns are shared by how much each category sold in the last 30 days and has in stock, '
                      'biggest sellers in the front columns. Applying replaces every place on this store\'s planogram. Stock '
                      'already on a bin stays there; new stock follows the new plan.',
                      style: context.text.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    if (plan.isEmpty) const Text('Nothing to place: add racks, and stock for them, first.'),
                    Flexible(
                      child: ListView(shrinkWrap: true, children: [
                        for (final x in plan)
                          ListTile(
                            dense: true,
                            leading: CircleAvatar(radius: 6, backgroundColor: _catColor(x['category_id'] as String?)),
                            title: Text('${x['category']}'),
                            trailing: Text('${x['rack']} · ${x['col_from'] == x['col_to'] ? 'column ${x['col_from']}' : 'columns ${x['col_from']}–${x['col_to']}'}',
                                style: mono(context, size: 12)),
                          ),
                      ]),
                    ),
                  ]),
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                  FilledButton(onPressed: plan.isEmpty ? null : () => Navigator.pop(context, true), child: const Text('Apply this plan')),
                ],
              ),
            );
            if (ok != true || !context.mounted) return;
            await run(() => api('ops_planogram_auto', {'p_store': storeId, 'p_apply': true}));
          }

          // Upload: read the workbook, show what would change (or each problem with its sheet and row), apply on yes.
          Future<void> upload() async {
            final picked = await attempt(context, readPlanogramFile);
            if (picked == null || !context.mounted) return;
            final (name, sheet) = picked;
            final check = await attempt(context, () async => asJson(await api('ops_planogram_import', {'p_store': storeId, 'p': sheet})));
            if (check == null || !context.mounted) return;
            final ok = check['ok'] == true;
            final errors = [for (final e in asList(check['errors'])) asJson(e)];
            final sum = asJson(check['summary'] ?? {});
            final apply = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: Text(ok ? 'Upload $name?' : 'Fix ${errors.length} problem${errors.length == 1 ? '' : 's'} in $name'),
                content: SizedBox(
                  width: 560,
                  child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    if (ok) ...[
                      for (final (label, n) in [
                        ('New racks', sum['racks_added']),
                        ('Racks with a new bin size', sum['racks_resized']),
                        ('Series changed', sum['series_changed']),
                        ('Placements (they replace the ${sum['placements_before']} there now)', sum['placements']),
                      ])
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(children: [
                            Expanded(child: Text(label)),
                            Text('$n', style: mono(context, weight: FontWeight.w800)),
                          ]),
                        ),
                      const SizedBox(height: 8),
                      Text('Stock already on bins stays where it is; new stock follows the new plan.', style: context.text.bodySmall),
                    ] else ...[
                      Text('Nothing was saved. Fix these rows in the file and upload it again.', style: context.text.bodySmall),
                      const SizedBox(height: 8),
                      Flexible(
                        child: ListView(shrinkWrap: true, children: [
                          for (final e in errors)
                            ListTile(
                              dense: true,
                              leading: Icon(Icons.error_outline_rounded, color: context.colors.danger),
                              title: Text('${e['message']}'),
                              subtitle: Text('${e['sheet']} sheet, row ${e['row']}'),
                            ),
                        ]),
                      ),
                    ],
                  ]),
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(context), child: Text(ok ? 'Cancel' : 'Close')),
                  if (ok) FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Save these changes')),
                ],
              ),
            );
            if (apply != true || !context.mounted) return;
            final done = await attempt(context, () async => asJson(await api('ops_planogram_import', {'p_store': storeId, 'p': sheet, 'p_apply': true})));
            if (done != null && context.mounted) {
              showNote(context, done['applied'] == true ? 'Planogram updated from $name.' : 'Nothing saved: the store changed meanwhile. Upload again.');
            }
            await reload();
          }

          final bins = racks.fold<int>(0, (n, r) => n + asList(r['bins']).length);
          final used = racks.fold<int>(0, (n, r) => n + asList(r['bins']).where((b) => (b['qty'] as num) > 0).length);

          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
              StatTile('Racks', '${racks.length}'),
              StatTile('Bins', '$bins'),
              StatTile('Bins in use', '$used', tone: c.accent),
              StatTile('Empty bins', '${bins - used}', tone: c.ok),
              const SizedBox(width: 8),
              FilledButton.icon(onPressed: addRack, icon: const Icon(Icons.add_rounded, size: 18), label: const Text('Add rack')),
              OutlinedButton.icon(onPressed: autoPlan, icon: const Icon(Icons.auto_awesome_rounded, size: 18), label: const Text('Auto-plan')),
              OutlinedButton.icon(
                onPressed: () => _download(planogramFileName(storeCode), planogramWorkbook(p, storeCode)),
                icon: const Icon(Icons.download_rounded, size: 18),
                label: const Text('Export Excel'),
              ),
              OutlinedButton.icon(onPressed: upload, icon: const Icon(Icons.upload_file_rounded, size: 18), label: const Text('Upload Excel')),
            ]),
            const SizedBox(height: 20),
            const SectionLabel('Series · tap a catalog to change its letter'),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final k in catalogs)
                ActionChip(
                  avatar: CircleAvatar(
                    backgroundColor: c.accent,
                    child: Text('${k['series'] ?? '?'}', style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800)),
                  ),
                  label: Text('${k['name']}${k['custom'] == true ? ' · this store' : ''}'),
                  onPressed: () => setSeries(k),
                ),
            ]),
            if (unplaced.isNotEmpty) ...[
              const SizedBox(height: 16),
              for (final (has, color, icon, text) in [
                (true, c.accent, Icons.auto_awesome_outlined, 'Placed automatically on their series\' free columns until you give them a place'),
                (false, c.danger, Icons.warning_amber_rounded, 'No rack in their series yet: stock of these can\'t be put away'),
              ])
                if (unplaced.any((u) => (u['has_racks'] == true) == has))
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: color.withValues(alpha: 0.5)),
                    ),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Icon(icon, color: color, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(text, style: context.text.titleSmall),
                          const SizedBox(height: 4),
                          Text(
                            unplaced.where((u) => (u['has_racks'] == true) == has).map((u) => '${u['name']} (${u['series'] ?? '?'})').join(' · '),
                            style: context.text.bodySmall,
                          ),
                        ]),
                      ),
                      if (!has)
                        TextButton(
                          onPressed: () => addRack(unplaced.firstWhere((u) => u['has_racks'] != true)['series'] as String?),
                          child: const Text('Add a rack'),
                        ),
                    ]),
                  ),
            ],
            if (racks.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: MessagePanel(
                  icon: Icons.view_module_outlined,
                  title: 'No racks at this store yet',
                  body: 'Until it has racks, the store puts stock away on any shelf. Add the first rack to start.',
                  action: 'Add rack',
                  onAction: addRack,
                ),
              ),
            for (final s in series.where((s) => racks.any((r) => r['series'] == s))) ...[
              const SizedBox(height: 22),
              Row(children: [
                Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(8)),
                  child: Text(s, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
                ),
                const SizedBox(width: 10),
                Text('Series $s', style: context.text.titleMedium),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(catalogs.where((k) => k['series'] == s).map((k) => k['name']).join(', '),
                      style: context.text.bodySmall, overflow: TextOverflow.ellipsis),
                ),
              ]),
              const SizedBox(height: 10),
              for (final r in racks.where((r) => r['series'] == s))
                _Rack(rack: r, categories: categories.where((x) => x['series'] == s).toList(),
                    catalogs: catalogs.where((x) => x['series'] == s).toList(), reload: reload),
            ],
          ]);
        },
      );
}

class _Rack extends StatelessWidget {
  const _Rack({required this.rack, required this.categories, required this.catalogs, required this.reload});
  final Json rack;
  final List<Json> categories;
  final List<Json> catalogs;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final cols = (rack['columns'] as num).toInt();
    final bins = [for (final b in asList(rack['bins'])) asJson(b)];
    final slots = [for (final s in asList(rack['slots'])) asJson(s)];
    Json? slotAt(int col) => slots.where((s) => (s['col_from'] as num) <= col && col <= (s['col_to'] as num)).firstOrNull;

    Future<void> run(Future<Object?> Function() call) async {
      await attempt(context, call);
      await reload();
    }

    Future<void> column(int col) async {
      final slot = slotAt(col);
      if (slot != null) {
        final clear = await confirm(context, '${slot['category']} on ${rack['code']}',
            'Columns ${slot['col_from']}–${slot['col_to']}. Clear them? Stock stays where it is; new stock of this category goes '
            'to its other places, or its series\' free columns.', yes: 'Clear');
        if (clear && context.mounted) await run(() => api('ops_clear_slot', {'p_slot': slot['id']}));
        return;
      }
      final r = await showDialog<(String, int, int)>(
        context: context,
        builder: (_) => _Place(rack: rack, col: col, categories: categories, catalogs: catalogs, taken: slots),
      );
      if (r == null || !context.mounted) return;
      await run(() => api('ops_place_category', {'p_rack': rack['id'], 'p_category': r.$1, 'p_from': r.$2, 'p_to': r.$3}));
    }

    Future<void> menu(String v) async {
      if (v == 'capacity') {
        final n = int.tryParse((await askText(context, 'Pieces per bin on ${rack['code']}', initial: '${rack['bin_capacity']}'))?.trim() ?? '');
        if (n != null && context.mounted) await run(() => api('ops_rack_capacity', {'p_rack': rack['id'], 'p_capacity': n}));
      } else if (v == 'remove') {
        if (await confirm(context, 'Remove ${rack['code']}?', 'Only an empty rack can go. Its places are cleared.', yes: 'Remove') && context.mounted) {
          await run(() => api('ops_remove_rack', {'p_rack': rack['id']}));
        }
      }
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Text('${rack['code']}', style: mono(context, size: 18, weight: FontWeight.w800)),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              '$cols columns · ${rack['levels'] == 1 ? '' : '${rack['levels']} levels · '}${rack['positions']} bins each · '
              '${rack['bin_capacity']} pieces a bin · tap a column to place or clear a category',
              style: context.text.bodySmall,
            ),
          ),
          PopupMenuButton<String>(
            tooltip: 'Rack',
            onSelected: menu,
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'capacity', child: Text('Pieces per bin')),
              PopupMenuItem(value: 'remove', child: Text('Remove rack')),
            ],
          ),
        ]),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (var col = 1; col <= cols; col++)
              Builder(builder: (context) {
                final slot = slotAt(col);
                final tone = slot == null ? c.line : _catColor(slot['category_id'] as String?);
                final mine = bins.where((b) => b['col'] == col).toList();
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Material(
                    color: c.bg,
                    borderRadius: BorderRadius.circular(12),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () => column(col),
                      child: Container(
                        width: 132,
                        decoration: BoxDecoration(border: Border(top: BorderSide(color: tone, width: 4))),
                        padding: const EdgeInsets.all(8),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          Text(col.toString().padLeft(2, '0'), style: mono(context, size: 13, weight: FontWeight.w800)),
                          Text(
                            slot == null ? 'Free' : '${slot['category']}${slot['source'] == 'auto' ? ' · auto' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.text.labelSmall?.copyWith(color: slot == null ? c.muted : tone, fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 6),
                          for (final b in mine) _Bin(bin: b, tone: slot == null ? c.muted : tone),
                        ]),
                      ),
                    ),
                  ),
                );
              }),
          ]),
        ),
      ]),
    );
  }
}

class _Bin extends StatelessWidget {
  const _Bin({required this.bin, required this.tone});
  final Json bin;
  final Color tone;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final qty = (bin['qty'] as num?) ?? 0;
    final cap = (bin['capacity'] as num?) ?? 1;
    final code = '${bin['code']}';
    return Tooltip(
      message: qty == 0 ? '$code · empty' : '$code · ${bin['item']} · $qty of $cap',
      child: Container(
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
        decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(6)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Text(code.split('-').last, style: mono(context, size: 11, weight: FontWeight.w700)),
            const Spacer(),
            Text(qty == 0 ? '—' : '$qty/$cap', style: mono(context, size: 10, color: qty >= cap ? c.danger : c.muted)),
          ]),
          const SizedBox(height: 3),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: (qty / cap).clamp(0, 1).toDouble(),
              minHeight: 3,
              backgroundColor: c.line,
              color: qty >= cap ? c.danger : tone,
            ),
          ),
        ]),
      ),
    );
  }
}

/// Place a category on a range of a rack's columns.
class _Place extends StatefulWidget {
  const _Place({required this.rack, required this.col, required this.categories, required this.catalogs, required this.taken});
  final Json rack;
  final int col;
  final List<Json> categories;
  final List<Json> catalogs;
  final List<Json> taken;

  @override
  State<_Place> createState() => _PlaceState();
}

class _PlaceState extends State<_Place> {
  String? _cat;
  late int _from = widget.col;
  late int _to = widget.col;

  bool _free(int col) => !widget.taken.any((s) => (s['col_from'] as num) <= col && col <= (s['col_to'] as num));

  @override
  Widget build(BuildContext context) {
    final cols = (widget.rack['columns'] as num).toInt();
    final options = [
      for (final k in widget.catalogs) (k['id'] as String, 'All of ${k['name']}'),
      for (final x in widget.categories) (x['id'] as String, '${x['parent'] == null ? '' : '${x['parent']} › '}${x['name']}'
          '${(x['products'] as num) > 0 ? ' · ${x['products']} products' : ''}'),
    ];
    final ok = _cat != null && _from <= _to && [for (var c = _from; c <= _to; c++) _free(c)].every((f) => f);
    return AlertDialog(
      title: Text('Place a category on ${widget.rack['code']}'),
      content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          DropdownButtonFormField<String>(
            isExpanded: true,
            initialValue: _cat,
            decoration: const InputDecoration(labelText: 'Category'),
            items: [for (final (id, label) in options) DropdownMenuItem(value: id, child: Text(label, overflow: TextOverflow.ellipsis))],
            onChanged: (v) => setState(() => _cat = v),
          ),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
              child: DropdownButtonFormField<int>(
                initialValue: _from,
                decoration: const InputDecoration(labelText: 'From column'),
                items: [for (var c = 1; c <= cols; c++) DropdownMenuItem(value: c, child: Text(c.toString().padLeft(2, '0')))],
                onChanged: (v) => setState(() => _from = v ?? _from),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: DropdownButtonFormField<int>(
                initialValue: _to,
                decoration: const InputDecoration(labelText: 'To column'),
                items: [for (var c = 1; c <= cols; c++) DropdownMenuItem(value: c, child: Text(c.toString().padLeft(2, '0')))],
                onChanged: (v) => setState(() => _to = v ?? _to),
              ),
            ),
          ]),
          const SizedBox(height: 10),
          Text(
            _from > _to
                ? 'The first column has to come before the last.'
                : ok || _cat == null
                    ? 'Bins ${widget.rack['code']}-${_from.toString().padLeft(2, '0')}-1A to '
                        '${widget.rack['code']}-${_to.toString().padLeft(2, '0')}-${widget.rack['levels']}${String.fromCharCode(64 + (widget.rack['positions'] as num).toInt())} '
                        'will hold only this category.'
                    : 'Some of these columns already hold another category.',
            style: context.text.bodySmall,
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: ok ? () => Navigator.pop(context, (_cat!, _from, _to)) : null, child: const Text('Place')),
      ],
    );
  }
}

class _AddRack extends StatefulWidget {
  const _AddRack({required this.series, this.preset});
  final List<String> series;
  final String? preset;

  @override
  State<_AddRack> createState() => _AddRackState();
}

class _AddRackState extends State<_AddRack> {
  late final _series = TextEditingController(text: widget.preset ?? widget.series.firstOrNull ?? 'A');
  final _columns = TextEditingController(text: '7');
  final _positions = TextEditingController(text: '4');
  final _levels = TextEditingController(text: '1');
  final _capacity = TextEditingController(text: '20');

  int? _n(TextEditingController t) => int.tryParse(t.text.trim());

  @override
  Widget build(BuildContext context) {
    final s = _series.text.trim().toUpperCase();
    final cols = _n(_columns) ?? 0;
    final pos = _n(_positions) ?? 0;
    final lv = _n(_levels) ?? 0;
    final valid = RegExp(r'^[A-Z]$').hasMatch(s) && cols >= 1 && pos >= 1 && pos <= 8 && lv >= 1 && (_n(_capacity) ?? 0) >= 1;
    Widget field(String label, TextEditingController t) => Expanded(
          child: TextField(controller: t, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: label),
              onChanged: (_) => setState(() {})),
        );
    return AlertDialog(
      title: const Text('Add a rack'),
      content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          TextField(
            controller: _series,
            textCapitalization: TextCapitalization.characters,
            maxLength: 1,
            decoration: InputDecoration(labelText: 'Series', helperText: 'In use: ${widget.series.join(', ')}'),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          Row(children: [field('Columns', _columns), const SizedBox(width: 10), field('Bins per row', _positions)]),
          const SizedBox(height: 8),
          Row(children: [field('Levels', _levels), const SizedBox(width: 10), field('Pieces a bin', _capacity)]),
          const SizedBox(height: 14),
          if (valid)
            Text(
              'Makes ${cols * pos * lv} bins: VS-${s}n-01-1A, 1B … VS-${s}n-01-$lv${String.fromCharCode(64 + pos)}, then '
              'VS-${s}n-02-1A … up to VS-${s}n-${cols.toString().padLeft(2, '0')}-$lv${String.fromCharCode(64 + pos)} '
              '(n is the next rack number).',
              style: context.text.bodySmall,
            ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: !valid
              ? null
              : () => Navigator.pop(context, <String, dynamic>{
                    'p_series': s, 'p_columns': cols, 'p_positions': pos, 'p_levels': lv, 'p_capacity': _n(_capacity),
                  }),
          child: const Text('Add rack'),
        ),
      ],
    );
  }
}
