import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'h3_area.dart';
import 'special_areas.dart' show ClickableMap, StoreDots;

// Housing societies (gated communities): their outline, gates, towers and how riders get in. Addresses inside an
// approved society point at it, so riders see its rules and the main gate. Suggestions come from customers' saved
// addresses or a one-time OpenStreetMap import, and stay "suggested" until ops approve them.

const societyRules = {
  'riders_inside': 'Riders go inside',
  'meet_at_gate': 'Meet at the gate',
  'security_call': 'Security calls the customer',
};

const _statuses = {'suggested': 'Suggested', 'approved': 'Approved', 'rejected': 'Rejected'};

Color _statusColour(BuildContext context, String? s) => switch (s) {
  'approved' => context.colors.ok,
  'rejected' => context.colors.danger,
  _ => context.colors.warn,
};

class SocietiesPage extends StatefulWidget {
  const SocietiesPage({super.key});

  @override
  State<SocietiesPage> createState() => _SocietiesPageState();
}

class _SocietiesPageState extends State<SocietiesPage> {
  String _status = 'suggested';
  // With hundreds of imported suggestions: the list shows [_shown] at a time, filtered by [_query], and the map draws
  // only outlines in view ([_view], updated when the map stops moving). Each society's outline and box, worked out once.
  int _shown = 100;
  String _query = '';
  LatLngBounds? _view;
  Timer? _settle;
  final _map = MapController();
  final _shapes = <String, (List<List<LatLng>>, LatLngBounds)>{};

  (List<List<LatLng>>, LatLngBounds)? _shape(Json s) {
    final key = '${s['id']}';
    final cached = _shapes[key];
    if (cached != null) return cached;
    final rings = [for (final piece in geoPieces(asJson(s['area'] ?? {}))) if (piece.isNotEmpty && piece.first.isNotEmpty) piece.first];
    if (rings.isEmpty) return null;
    return _shapes[key] = (rings, LatLngBounds.fromPoints([for (final r in rings) ...r]));
  }

  void _moved(MapCamera camera) {
    _settle?.cancel();
    _settle = Timer(const Duration(milliseconds: 250), () {
      if (mounted) setState(() => _view = camera.visibleBounds);
    });
  }

  @override
  void dispose() {
    _settle?.cancel();
    super.dispose();
  }

  Future<void> _edit(BuildContext context, Json? s, List<Json> stores, Future<void> Function() reload) async {
    await showDialog<void>(context: context, builder: (_) => _SocietyDialog(society: s, stores: stores));
    _shapes.clear(); // the outline may have changed
    await reload();
  }

  Future<void> _suggest(Future<void> Function() reload) async {
    final n = await attempt(context, () => api('ops_society_suggest'));
    if (n == null || !mounted) return;
    showNote(context, n == 0 ? 'No new suggestions from saved addresses.' : '$n new suggestion${n == 1 ? '' : 's'} from saved addresses.');
    await reload();
  }

