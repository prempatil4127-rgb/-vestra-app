import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'h3_area.dart';
import 'ui.dart';

// Special areas: free shapes on the map with their own rule, on top of the hexagon zones: no delivery at all, online
// pay only, no drones, or an extra fee. With a time window, an area is an event closure (a match, a procession).

const specialKinds = {
  'no_delivery': ('No delivery', Color(0xFFE63946)),
  'no_cod': ('Online pay only', Color(0xFFFFB703)),
  'drone_no_fly': ('No drones', Color(0xFF8E44AD)),
  'extra_fee': ('Extra fee', Color(0xFF3A86FF)),
};

Color _colour(Json a) => specialKinds[a['kind']]?.$2 ?? Colors.grey;

class SpecialAreasPage extends StatelessWidget {
  const SpecialAreasPage({super.key});

  Future<void> _edit(BuildContext context, Json? area, List<Json> stores, List<Json> all, Future<void> Function() reload) async {
    final saved = await showDialog<bool>(context: context, builder: (_) => _AreaDialog(area: area, stores: stores, others: all));
    if (saved == true) await reload();
  }

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    load: () async => (asList(await api('ops_special_areas')), asList(await api('list_stores'))),
    builder: (context, data, reload) {
      final (areas, stores) = data;
      final c = context.colors;
      return PageFrame(
        title: 'Special areas',
        subtitle: 'Shapes with their own rule on top of the zones: no delivery, online pay only, no drones, or an extra fee. '
            'Give one a start and end to close an area for an event.',
        actions: [
          FilledButton.icon(
            icon: const Icon(Icons.add_rounded),
            label: const Text('New area'),
            onPressed: () => _edit(context, null, stores, areas, reload),
          ),
        ],
        children: [
          SizedBox(
            height: 380,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: FlutterMap(
                options: MapOptions(
                  initialCenter: stores.where((s) => s['lat'] != null).map((s) => LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble())).firstOrNull ??
                      const LatLng(18.5204, 73.8567),
                  initialZoom: 12,
                  interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
                ),
                children: [
                  const MapTiles(app: 'in.vestra.console', ops: true),
                  PolygonLayer(
                    polygons: [
                      for (final a in areas)
                        for (final piece in geoPieces(asJson(a['area'] ?? {})))
                          Polygon(
                            points: piece.first,
                            holePointsList: piece.skip(1).toList(),
                            color: _colour(a).withValues(alpha: a['is_active'] == false ? 0.05 : 0.25),
                            borderColor: _colour(a),
                            borderStrokeWidth: 2,
                          ),
                    ],
                  ),
                  const MapCredit(),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 14,
            children: [
              for (final k in specialKinds.values)
                Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.square_rounded, size: 14, color: k.$2), const SizedBox(width: 4), Text(k.$1)]),
            ],
          ),
          const SizedBox(height: 16),
          TableCard(
            empty: 'No special areas yet.',
            columns: const ['Area', 'Rule', 'Store', 'Extra', 'When', ''],
            rows: [
              for (final a in areas)
                DataRow(
                  cells: [
                    DataCell(Text('${a['name']}')),
                    DataCell(StatusPill(specialKinds[a['kind']]?.$1 ?? '${a['kind']}', color: _colour(a))),
                    DataCell(Text('${stores.where((s) => s['id'] == a['store_id']).firstOrNull?['code'] ?? 'Every store'}')),
                    DataCell(Text([
                      if (((a['fee_add'] as num?) ?? 0) > 0) '+${rupees(a['fee_add'] as num)}',
                      if (((a['eta_add'] as num?) ?? 0) > 0) '+${a['eta_add']} min',
                    ].join(' · '))),
                    DataCell(Text(
                      a['is_active'] == false
                          ? 'Off'
                          : a['starts_at'] == null && a['ends_at'] == null
                              ? 'Always'
                              : '${dayAndTime(a['starts_at'])} to ${dayAndTime(a['ends_at'])}',
                      style: TextStyle(color: a['is_active'] == false ? c.muted : null),
                    )),
                    DataCell(
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(tooltip: 'Edit', icon: const Icon(Icons.edit_outlined), onPressed: () => _edit(context, a, stores, areas, reload)),
                          IconButton(
                            tooltip: 'Delete',
                            icon: const Icon(Icons.delete_outline_rounded),
                            onPressed: () async {
                              if (!await confirm(context, 'Delete ${a['name']}?', 'Its rule stops at once.', yes: 'Delete')) return;
                              if (!context.mounted) return;
                              await attempt(context, () => api('ops_delete_special_area', {'p_id': a['id']}));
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
        ],
      );
    },
  );
}

class _AreaDialog extends StatefulWidget {
  const _AreaDialog({this.area, required this.stores, required this.others});
  final Json? area;
  final List<Json> stores;
  final List<Json> others;

  @override
  State<_AreaDialog> createState() => _AreaDialogState();
}

class _AreaDialogState extends State<_AreaDialog> {
  late final Json a = widget.area ?? {};
  late final _name = TextEditingController(text: a['name'] as String?);
  late final _fee = TextEditingController(text: '${((a['fee_add'] as num?) ?? 0) / 100}');
  late final _eta = TextEditingController(text: '${a['eta_add'] ?? 0}');
  late String _kind = a['kind'] as String? ?? 'no_delivery';
  late String? _store = a['store_id'] as String?;
  late bool _active = a['is_active'] as bool? ?? true;
  late DateTime? _starts = parseTime(a['starts_at']);
  late DateTime? _ends = parseTime(a['ends_at']);
  // The shape's corners, in order; an area saved as several pieces opens with its first one.
  late List<LatLng> _corners = [...geoPieces(asJson(a['area'] ?? {})).firstOrNull?.first ?? const <LatLng>[]];

  @override
  void initState() {
    super.initState();
    // GeoJSON rings repeat the first corner at the end; the editor keeps each corner once.
    if (_corners.length > 1 && _corners.first == _corners.last) _corners.removeLast();
  }

  @override
  void dispose() {
    for (final c in [_name, _fee, _eta]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<DateTime?> _pick(DateTime? at) async {
    final base = at ?? DateTime.now();
    final day = await showDatePicker(
      context: context,
      initialDate: base,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (day == null || !mounted) return null;
    final time = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(base));
    return time == null ? null : DateTime(day.year, day.month, day.day, time.hour, time.minute);
  }

  Future<void> _save() async {
    if (_corners.length < 3) throw ApiException('FORM', 'Click at least 3 corners on the map to draw the area.');
    await api('ops_save_special_area', {
      'p': {
        'id': ?a['id'],
        'kind': _kind,
        'name': _name.text.trim(),
        'area': geoJson([
          [_corners],
        ]),
        'store_id': _store,
        'fee_add': paiseFrom(_fee.text) ?? 0,
        'eta_add': int.tryParse(_eta.text.trim()) ?? 0,
        'starts_at': _starts?.toUtc().toIso8601String(),
        'ends_at': _ends?.toUtc().toIso8601String(),
        'is_active': _active,
      },
    });
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final colour = specialKinds[_kind]!.$2;
    final start = _corners.firstOrNull ??
        widget.stores.where((s) => s['lat'] != null).map((s) => LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble())).firstOrNull ??
        const LatLng(18.5204, 73.8567);
    Widget when(String label, DateTime? at, ValueChanged<DateTime?> set) => Expanded(
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(label),
        subtitle: Text(at == null ? 'Not set' : DateFormat('EEE d MMM, h:mm a').format(at)),
        trailing: at == null
            ? const Icon(Icons.calendar_month_outlined)
            : IconButton(tooltip: 'Clear', icon: const Icon(Icons.close_rounded), onPressed: () => setState(() => set(null))),
        onTap: () async {
          final t = await _pick(at);
          if (t != null) setState(() => set(t));
        },
      ),
    );
    return AlertDialog(
      title: Text(widget.area == null ? 'New special area' : 'Edit ${a['name']}'),
      content: SizedBox(
        width: 760,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final k in specialKinds.entries)
                    ChoiceChip(
                      avatar: Icon(Icons.square_rounded, size: 14, color: k.value.$2),
                      label: Text(k.value.$1),
                      selected: _kind == k.key,
                      onSelected: (_) => setState(() => _kind = k.key),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(controller: _name, decoration: const InputDecoration(labelText: 'Name, e.g. Stadium on match days')),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 220,
                    child: DropdownButtonFormField<String?>(
                      initialValue: _store,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'Store'),
                      items: [
                        const DropdownMenuItem(value: null, child: Text('Every store')),
                        for (final s in widget.stores) DropdownMenuItem(value: s['id'] as String, child: Text('${s['code']}')),
                      ],
                      onChanged: (v) => setState(() => _store = v),
                    ),
                  ),
                ],
              ),
              if (_kind == 'extra_fee') ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(child: TextField(controller: _fee, decoration: const InputDecoration(labelText: 'Extra fee (₹)'))),
                    const SizedBox(width: 12),
                    Expanded(child: TextField(controller: _eta, decoration: const InputDecoration(labelText: 'Extra minutes'))),
                  ],
                ),
              ],
              const SizedBox(height: 6),
              Row(children: [when('Starts (optional)', _starts, (t) => _starts = t), const SizedBox(width: 12), when('Ends (optional)', _ends, (t) => _ends = t)]),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('On'),
                value: _active,
                onChanged: (v) => setState(() => _active = v),
              ),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Click the map to place the corners in order. ${_corners.length} placed.',
                      style: context.text.bodySmall?.copyWith(color: c.muted),
                    ),
                  ),
                  TextButton(
                    onPressed: _corners.isEmpty ? null : () => setState(() => _corners = _corners.sublist(0, _corners.length - 1)),
                    child: const Text('Undo'),
                  ),
                  TextButton(onPressed: _corners.isEmpty ? null : () => setState(() => _corners = []), child: const Text('Clear')),
                ],
              ),
              SizedBox(
                height: 360,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: ClickableMap(
                    center: start,
                    zoom: 14,
                    onClick: (p) => setState(() => _corners = [..._corners, p]),
                    children: [
                      PolygonLayer(
                        polygons: [
                          for (final o in widget.others)
                            if (o['id'] != a['id'])
                              for (final piece in geoPieces(asJson(o['area'] ?? {})))
                                Polygon(points: piece.first, color: Colors.transparent, borderColor: _colour(o).withValues(alpha: 0.6), borderStrokeWidth: 1),
                          if (_corners.length >= 3)
                            Polygon(points: _corners, color: colour.withValues(alpha: 0.25), borderColor: colour, borderStrokeWidth: 2.5),
                        ],
                      ),
                      if (_corners.length == 2) PolylineLayer(polylines: [Polyline(points: _corners, color: colour, strokeWidth: 2.5)]),
                      StoreDots(stores: widget.stores),
                      CircleLayer(
                        circles: [
                          for (final (i, p) in _corners.indexed)
                            CircleMarker(point: p, radius: i == 0 ? 7 : 5, color: Colors.white, borderColor: colour, borderStrokeWidth: 2.5),
                        ],
                      ),
                    ],
                  ),
                ),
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

