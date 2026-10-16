import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'geohash.dart';
import 'hex.dart';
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

enum _Tool { move, paint, erase, lines, hexagons }

const _metricLabels = {
  _Metric.customers: 'Customers',
  _Metric.unserved: 'Not served yet',
  _Metric.orders: 'Orders (30 days)',
};

/// Brush widths in squares, with what that is on the ground.
const _brushes = {1: '150 m', 5: '750 m', 11: '1.6 km'};

/// Hexagon brush sizes, centre to corner in km, with their width on the ground.
final _hexBrushes = <double, String>{0.12: '240 m', 0.45: '900 m', 1.6: '3.2 km'};

/// Minutes to pack a bag before the rider leaves, and the rider's average speed in town.
const _packMin = 4.5;
const _riderKmh = 20.0;

/// How far around each customer counts as their area.
const _customerAreaM = 500.0;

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
  double _hexSize = 0.45;
  bool _adding = true; // lines and hexagons add squares, or cut them out
  List<LatLng> _points = []; // corners of the shape being drawn with straight lines
  LatLng? _hover;
  int _heatPrecision = 6;
  bool _hexagons = true;
  Set<Cell> _cells = {};
  bool _dirty = false;

  // Demand per precision 7 square.
  late Map<String, Json> _heat7;
  late Map<Cell, Json> _heatByCell;

  // Everywhere within 500 m of a customer, and its outline.
  late Set<Cell> _customerArea;
  late List<List<LatLng>> _customerOutline;
  bool _showCustomerArea = true;
  bool _showRiderReach = true;
  int _reachMin = 15;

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
    // Grow every square with a customer by 500 m in every direction.
    final wM = cellW * 111320 * math.cos(18.52 * math.pi / 180), hM = cellH * 110570;
    final di = (_customerAreaM / wM).ceil(), dj = (_customerAreaM / hM).ceil();
    final disk = [
      for (var x = -di; x <= di; x++)
        for (var y = -dj; y <= dj; y++)
          if (math.pow(x * wM, 2) + math.pow(y * hM, 2) <= _customerAreaM * _customerAreaM) (x, y),
    ];
    _customerArea = {
      for (final e in _heatByCell.entries)
        if ((e.value['customers'] as num) > 0)
          for (final (x, y) in disk) (e.key.$1 + x, e.key.$2 + y),
    };
    _customerOutline = cellOutline(_customerArea);
  }

  /// How far a rider gets in [_reachMin] minutes, after the bag is packed.
  double get _reachKm => math.max(0, (_reachMin - _packMin) / 60 * _riderKmh);

  /// Adds every customer area square that a rider reaches in time from the store.
  void _fillCustomerReach() {
    final at = _storeAt;
    if (at == null) return;
    final reach = _reachKm;
    final cells = [for (final c in _customerArea) if (km(cellCentre(c), at) <= reach) c];
    if (cells.isEmpty) {
      showNote(context, 'No customers within $_reachMin minutes of this store.');
      return;
    }
    setState(() {
      _cells = {..._cells, ...cells};
      _dirty = true;
    });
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

  void _setCells(Iterable<Cell> cells) {
    final next = {..._cells};
    _adding ? next.addAll(cells) : next.removeAll(cells);
    if (next.length != _cells.length) {
      setState(() {
        _cells = next;
        _dirty = true;
      });
    }
  }

  void _pointerDown(Offset screen) => switch (_tool) {
    _Tool.paint || _Tool.erase => _brushAt(screen),
    _Tool.hexagons => _hexAt(screen),
    _Tool.lines => _addPoint(screen),
    _Tool.move => null,
  };

  void _pointerDrag(Offset screen) => switch (_tool) {
    _Tool.paint || _Tool.erase => _brushAt(screen),
    _Tool.hexagons => _hexAt(screen),
    _ => null,
  };

  /// Fills the whole hexagon under the pointer: every square whose centre is inside it.
  void _hexAt(Offset screen) {
    final grid = HexGrid(_hexSize);
    final h = grid.hexAt(_map.camera.screenOffsetToLatLng(screen));
    final c = cellAt(grid.centre(h));
    final di = (_hexSize / (cellW * 111.32 * math.cos(18.52 * math.pi / 180))).ceil() + 1;
    final dj = (_hexSize / (cellH * 110.57)).ceil() + 1;
    _setCells([
      for (var i = c.$1 - di; i <= c.$1 + di; i++)
        for (var j = c.$2 - dj; j <= c.$2 + dj; j++)
          if (grid.hexAt(cellCentre((i, j))) == h) (i, j),
    ]);
  }

  /// Adds a corner to the straight-line shape. Clicking the first corner again closes it.
  void _addPoint(Offset screen) {
    if (_points.length >= 3 && (_map.camera.latLngToScreenOffset(_points.first) - screen).distance < 14) {
      _finishShape();
      return;
    }
    setState(() => _points = [..._points, _map.camera.screenOffsetToLatLng(screen)]);
  }

  void _finishShape() {
    final shape = _points;
    if (shape.length < 3) return;
    final lats = shape.map((p) => p.latitude), lngs = shape.map((p) => p.longitude);
    final lo = cellAt(LatLng(lats.reduce(math.min), lngs.reduce(math.min)));
    final hi = cellAt(LatLng(lats.reduce(math.max), lngs.reduce(math.max)));
    setState(() => _points = []);
    _setCells([
      for (var i = lo.$1; i <= hi.$1; i++)
        for (var j = lo.$2; j <= hi.$2; j++)
          if (_inside(cellCentre((i, j)), shape)) (i, j),
    ]);
  }

  static bool _inside(LatLng p, List<LatLng> shape) {
    var inside = false;
    for (var a = 0, b = shape.length - 1; a < shape.length; b = a++) {
      final pa = shape[a], pb = shape[b];
      if ((pa.latitude > p.latitude) != (pb.latitude > p.latitude) &&
          p.longitude <
              (pb.longitude - pa.longitude) * (p.latitude - pa.latitude) / (pb.latitude - pa.latitude) + pa.longitude) {
        inside = !inside;
      }
    }
    return inside;
  }

  /// Outlines of the hexagons in view, as a guide for the hexagon tool. Empty when there would be too many to see.
  List<Polygon> _hexGuide(Color colour) {
    final grid = HexGrid(_hexSize);
    final b = _map.camera.visibleBounds;
    final top = grid.hexAt(b.northWest).$2, bottom = grid.hexAt(b.southWest).$2;
    final out = <Polygon>[];
    for (var r = math.min(top, bottom) - 1; r <= math.max(top, bottom) + 1; r++) {
      final lat = grid.centre((0, r)).latitude;
      final q0 = grid.hexAt(LatLng(lat, b.west)).$1 - 1, q1 = grid.hexAt(LatLng(lat, b.east)).$1 + 1;
      for (var q = q0; q <= q1; q++) {
        out.add(Polygon(points: grid.corners((q, r)), color: Colors.transparent, borderColor: colour, borderStrokeWidth: 1));
        if (out.length > 2500) return [];
      }
    }
    return out;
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
    if (_hexagons) return _hexPolygons();
    final top = byCell.values.reduce(math.max);
    return [
      for (final e in byCell.entries)
        Polygon(points: ghSquare(e.key), color: _heatColour(math.sqrt(e.value / top)), borderStrokeWidth: 0),
    ];
  }

  /// Hexagon sizes (centre to corner) that match each zoom level's squares.
  static const _hexKm = {7: 0.12, 6: 0.45, 5: 1.6};

  List<Polygon> _hexPolygons() {
    // With the hexagon tool on, the heat uses the tool's hexagons so what you see is what you fill.
    final grid = HexGrid(_tool == _Tool.hexagons ? _hexSize : _hexKm[_heatPrecision]!);
    final byHex = <(int, int), num>{};
    for (final e in _heatByCell.entries) {
      final v = _value(e.value);
      if (v <= 0) continue;
      final h = grid.hexAt(cellCentre(e.key));
      byHex[h] = (byHex[h] ?? 0) + v;
    }
    final top = byHex.values.reduce(math.max);
    return [
      for (final e in byHex.entries)
        Polygon(
          points: grid.corners(e.key),
          color: _heatColour(math.sqrt(e.value / top)),
          borderColor: Colors.white.withValues(alpha: 0.55),
          borderStrokeWidth: 0.8,
        ),
    ];
  }

  static Color _heatColour(double t) =>
      Color.lerp(const Color(0xFFFFD166), const Color(0xFFD62246), t)!.withValues(alpha: 0.22 + 0.5 * t);

  void _onMove(MapCamera camera) {
    final p = camera.zoom >= 14.5 ? 7 : (camera.zoom >= 11.5 ? 6 : 5);
    // The hexagon guide lines follow the view, so redraw on every move while that tool is on.
    if (p != _heatPrecision || _tool == _Tool.hexagons) setState(() => _heatPrecision = p);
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
              onPointerDown: painting ? (e) => _pointerDown(e.localPosition) : null,
              onPointerMove: painting ? (e) => e.buttons != 0 ? _pointerDrag(e.localPosition) : null : null,
              onPointerHover: _tool == _Tool.lines || _tool == _Tool.hexagons
                  ? (e) => setState(() => _hover = _map.camera.screenOffsetToLatLng(e.localPosition))
                  : null,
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
                    if (_showCustomerArea)
                      PolylineLayer(
                        polylines: [
                          for (final run in _customerOutline)
                            Polyline(points: run, color: c.drone.withValues(alpha: 0.85), strokeWidth: 1.5),
                        ],
                      ),
                    if (_showRiderReach && at != null)
                      CircleLayer(
                        circles: [
                          CircleMarker(
                            point: at,
                            radius: _reachKm * 1000,
                            useRadiusInMeter: true,
                            color: c.ok.withValues(alpha: 0.06),
                            borderColor: c.ok,
                            borderStrokeWidth: 2.5,
                          ),
                        ],
                      ),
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
                    if (_tool == _Tool.hexagons) ...[
                      PolygonLayer(polygons: _hexGuide(c.ink.withValues(alpha: 0.25))),
                      if (_hover != null)
                        PolygonLayer(
                          polygons: [
                            Polygon(
                              points: HexGrid(_hexSize).corners(HexGrid(_hexSize).hexAt(_hover!)),
                              color: (_adding ? c.accent : c.danger).withValues(alpha: 0.2),
                              borderColor: _adding ? c.accent : c.danger,
                              borderStrokeWidth: 2,
                            ),
                          ],
                        ),
                    ],
                    if (_tool == _Tool.lines && _points.isNotEmpty) ...[
                      PolylineLayer(
                        polylines: [
                          Polyline(points: _points, color: _adding ? c.accent : c.danger, strokeWidth: 2.5),
                          if (_hover != null)
                            Polyline(
                              points: [_points.last, _hover!, if (_points.length >= 2) _points.first],
                              color: (_adding ? c.accent : c.danger).withValues(alpha: 0.6),
                              strokeWidth: 2,
                              pattern: StrokePattern.dashed(segments: const [6, 5]),
                            ),
                        ],
                      ),
                      CircleLayer(
                        circles: [
                          for (final (k, p) in _points.indexed)
                            CircleMarker(
                              point: p,
                              radius: k == 0 ? 7 : 5,
                              color: Colors.white,
                              borderColor: _adding ? c.accent : c.danger,
                              borderStrokeWidth: 2.5,
                            ),
                        ],
                      ),
                    ],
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
            Positioned(
              right: 12,
              top: 12,
              child: FilledButton.tonalIcon(
                style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
                onPressed: () => setState(() => _hexagons = !_hexagons),
                icon: Icon(_hexagons ? Icons.grid_view_rounded : Icons.hexagon_outlined, size: 18),
                label: Text(_hexagons ? 'Show squares' : 'Show hexagons'),
              ),
            ),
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
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: true, icon: Icon(Icons.hexagon_outlined), label: Text('Hexagons')),
              ButtonSegment(value: false, icon: Icon(Icons.grid_view_rounded), label: Text('Squares')),
            ],
            selected: {_hexagons},
            onSelectionChanged: (v) => setState(() => _hexagons = v.first),
          ),
          const SizedBox(height: 8),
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
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (tool, icon, label) in [
                (_Tool.move, Icons.pan_tool_outlined, 'Move'),
                (_Tool.paint, Icons.brush_rounded, 'Paint'),
                (_Tool.erase, Icons.auto_fix_normal_rounded, 'Erase'),
                (_Tool.lines, Icons.polyline_outlined, 'Straight lines'),
                (_Tool.hexagons, Icons.hexagon_outlined, 'Hexagons'),
              ])
                ChoiceChip(
                  avatar: Icon(icon, size: 18),
                  label: Text(label),
                  selected: _tool == tool,
                  onSelected: (_) => setState(() {
                    _tool = tool;
                    _points = [];
                    _hover = null;
                  }),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (_tool == _Tool.paint || _tool == _Tool.erase)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final b in _brushes.entries)
                  ChoiceChip(label: Text('Brush ${b.value}'), selected: _brush == b.key, onSelected: (_) => setState(() => _brush = b.key)),
              ],
            ),
          if (_tool == _Tool.lines || _tool == _Tool.hexagons)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                ChoiceChip(label: const Text('Add'), selected: _adding, onSelected: (_) => setState(() => _adding = true)),
                ChoiceChip(label: const Text('Cut out'), selected: !_adding, onSelected: (_) => setState(() => _adding = false)),
                if (_tool == _Tool.hexagons)
                  for (final h in _hexBrushes.entries)
                    ChoiceChip(label: Text(h.value), selected: _hexSize == h.key, onSelected: (_) => setState(() => _hexSize = h.key)),
              ],
            ),
          if (_tool != _Tool.move) ...[
            const SizedBox(height: 6),
            Text(
              switch (_tool) {
                _Tool.lines => 'Click to place corners. Click the first corner, or Finish, to fill the shape.',
                _Tool.hexagons => 'Click or drag to fill whole hexagons. Zoom in to see the grid.',
                _ => 'Drag over the map. Scroll to zoom; switch to Move to pan.',
              },
              style: context.text.bodySmall?.copyWith(color: c.muted),
            ),
          ],
          if (_tool == _Tool.lines && _points.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                FilledButton.tonal(
                  onPressed: _points.length >= 3 ? _finishShape : null,
                  child: Text('Finish (${_points.length} corners)'),
                ),
                const SizedBox(width: 6),
                TextButton(
                  onPressed: () => setState(() => _points = _points.sublist(0, _points.length - 1)),
                  child: const Text('Undo'),
                ),
                TextButton(onPressed: () => setState(() => _points = []), child: const Text('Cancel')),
              ],
            ),
          ],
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
          const SectionLabel('Rider reach and customer areas'),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text('Rider reach: ${_reachKm.toStringAsFixed(1)} km', style: TextStyle(color: c.ok)),
            subtitle: Text('Where a rider gets in $_reachMin min, packing included'),
            value: _showRiderReach,
            onChanged: (v) => setState(() => _showRiderReach = v),
          ),
          Wrap(
            spacing: 6,
            children: [
              for (final m in [10, 15, 20, 25])
                ChoiceChip(label: Text('$m min'), selected: _reachMin == m, onSelected: (_) => setState(() => _reachMin = m)),
            ],
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text('Customer areas: 500 m', style: TextStyle(color: c.drone)),
            subtitle: const Text('Everywhere within 500 m of a customer'),
            value: _showCustomerArea,
            onChanged: (v) => setState(() => _showCustomerArea = v),
          ),
          const SizedBox(height: 4),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
            onPressed: _fillCustomerReach,
            icon: const Icon(Icons.format_color_fill_rounded),
            label: const Text('Fill customers in rider reach'),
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