  Future<void> _import(Future<void> Function() reload) async {
    final r = await attempt(context, () async {
      final file = jsonDecode(await rootBundle.loadString('assets/osm/pune_societies.geojson'));
      return asJson(await api('ops_import_societies', {'p': file}));
    });
    if (r == null || !mounted) return;
    showNote(context, 'Imported from OpenStreetMap: ${r['added']} added, ${r['skipped']} skipped.');
    await reload();
  }

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    key: ValueKey(_status),
    load: () async => (asList(await api('ops_societies', {'p_status': _status})), asList(await api('list_stores'))),
    builder: (context, data, reload) {
      final (societies, stores) = data;
      final matching = _query.isEmpty
          ? societies
          : [
              for (final s in societies)
                if ('${s['name']}'.toLowerCase().contains(_query) ||
                    (s['aliases'] as List? ?? const []).any((a) => '$a'.toLowerCase().contains(_query)))
                  s,
            ];
      final at = stores.where((s) => s['lat'] != null).map((s) => LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble())).firstOrNull;
      return PageFrame(
        title: 'Societies',
        subtitle: 'Gated communities: their outline, gates, towers and how riders get in. Riders see the rules and go to '
            'the main gate. Suggested ones wait for you to approve them.',
        actions: [
          OutlinedButton.icon(
            onPressed: () => _suggest(reload),
            icon: const Icon(Icons.auto_awesome_outlined),
            label: const Text('Suggest from orders'),
          ),
          OutlinedButton.icon(
            onPressed: () => _import(reload),
            icon: const Icon(Icons.download_rounded),
            label: const Text('Import from OpenStreetMap'),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.add_rounded),
            label: const Text('New society'),
            onPressed: () => _edit(context, null, stores, reload),
          ),
        ],
        children: [
          Wrap(
            spacing: 8,
            children: [
              for (final s in _statuses.entries)
                ChoiceChip(
                  label: Text(s.value),
                  selected: _status == s.key,
                  onSelected: (_) => setState(() {
                    _status = s.key;
                    _shown = 100;
                  }),
                ),
              SizedBox(
                width: 260,
                child: TextField(
                  decoration: const InputDecoration(hintText: 'Search by name', prefixIcon: Icon(Icons.search_rounded), isDense: true),
                  onChanged: (v) => setState(() {
                    _query = v.trim().toLowerCase();
                    _shown = 100;
                  }),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 380,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: FlutterMap(
                mapController: _map,
                options: MapOptions(
                  initialCenter: at ?? const LatLng(18.5204, 73.8567),
                  initialZoom: 13,
                  interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
                  onMapReady: () => setState(() => _view = _map.camera.visibleBounds),
                  onPositionChanged: (camera, _) => _moved(camera),
                ),
                children: [
                  const MapTiles(app: 'in.vestra.console', ops: true),
                  PolygonLayer(
                    polygons: [
                      // Approved societies always; the rest only when their box is in view.
                      for (final s in societies)
                        if (_shape(s) case (final rings, final box)
                            when s['status'] == 'approved' || (_view != null && _view!.isOverlapping(box)))
                          for (final ring in rings)
                            Polygon(
                              points: ring,
                              color: _statusColour(context, s['status'] as String?).withValues(alpha: 0.18),
                              borderColor: _statusColour(context, s['status'] as String?),
                              borderStrokeWidth: 1.5,
                            ),
                    ],
                  ),
                  _GateDots(gates: [for (final s in societies) ...asList(s['gates'])]),
                  StoreDots(stores: stores),
                  const MapCredit(),
                ],
              ),
            ),
          ),
          // OpenStreetMap's licence asks for this wherever its shapes are shown.
          if (societies.any((s) => s['source'] == 'osm'))
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('Society outlines © OpenStreetMap contributors', style: context.text.bodySmall),
            ),
          const SizedBox(height: 16),
          TableCard(
            empty: _query.isEmpty ? 'No ${_statuses[_status]!.toLowerCase()} societies.' : 'No society by that name.',
            columns: const ['Society', 'Rules', 'Gates', 'Towers', 'Addresses', 'From', ''],
            rows: [
              for (final s in matching.take(_shown))
                DataRow(
                  cells: [
                    DataCell(Text('${s['name']}')),
                    DataCell(Text(societyRules[s['rules']] ?? '—')),
                    monoCell(context, '${asList(s['gates']).length}'),
                    monoCell(context, '${asList(s['towers']).length}'),
                    monoCell(context, '${s['addresses'] ?? 0}'),
                    DataCell(Text(switch (s['source']) {
                      'osm' => 'OpenStreetMap',
                      'addresses' || 'orders' => 'Saved addresses',
                      _ => 'Ops',
                    })),
                    DataCell(
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(tooltip: 'Open', icon: const Icon(Icons.edit_outlined), onPressed: () => _edit(context, s, stores, reload)),
                          IconButton(
                            tooltip: 'Delete',
                            icon: const Icon(Icons.delete_outline_rounded),
                            onPressed: () async {
                              if (!await confirm(context, 'Delete ${s['name']}?', 'Its gates and towers go too, and addresses in it let go of it.',
                                  yes: 'Delete')) {
                                return;
                              }
                              if (!context.mounted) return;
                              await attempt(context, () => api('ops_delete_society', {'p_id': s['id']}));
                              await reload();
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
            ],
          ),
          if (matching.length > _shown)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Center(
                child: OutlinedButton(
                  onPressed: () => setState(() => _shown += 100),
                  child: Text('Show more (${matching.length - _shown} left)'),
                ),
              ),
            ),
        ],
      );
    },
  );
}

/// Gates as small dark dots with a white ring; the main gate bigger.
class _GateDots extends StatelessWidget {
  const _GateDots({required this.gates});
  final List<Json> gates;

  @override
  Widget build(BuildContext context) => CircleLayer(
    circles: [
      for (final g in gates)
        CircleMarker(
          point: LatLng((g['lat'] as num).toDouble(), (g['lng'] as num).toDouble()),
          radius: g['is_main'] == true ? 7 : 5,
          color: const Color(0xFF24152B),
          borderColor: Colors.white,
          borderStrokeWidth: 2,
        ),
    ],
  );
}

enum _Place { outline, gate, tower }

/// One society: its outline (click corners), name, aliases, rules and status, then its gates and towers (click to
/// place; they save at once, so the society must be saved first).
class _SocietyDialog extends StatefulWidget {
  const _SocietyDialog({this.society, required this.stores});
  final Json? society;
  final List<Json> stores;

  @override
  State<_SocietyDialog> createState() => _SocietyDialogState();
}

class _SocietyDialogState extends State<_SocietyDialog> {
  late Json s = widget.society ?? {};
  late final _name = TextEditingController(text: s['name'] as String?);
  late final _aliases = TextEditingController(text: [for (final a in s['aliases'] as List? ?? const []) '$a'].join(', '));
  late final _note = TextEditingController(text: s['rules_note'] as String?);
  late String _rules = s['rules'] as String? ?? 'riders_inside';
  late List<LatLng> _corners = _ring(s);
  bool _outlineChanged = false;
  _Place _place = _Place.outline;

  static List<LatLng> _ring(Json s) {
    final r = [...geoPieces(asJson(s['area'] ?? {})).firstOrNull?.first ?? const <LatLng>[]];
    // GeoJSON rings repeat the first corner at the end; the editor keeps each corner once.
    if (r.length > 1 && r.first == r.last) r.removeLast();
    return r;
  }

  bool get _saved => s['id'] != null;

  @override
  void dispose() {
    for (final c in [_name, _aliases, _note]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save({String? status}) async {
    if (!_saved && _corners.length < 3) throw ApiException('FORM', 'Click at least 3 corners on the map to draw the outline.');
    final saved = asJson(await api('ops_save_society', {
      'p': {
        'id': ?s['id'],
        'name': _name.text.trim(),
        'aliases': [for (final a in _aliases.text.split(',')) if (a.trim().isNotEmpty) a.trim()],
        if (!_saved || _outlineChanged) 'area': geoJson([
          [_corners],
        ]),
        'rules': _rules,
        'rules_note': _note.text.trim(),
        'status': ?status,
      },
    }));
    if (!mounted) return;
    setState(() {
      s = saved;
      _outlineChanged = false;
    });
    showNote(context, status == null ? 'Saved.' : '${saved['name']} ${status == 'approved' ? 'approved' : 'rejected'}.');
  }

  /// Asks for a gate's name, note and whether it's the main gate (or a tower's name), then saves it at [at].
  Future<void> _addAt(LatLng at) async {
    final name = TextEditingController(), note = TextEditingController();
    var main = asList(s['gates']).isEmpty;
    final gate = _place == _Place.gate;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: Text(gate ? 'New gate' : 'New tower'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: name,
                  autofocus: true,
                  decoration: InputDecoration(labelText: gate ? 'Name, e.g. Gate 1' : 'Name, e.g. A Wing'),
                ),
                if (gate) ...[
                  const SizedBox(height: 10),
                  TextField(controller: note, maxLength: 200, decoration: const InputDecoration(labelText: 'Note for riders (optional)')),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Main gate'),
                    value: main,
                    onChanged: (v) => setDialog(() => main = v),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Add')),
          ],
        ),
      ),
    );
    final n = name.text.trim(), t = note.text.trim();
    name.dispose();
    note.dispose();
    if (ok != true || !mounted) return;
    final saved = await attempt(context, () => api(gate ? 'ops_save_gate' : 'ops_save_tower', {
      'p': {'society_id': s['id'], 'name': n, 'lat': at.latitude, 'lng': at.longitude, if (gate) 'note': t, if (gate) 'is_main': main},
    }));
    if (saved != null && mounted) setState(() => s = asJson(saved));
  }

  Future<void> _remove(String fn, Json x) async {
    final saved = await attempt(context, () => api(fn, {'p_id': x['id']}));
    if (saved == null || !mounted) return;
    // Deleting returns the society when it can; otherwise drop it here.
    setState(() => s = saved is Map && saved['id'] == s['id']
        ? asJson(saved)
        : {
            ...s,
            'gates': [for (final g in asList(s['gates'])) if (g['id'] != x['id']) g],
            'towers': [for (final t in asList(s['towers'])) if (t['id'] != x['id']) t],
          });
  }

  void _click(LatLng p) {
    if (_place == _Place.outline) {
      setState(() {
        _corners = [..._corners, p];
        _outlineChanged = true;
      });
    } else if (_saved) {
      _addAt(p);
    } else {
      showNote(context, 'Save the society first, then add its gates and towers.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = s['status'] as String?;
    final gates = asList(s['gates']), towers = asList(s['towers']);
    final start = _corners.firstOrNull ??
        widget.stores.where((x) => x['lat'] != null).map((x) => LatLng((x['lat'] as num).toDouble(), (x['lng'] as num).toDouble())).firstOrNull ??
        const LatLng(18.5204, 73.8567);
    return AlertDialog(
      title: Row(
        children: [
          Expanded(child: Text(_saved ? '${s['name']}' : 'New society')),
          if (status != null) StatusPill(_statuses[status] ?? status, color: _statusColour(context, status)),
        ],
      ),
      content: SizedBox(
        width: 820,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: TextField(controller: _name, decoration: const InputDecoration(labelText: 'Name, e.g. Amar Paradise'))),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(controller: _aliases, decoration: const InputDecoration(labelText: 'Other names, comma between')),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final r in societyRules.entries)
                    ChoiceChip(label: Text(r.value), selected: _rules == r.key, onSelected: (_) => setState(() => _rules = r.key)),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _note,
                maxLength: 200,
                decoration: const InputDecoration(labelText: 'Note for riders, e.g. Leave the bike at the visitor bay'),
              ),
              Row(
                children: [
                  for (final (p, label) in [(_Place.outline, 'Outline'), (_Place.gate, 'Add gates'), (_Place.tower, 'Add towers')])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(label: Text(label), selected: _place == p, onSelected: (_) => setState(() => _place = p)),
                    ),
                  const Spacer(),
                  if (_place == _Place.outline) ...[
                    TextButton(
                      onPressed: _corners.isEmpty
                          ? null
                          : () => setState(() {
                              _corners = _corners.sublist(0, _corners.length - 1);
                              _outlineChanged = true;
                            }),
                      child: const Text('Undo'),
                    ),
                    TextButton(
                      onPressed: _corners.isEmpty
                          ? null
                          : () => setState(() {
                              _corners = [];
                              _outlineChanged = true;
                            }),
                      child: const Text('Clear'),
                    ),
                  ],
                ],
              ),
              Text(
                switch (_place) {
                  _Place.outline => 'Click the map to place the outline\'s corners in order. ${_corners.length} placed.',
                  _Place.gate => 'Click on the outline where a gate is.',
                  _Place.tower => 'Click inside the society where a tower is.',
                },
                style: context.text.bodySmall?.copyWith(color: c.muted),
              ),
              const SizedBox(height: 6),
              SizedBox(
                height: 380,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: ClickableMap(
                    center: start,
                    zoom: 16,
                    onClick: _click,
                    children: [
                      PolygonLayer(
                        polygons: [
                          if (_corners.length >= 3)
                            Polygon(points: _corners, color: c.accent.withValues(alpha: 0.2), borderColor: c.accent, borderStrokeWidth: 2.5),
                        ],
                      ),
                      if (_corners.length == 2) PolylineLayer(polylines: [Polyline(points: _corners, color: c.accent, strokeWidth: 2.5)]),
                      if (_place == _Place.outline)
                        CircleLayer(
                          circles: [
                            for (final (i, p) in _corners.indexed)
                              CircleMarker(point: p, radius: i == 0 ? 7 : 5, color: Colors.white, borderColor: c.accent, borderStrokeWidth: 2.5),
                          ],
                        ),
                      _GateDots(gates: gates),
                      MarkerLayer(
                        markers: [
                          for (final t in towers)
                            if (t['lat'] != null)
                              Marker(
                                point: LatLng((t['lat'] as num).toDouble(), (t['lng'] as num).toDouble()),
                                width: 80,
                                height: 22,
                                child: Center(
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6)),
                                    child: Text('${t['name']}', style: const TextStyle(fontSize: 11, color: Color(0xFF24152B))),
                                  ),
                                ),
                              ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              if (_saved) ...[
                const SizedBox(height: 12),
                Text('Gates', style: context.text.titleSmall),
                if (gates.isEmpty) Text('None yet.', style: context.text.bodySmall),
                for (final g in gates)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(g['is_main'] == true ? Icons.door_front_door_rounded : Icons.door_front_door_outlined),
                    title: Text('${g['name']}${g['is_main'] == true ? ' · main gate' : ''}'),
                    subtitle: g['note'] == null ? null : Text('${g['note']}'),
                    trailing: IconButton(tooltip: 'Delete gate', icon: const Icon(Icons.close_rounded), onPressed: () => _remove('ops_delete_gate', g)),
                  ),
                const SizedBox(height: 8),
                Text('Towers', style: context.text.titleSmall),
                if (towers.isEmpty) Text('None yet.', style: context.text.bodySmall),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final t in towers) InputChip(label: Text('${t['name']}'), onDeleted: () => _remove('ops_delete_tower', t)),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        if (_saved && status != 'rejected')
          TextButton(
            style: TextButton.styleFrom(foregroundColor: c.danger),
            onPressed: () => attempt(context, () => _save(status: 'rejected')),
            child: const Text('Reject'),
          ),
        if (_saved && status != 'approved')
          OutlinedButton(onPressed: () => attempt(context, () => _save(status: 'approved')), child: const Text('Approve')),
        SizedBox(width: 110, child: BusyButton(onPressed: _save, child: const Text('Save'))),
      ],
    );
  }
}