/// A map that reports plain clicks (pressed and let go without moving) with where they landed; drags still move it.
/// Watched with a Listener: inside a scrolling dialog the map's own tap handler never fires on the web. No double-click
/// zoom, so quick clicks are points, not zooms.
class ClickableMap extends StatefulWidget {
  const ClickableMap({super.key, required this.center, required this.onClick, required this.children, this.zoom = 15});
  final LatLng center;
  final double zoom;
  final ValueChanged<LatLng> onClick;
  final List<Widget> children;

  @override
  State<ClickableMap> createState() => _ClickableMapState();
}

class _ClickableMapState extends State<ClickableMap> {
  final _map = MapController();
  Offset? _down; // where the pointer went down

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: (e) => _down = e.localPosition,
        onPointerUp: (e) {
          final at = _down;
          _down = null;
          if (at != null && (e.localPosition - at).distance < 6) widget.onClick(_map.camera.screenOffsetToLatLng(e.localPosition));
        },
        child: FlutterMap(
          mapController: _map,
          options: MapOptions(
            initialCenter: widget.center,
            initialZoom: widget.zoom,
            interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate & ~InteractiveFlag.doubleTapZoom),
          ),
          children: [const MapTiles(app: 'in.vestra.console', ops: true), ...widget.children, const MapCredit()],
        ),
      );
}

/// The stores as small dots, to find your way on a drawing map.
class StoreDots extends StatelessWidget {
  const StoreDots({super.key, required this.stores});
  final List<Json> stores;

  @override
  Widget build(BuildContext context) => CircleLayer(
        circles: [
          for (final s in stores)
            if (s['lat'] != null)
              CircleMarker(
                point: LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble()),
                radius: 6,
                color: context.colors.accent,
                borderColor: Colors.white,
                borderStrokeWidth: 2,
              ),
        ],
      );
}
