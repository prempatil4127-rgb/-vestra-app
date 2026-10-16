import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'geohash.dart';
import 'ui.dart';

/// Coverage planner: a demand heatmap on map squares (geohash cells about 150 m wide), where ops paint the exact
/// streets each dark store delivers to and save them as a delivery zone.
class CoveragePage extends StatelessWidget {
  const CoveragePage({super.key});

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>, Json)>(
    load: () async => (
      asList(await api('list_stores')),
      asList(await api('ops_zones')),
      asJson(await api('ops_coverage_heat', {'p_precision': 7, 'p_days': 30})),
    ),
    builder: (context, data, reload) => _Planner(stores: data.$1, zones: data.$2, heat: data.$3, reload: reload),
  );
}

enum _Metric { customers, unserved, orders }

enum _Tool { move, paint, erase }

const _metricLabels = {
  _Metric.customers: 'Customers',
  _Metric.unserved: 'Not served yet',
  _Metric.orders: 'Orders (30 days)',
};

/// Brush widths in squares, with what that is on the ground.
const _brushes = {1: '150 m', 5: '750 m', 11: '1.6 km'};

/// Minutes to pack a bag before the rider leaves, and the rider's average speed in town.
const _packMin = 4.5;
const _riderKmh = 20.0;

class _Planner extends StatefulWidget {
  const _Planner({required this.stores, required this.zones, required this.heat, required this.reload});
  final List<Json> stores;
  final List<Json> zones;
  final Json heat;
  final Future<void> Function() reload;

  @override
  State<_Planner> createState() => _PlannerState();
}

class _PlannerState extends State<_Planner> {
  final _map = MapController();
  final _tiles = TileLayer(urlTemplate: mapTiles, userAgentPackageName: 'in.vestra.console');
  final _radius = TextEditingController(text: '3');

  String? _storeId;
  Json? _zone; // the saved zone being edited, or null for a new one
  _Metric _metric = _Metric.unserved;
  _Tool _tool = _Tool.move;
  int _brush = 5;
  int _heatPrecision = 6;
  Set<Cell> _cells = {};
  bool _dirty = false;

  // Demand per precision 7 square.
  late Map<String, Json> _heat7;
  late Map<Cell, Json> _heatByCell;

  @override
  void initState() {
    super.initState();
    _storeId = widget.stores.isEmpty ? null : widget.stores.first['id'] as String;
    _indexHeat();
  }

  @override
  void didUpdateWidget(_Planner old) {
    super.didUpdateWidget(old);
    _indexHeat();
  }

  @override
  void dispose() {
    _radius.dispose();
    super.dispose();
  }

  void _indexHeat() {
    _heat7 = {for (final c in asList(widget.heat['cells'])) c['gh'] as String: c};
    _heatByCell = {for (final e in _heat7.entries) ghCell(e.key): e.value};
  }

  Json? get _store => widget.stores.where((s) => s['id'] == _storeId).firstOrNull;
  LatLng? get _storeAt {
    final s = _store;
    return s == null || s['lat'] == null ? null : LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble());
  }

  List<Json> get _storeZones => widget.zones.where((z) => z['store_id'] == _storeId).toList();

  num _value(Json c) => switch (_metric) {
    _Metric.customers => c['customers'] as num,
    _Metric.unserved => c['unserved'] as num,
    _Metric.orders => c['orders'] as num,
  };

  // Painting ------------------------------------------------------------------

  void _brushAt(Offset screen) {
    final centre = cellAt(_map.camera.screenOffsetToLatLng(screen));
    final r = _brush ~/ 2;
    final next = {..._cells};
    for (var di = -r; di <= r; di++) {
      for (var dj = -r; dj <= r; dj++) {
        if (di * di + dj * dj > r * (r + 1)) continue;
        final cell = (centre.$1 + di, centre.$2 + dj);
        _tool == _Tool.paint ? next.add(cell) : next.remove(cell);
      }
    }
    if (next.length != _cells.length) {
      setState(() {
        _cells = next;
        _dirty = true;
      });
    }
  }

  void _fillCircle() {
    final at = _storeAt;
    final r = double.tryParse(_radius.text.trim());
    if (at == null || r == null || r <= 0 || r > 15) {
      showNote(context, 'Enter a radius between 0.1 and 15 km.');
      return;
    }
    final c = cellAt(at);
    final di = (r / (cellW * 111.32 * math.cos(at.latitude * math.pi / 180))).ceil() + 1;
    final dj = (r / (cellH * 110.57)).ceil() + 1;
    setState(() {
      _cells = {
        for (var i = c.$1 - di; i <= c.$1 + di; i++)
          for (var j = c.$2 - dj; j <= c.$2 + dj; j++)
            if (km(cellCentre((i, j)), at) <= r) (i, j),
      };
      _dirty = true;
    });
  }

  Future<void> _load(Json? zone) async {
    if (zone == null) {
      setState(() {
        _zone = null;
        _cells = {};
        _dirty = false;
      });
      return;
    }
    final cells = await attempt(context, () => api('ops_zone_cells', {'p_zone': zone['id']}));
    if (cells == null || !mounted) return;
    setState(() {
      _zone = zone;
      _cells = {for (final gh in asList(cells).cast<String>()) ghCell(gh)};
      _dirty = false;
    });
  }

  Future<void> _save({required bool asNew}) async {
    final z = asNew ? null : _zone;
    final name = TextEditingController(text: z?['name'] as String? ?? '');
    final fee = TextEditingController(text: z == null ? '29' : '${(z['delivery_fee'] as num) / 100}');
    final free = TextEditingController(text: z == null ? '999' : '${(z['free_delivery_above'] as num) / 100}');
    final eta = TextEditingController(text: '${z?['rider_eta_min'] ?? _suggestedEta}');
    final catalog = TextEditingController(text: '${z?['catalog_eta_min'] ?? 45}');
    var active = z?['is_active'] as bool? ?? true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: Text(z == null ? 'Save as a new zone for ${_store?['code']}' : 'Replace ${z['name']}'),
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(controller: name, decoration: const InputDecoration(labelText: 'Zone name, e.g. Viman Nagar')),
                const SizedBox(height: 10),
                TextField(controller: fee, decoration: const InputDecoration(labelText: 'Delivery fee (₹)')),
                const SizedBox(height: 10),
                TextField(controller: free, decoration: const InputDecoration(labelText: 'Free delivery above (₹)')),
                const SizedBox(height: 10),
                TextField(
                  controller: eta,
                  decoration: InputDecoration(
                    labelText: 'Express minutes',
                    helperText: 'Farthest door: about $_suggestedEta min, packing included.',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(controller: catalog, decoration: const InputDecoration(labelText: 'Full catalog minutes')),
                const SizedBox(height: 6),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Deliver here now'),
                  value: active,
                  onChanged: (v) => setDialog(() => active = v),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final saved = await attempt(
      context,
      () => api('ops_save_zone_cells', {
        'p': {
          'id': ?z?['id'],
          'store_id': _storeId,
          'name': name.text,
          'cells': [for (final c in _cells) cellGh(c)],
          'delivery_fee': paiseFrom(fee.text),
          'free_delivery_above': paiseFrom(free.text),
          'rider_eta_min': int.tryParse(eta.text),
          'catalog_eta_min': int.tryParse(catalog.text),
          'is_active': active,
        },
      }),
    );
    if (saved == null || !mounted) return;
    showNote(context, '${saved['name']} saved: ${saved['cells']} squares, ${saved['area_km2']} km².');
    setState(() {
      _zone = asJson(saved);
      _dirty = false;
    });
    await widget.reload();
  }

  // Numbers -------------------------------------------------------------------

  ({double km2, int customers, int unserved, int orders, double farthest, double inner}) get _stats {
    final at = _storeAt;
    var km2 = 0.0, farthest = 0.0;
    var customers = 0, unserved = 0, orders = 0, inner = 0;
    for (final c in _cells) {
      final p = cellCentre(c);
      km2 += cellKm2(p.latitude);
      final h = _heatByCell[c];
      if (h != null) {
        customers += h['customers'] as int;
        unserved += h['unserved'] as int;
        orders += h['orders'] as int;
      }
      if (at != null) {
        final d = km(p, at);
        farthest = math.max(farthest, d);
        if (d <= 3) inner++;
      }
    }
    return (
      km2: km2,
      customers: customers,
      unserved: unserved,
      orders: orders,
      farthest: farthest,
      inner: _cells.isEmpty ? 0 : inner / _cells.length,
    );
  }

  int get _suggestedEta => (_packMin + _stats.farthest / _riderKmh * 60).ceil();

  // Drawing -------------------------------------------------------------------

  List<Polygon> _heatPolygons() {
    final byCell = <String, num>{};
    for (final e in _heat7.entries) {
      final v = _value(e.value);
      if (v <= 0) continue;
      final key = e.key.substring(0, _heatPrecision);
      byCell[key] = (byCell[key] ?? 0) + v;
    }
    if (byCell.isEmpty) return [];
    final top = byCell.values.reduce(math.max);
    return [
      for (final e in byCell.entries)
        Polygon(points: ghSquare(e.key), color: _heatColour(math.sqrt(e.value / top)), borderStrokeWidth: 0),
    ];
  }

  static Color _heatColour(double t) =>
      Color.lerp(const Color(0xFFFFD166), const Color(0xFFD62246), t)!.withValues(alpha: 0.22 + 0.5 * t);

  void _onMove(MapCamera camera) {
    final p = camera.zoom >= 14.5 ? 7 : (camera.zoom >= 11.5 ? 6 : 5);
    if (p != _heatPrecision) setState(() => _heatPrecision = p);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (widget.stores.isEmpty) {
      return const PageFrame(title: 'Coverage planner', children: [Text('Add a store first (Stores page).')]);
    }
    final at = _storeAt;
    final stats = _stats;
    final pieces = cellPieces(_cells);
    final painting = _tool != _Tool.move;
    final map = SizedBox(
      height: 640,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Stack(
          children: [
            Listener(
              onPointerDown: painting ? (e) => _brushAt(e.localPosition) : null,
              onPointerMove: painting ? (e) => e.buttons != 0 ? _brushAt(e.localPosition) : null : null,
              child: MouseRegion(
                cursor: painting ? SystemMouseCursors.precise : MouseCursor.defer,
                child: FlutterMap(
                  mapController: _map,
                  options: MapOptions(
                    initialCenter: at ?? const LatLng(18.5204, 73.8567),
                    initialZoom: 12,
                    onPositionChanged: (camera, _) => _onMove(camera),
                    interactionOptions: InteractionOptions(
                      flags: painting
                          ? InteractiveFlag.scrollWheelZoom | InteractiveFlag.pinchZoom
                          : InteractiveFlag.all & ~InteractiveFlag.rotate,
                    ),
                  ),
                  children: [
                    _tiles,
                    PolygonLayer(polygons: _heatPolygons()),
                    PolygonLayer(
                      polygons: [
                        for (final z in widget.zones)
                          if (z['id'] != _zone?['id'])
                            Polygon(
                              points: _ring(z),
                              color: Colors.transparent,
                              borderColor: (z['store_id'] == _storeId ? c.accent : c.muted).withValues(alpha: 0.8),
                              borderStrokeWidth: 1.5,
                              pattern: StrokePattern.dashed(segments: const [8, 6]),
                            ),
                      ],
                    ),
                    PolygonLayer(
                      polygons: [
                        for (final gh in ghCompress(_cells.map(cellGh)))
                          Polygon(points: ghSquare(gh), color: c.accent.withValues(alpha: 0.28), borderStrokeWidth: 0),
                      ],
                    ),
                    PolylineLayer(
                      polylines: [
                        for (final run in cellOutline(_cells))
                          Polyline(points: run, color: pieces > 1 ? c.danger : c.accent, strokeWidth: 2.5),
                      ],
                    ),
                    MarkerLayer(
                      markers: [
                        for (final s in widget.stores)
                          if (s['lat'] != null)
                            Marker(
                              point: LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble()),
                              width: 34,
                              height: 34,
                              child: Tooltip(
                                message: '${s['code']} · ${s['name']}',
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: s['id'] == _storeId ? c.accent : c.muted,
                                    shape: BoxShape.circle,
                                    border: Border.all(color: Colors.white, width: 2),
                                  ),
                                  child: const Icon(Icons.store_rounded, size: 18, color: Colors.white),
                                ),
                              ),
                            ),
                      ],
                    ),
                    const SimpleAttributionWidget(source: Text('OpenStreetMap contributors')),
                  ],
                ),
              ),
            ),
            Positioned(left: 12, top: 12, child: _legend(context)),
          ],
        ),
      ),
    );

    final panel = _panel(context, stats, pieces);
    return PageFrame(
      title: 'Coverage planner',
      subtitle:
          'See where demand is, then paint the squares each dark store delivers to. Each square is about 150 m '
          'across. Saving turns the painted area into that store\'s delivery zone.',
      children: [
        LayoutBuilder(
          builder: (context, box) => box.maxWidth >= 1000
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: map),
                    const SizedBox(width: 16),
                    SizedBox(width: 330, child: panel),
                  ],
                )
              : Column(children: [map, const SizedBox(height: 16), panel]),
        ),
      ],
    );
  }

  List<LatLng> _ring(Json z) => [
    for (final p in (asJson(z['area'])['coordinates'] as List).first as List)
      LatLng(((p as List)[1] as num).toDouble(), (p[0] as num).toDouble()),
  ];

  Widget _legend(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(color: context.colors.surface.withValues(alpha: 0.92), borderRadius: BorderRadius.circular(10)),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(_metricLabels[_metric]!, style: context.text.labelSmall),
        const SizedBox(width: 10),
        Text('few', style: context.text.bodySmall),
        const SizedBox(width: 4),
        for (final t in [0.15, 0.4, 0.65, 1.0])
          Container(width: 16, height: 10, color: _heatColour(t)),
        const SizedBox(width: 4),
        Text('many', style: context.text.bodySmall),
      ],
    ),
  );

  Widget _panel(BuildContext context, ({double km2, int customers, int unserved, int orders, double farthest, double inner}) s,
      int pieces) {
    final c = context.colors;
    final zones = _storeZones;
    Widget row(String label, String value, {Color? tone}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(child: Text(label, style: context.text.bodyMedium?.copyWith(color: c.muted))),
          Text(value, style: mono(context, weight: FontWeight.w600, color: tone)),
        ],
      ),
    );
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            initialValue: _storeId,
            decoration: const InputDecoration(labelText: 'Dark store'),
            items: [
              for (final s in widget.stores)
                DropdownMenuItem(value: s['id'] as String, child: Text('${s['code']} · ${s['name']}')),
            ],
            onChanged: (v) {
              setState(() {
                _storeId = v;
                _zone = null;
                _cells = {};
                _dirty = false;
              });
              final at = _storeAt;
              if (at != null) _map.move(at, 12);
            },
          ),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            key: ValueKey('$_storeId|${_zone?['id']}'),
            initialValue: _zone?['id'] as String? ?? '',
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Zone'),
            items: [
              const DropdownMenuItem(value: '', child: Text('New zone')),
              for (final z in zones)
                DropdownMenuItem(value: z['id'] as String, child: Text('${z['name']} · ${z['area_km2']} km²', overflow: TextOverflow.ellipsis)),
            ],
            onChanged: (v) => _load(zones.where((z) => z['id'] == v).firstOrNull),
          ),
          const SizedBox(height: 18),
          const SectionLabel('Heatmap'),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final m in _Metric.values)
                ChoiceChip(label: Text(_metricLabels[m]!), selected: _metric == m, onSelected: (_) => setState(() => _metric = m)),
            ],
          ),
          const SizedBox(height: 18),
          const SectionLabel('Draw'),
          const SizedBox(height: 6),
          SegmentedButton<_Tool>(
            segments: const [
              ButtonSegment(value: _Tool.move, icon: Icon(Icons.pan_tool_outlined), label: Text('Move')),
              ButtonSegment(value: _Tool.paint, icon: Icon(Icons.brush_rounded), label: Text('Paint')),
              ButtonSegment(value: _Tool.erase, icon: Icon(Icons.auto_fix_normal_rounded), label: Text('Erase')),
            ],
            selected: {_tool},
            onSelectionChanged: (v) => setState(() => _tool = v.first),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            children: [
              for (final b in _brushes.entries)
                ChoiceChip(label: Text('Brush ${b.value}'), selected: _brush == b.key, onSelected: (_) => setState(() => _brush = b.key)),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              SizedBox(
                width: 110,
                child: TextField(
                  controller: _radius,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
                  decoration: const InputDecoration(labelText: 'Radius', suffixText: 'km'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
                  onPressed: _fillCircle,
                  child: const Text('Fill circle'),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                tooltip: 'Clear',
                onPressed: _cells.isEmpty ? null : () => setState(() {
                  _cells = {};
                  _dirty = true;
                }),
                icon: const Icon(Icons.layers_clear_outlined),
              ),
            ],
          ),
          const SizedBox(height: 18),
          const SectionLabel('Painted area'),
          const SizedBox(height: 6),
          row('Squares', '${_cells.length}'),
          row('Area', '${s.km2.toStringAsFixed(1)} km²'),
          row('Customers inside', '${s.customers}'),
          row('Newly served', '${s.unserved}', tone: s.unserved > 0 ? c.ok : null),
          row('Orders, last 30 days', '${s.orders}'),
          row('Farthest door', _cells.isEmpty ? '—' : '${s.farthest.toStringAsFixed(1)} km'),
          row('Express time needed', _cells.isEmpty ? '—' : '$_suggestedEta min', tone: _suggestedEta > 15 ? c.warn : null),
          row('Inside 3 km', '${(s.inner * 100).round()}%'),
          if (pieces > 1)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'The area is in $pieces separate pieces. Join them, or save each piece as its own zone.',
                style: context.text.bodySmall?.copyWith(color: c.danger),
              ),
            ),
          const SizedBox(height: 16),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 46)),
            onPressed: _cells.isEmpty || pieces > 1 || (_zone != null && !_dirty) ? null : () => _save(asNew: _zone == null),
            icon: const Icon(Icons.check_rounded),
            label: Text(_zone == null ? 'Save as new zone' : 'Save changes'),
          ),
          if (_zone != null) ...[
            const SizedBox(height: 6),
            TextButton(
              onPressed: _cells.isEmpty || pieces > 1 ? null : () => _save(asNew: true),
              child: const Text('Save as a new zone instead'),
            ),
          ],
        ],
      ),
    );
  }
}
