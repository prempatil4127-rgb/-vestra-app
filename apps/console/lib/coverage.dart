import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:h3_flutter/h3_flutter.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'h3_area.dart';
import 'ui.dart';

/// Coverage planner: a demand heatmap on H3 hexagons (about 0.7 km² each, or 0.1 km² zoomed in), where ops paint the
/// hexagons each dark store delivers to and save them as a delivery zone. Ride-time rings around a store come from
/// Mapbox Isochrone, only when asked for.
class CoveragePage extends StatelessWidget {
  const CoveragePage({super.key});

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>, List<Json>, H3, Json)>(
    load: () async => (
      asList(await api('list_stores')),
      asList(await api('ops_zones')),
      asList(await api('ops_heat_points', {'p_days': 30})),
      await h3Ready,
      // Settings, for the night zone line; the planner works without them.
      {for (final r in asList(await api('ops_config').catchError((_) => const []))) r['key'] as String: r['value']},
    ),
    builder: (context, data, reload) =>
        _Planner(stores: data.$1, zones: data.$2, points: data.$3, h3: data.$4, config: data.$5, reload: reload),
  );
}

/// "23:00" as "11 PM", "06:30" as "6:30 AM".
String _clock12(String hhmm) {
  final parts = hhmm.split(':');
  final h = int.tryParse(parts.first) ?? 0, m = parts.length > 1 ? parts[1] : '00';
  return '${h % 12 == 0 ? 12 : h % 12}${m == '00' ? '' : ':$m'} ${h < 12 ? 'AM' : 'PM'}';
}

enum _Metric { customers, unserved, orders }

enum _Tool { move, paint, erase, lines }

const _metricLabels = {_Metric.customers: 'Customers', _Metric.unserved: 'Not served yet', _Metric.orders: 'Orders (30 days)'};

/// Hexagon sizes: H3 resolution and what one is on the ground.
const _resolutions = {8: '0.7 km²', 9: '0.1 km²'};

/// Brush sizes: rings of hexagons around the one under the pointer.
const _brushes = {0: '1 hexagon', 1: '7', 2: '19'};

/// Minutes to pack a bag before the rider leaves, and the rider's average speed in town.
const _packMin = 4.5;
const _riderKmh = 20.0;

/// How far around each customer counts as their area.
const _customerAreaKm = 0.5;

/// Ride-time ring minutes asked from Mapbox, and their colours on the map.
const _ringMinutes = [8, 10, 12];
const _ringColours = [Color(0xFF2EC4B6), Color(0xFFFFB703), Color(0xFFE63946)];

class _Planner extends StatefulWidget {
  const _Planner(
      {required this.stores, required this.zones, required this.points, required this.h3, required this.config, required this.reload});
  final List<Json> stores;
  final List<Json> zones;
  final List<Json> points;
  final H3 h3;
  final Json config;
  final Future<void> Function() reload;

  @override
  State<_Planner> createState() => _PlannerState();
}

/// One ride-time ring being edited: its minutes, area, and the extra fee (₹) and minutes typed for it.
typedef _Ring = ({int minutes, Json area, TextEditingController fee, TextEditingController eta});

class _PlannerState extends State<_Planner> {
  final _map = MapController();
  final _tiles = const MapTiles(app: 'in.vestra.console', ops: true);
  final _radius = TextEditingController(text: '3');

  H3 get h3 => widget.h3;
  String? _storeId;
  Json? _zone; // the saved zone being edited, or null for a new one
  _Metric _metric = _Metric.unserved;
  _Tool _tool = _Tool.move;
  int _res = 8;
  int _brush = 0;
  bool _adding = true; // lines add hexagons, or cut them out
  List<LatLng> _points = []; // corners of the shape being drawn with straight lines
  LatLng? _hover;
  Set<String> _cells = {};
  bool _dirty = false;
  bool _showCustomerArea = true;
  bool _showRiderReach = true;
  int _reachMin = 15;
  String _profile = 'cycling';
  List<_Ring> _rings = [];
  bool _ringsDirty = false;

  // Heat per hexagon at [_res]: customers, not served yet, orders.
  late Map<String, (num, num, num)> _heat;
  late Set<String> _customerArea;
  late List<List<List<LatLng>>> _customerOutline;

  @override
  void initState() {
    super.initState();
    _storeId = widget.stores.isEmpty ? null : widget.stores.first['id'] as String;
    _indexHeat();
    _loadRings();
  }

  @override
  void didUpdateWidget(_Planner old) {
    super.didUpdateWidget(old);
    _indexHeat();
  }

  @override
  void dispose() {
    _radius.dispose();
    _disposeRings(_rings);
    super.dispose();
  }

  void _indexHeat() {
    final heat = <String, (num, num, num)>{};
    for (final p in widget.points) {
      final cell = cellAt(h3, LatLng((p['lat'] as num).toDouble(), (p['lng'] as num).toDouble()), _res);
      final w = (p['w'] as num?) ?? 1;
      final (a, u, o) = heat[cell] ?? (0, 0, 0);
      heat[cell] = switch (p['kind']) {
        'address' => (a + w, u, o),
        'outside' => (a, u + w, o),
        'order' => (a, u, o + w),
        _ => (a, u, o),
      };
    }
    _heat = heat;
    // Grow every hexagon with a customer by 500 m: rings of neighbours, as many as span 500 m.
    final step = h3.getHexagonEdgeLengthAvg(_res, H3MetricUnits.km) * math.sqrt(3);
    final k = (_customerAreaKm / step).ceil();
    _customerArea = {
      for (final e in heat.entries)
        if (e.value.$1 > 0)
          for (final c in h3.gridDisk(cellOf(e.key), k)) cellId(c),
    };
    _customerOutline = _customerArea.isEmpty ? const [] : cellPieces(h3, _customerArea);
  }

  num _value((num, num, num) h) => switch (_metric) {
    _Metric.customers => h.$1,
    _Metric.unserved => h.$2,
    _Metric.orders => h.$3,
  };

  /// How far a rider gets in [_reachMin] minutes, after the bag is packed.
  double get _reachKm => math.max(0, (_reachMin - _packMin) / 60 * _riderKmh);

  Json? get _store => widget.stores.where((s) => s['id'] == _storeId).firstOrNull;
  LatLng? get _storeAt {
    final s = _store;
    return s == null || s['lat'] == null ? null : LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble());
  }

  List<Json> get _storeZones => widget.zones.where((z) => z['store_id'] == _storeId).toList();

  // Painting ------------------------------------------------------------------

  void _change(Set<String> next) {
    if (next.length == _cells.length && next.containsAll(_cells)) return;
    setState(() {
      _cells = next;
      _dirty = true;
    });
  }

  void _brushAt(Offset screen) {
    final centre = h3.geoToCell(toGeo(_map.camera.screenOffsetToLatLng(screen)), _res);
    final under = [for (final c in h3.gridDisk(centre, _brush)) cellId(c)];
    // The cascade needs its brackets: unbracketed it would apply to the whole condition and erase while painting.
    _change(_tool == _Tool.paint ? {..._cells, ...under} : ({..._cells}..removeAll(under)));
  }

  void _setCells(Iterable<String> cells) => _change(_adding ? {..._cells, ...cells} : ({..._cells}..removeAll(cells)));

  void _pointerDown(Offset screen) => switch (_tool) {
    _Tool.paint || _Tool.erase => _brushAt(screen),
    _Tool.lines => _addPoint(screen),
    _Tool.move => null,
  };

  void _pointerDrag(Offset screen) {
    if (_tool == _Tool.paint || _tool == _Tool.erase) _brushAt(screen);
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
    setState(() => _points = []);
    _setCells([for (final c in h3.polygonToCells(perimeter: [for (final p in shape) toGeo(p)], resolution: _res)) cellId(c)]);
  }

  void _fillCircle() {
    final at = _storeAt;
    final r = double.tryParse(_radius.text.trim());
    if (at == null || r == null || r <= 0 || r > 15) {
      showNote(context, 'Enter a radius between 0.1 and 15 km.');
      return;
    }
    _change({for (final c in h3.polygonToCells(perimeter: [for (final p in circle(at, r)) toGeo(p)], resolution: _res)) cellId(c)});
  }

  /// Adds every customer-area hexagon a rider reaches in time from the store.
  void _fillCustomerReach() {
    final at = _storeAt;
    if (at == null) return;
    final cells = [for (final c in _customerArea) if (km(cellMiddle(h3, c), at) <= _reachKm) c];
    if (cells.isEmpty) {
      showNote(context, 'No customers within $_reachMin minutes of this store.');
      return;
    }
    _change({..._cells, ...cells});
  }

  /// Bigger or smaller hexagons: the painted area is kept, redrawn in the new size.
  void _setRes(int res) {
    if (res == _res) return;
    final area = _cells.isEmpty ? null : geoJson(cellPieces(h3, _cells));
    setState(() {
      _res = res;
      if (area != null) _cells = cellsIn(h3, area, res);
      _indexHeat();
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
    final saved = await attempt(context, () => api('ops_zone_cells', {'p_zone': zone['id']}));
    if (!mounted) return;
    final hexes = [for (final c in saved is Map ? saved['h3'] as List? ?? const [] : const []) '$c'];
    setState(() {
      _zone = zone;
      if (hexes.isNotEmpty) {
        final res = h3.getResolution(cellOf(hexes.first));
        if (res != _res) {
          _res = res;
          _indexHeat();
        }
        _cells = hexes.toSet();
      } else {
        // A zone drawn before hexagons: its area, converted to hexagons.
        _cells = cellsIn(h3, asJson(zone['area']), _res);
      }
      _dirty = hexes.isEmpty;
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
      () => api('ops_save_zone_hex', {
        'p': {
          'zone_id': ?z?['id'],
          'store_id': _storeId,
          'name': name.text,
          'h3': _cells.toList(),
          'area': geoJson(cellPieces(h3, _cells)),
          'delivery_fee': paiseFrom(fee.text),
          'free_delivery_above': paiseFrom(free.text),
          'rider_eta_min': int.tryParse(eta.text),
          'catalog_eta_min': int.tryParse(catalog.text),
          'is_active': active,
        },
      }),
    );
    if (saved == null || !mounted) return;
    final s = asJson(saved);
    showNote(context, '${s['name'] ?? 'Zone'} saved: ${_cells.length} hexagons.');
    setState(() {
      _zone = s;
      _dirty = false;
    });
    await widget.reload();
  }

  // Ride-time rings --------------------------------------------------------------

  void _disposeRings(List<_Ring> rings) {
    for (final r in rings) {
      r.fee.dispose();
      r.eta.dispose();
    }
  }

  _Ring _ring(int minutes, Json area, num fee, num eta) => (
    minutes: minutes,
    area: area,
    fee: TextEditingController(text: '${fee / 100}'),
    eta: TextEditingController(text: '$eta'),
  );

  void _setRings(List<_Ring> rings, {required bool dirty}) {
    final old = _rings;
    setState(() {
      _rings = rings;
      _ringsDirty = dirty;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _disposeRings(old));
  }

  Future<void> _loadRings() async {
    final store = _storeId;
    if (store == null) return;
    try {
      final rings = asList(await api('ops_store_rings', {'p_store': store}));
      if (!mounted || store != _storeId) return;
      _setRings([
        for (final r in rings)
          _ring((r['minutes'] as num).toInt(), asJson(r['area']), (r['fee_add'] as num?) ?? 0, (r['eta_add'] as num?) ?? 0),
      ], dirty: false);
    } catch (_) {
      // No rings saved (or not available yet): the button below asks Mapbox for them.
    }
  }

  /// Asks Mapbox for the store's ride-time rings. Fees and minutes already typed for the same minutes are kept.
  Future<void> _askRings() async {
    final at = _storeAt;
    if (at == null) return;
    final got = await attempt(context, () => isochrones(at, _ringMinutes, profile: _profile));
    if (got == null || !mounted) return;
    final typed = {for (final r in _rings) r.minutes: r};
    _setRings([
      for (final (minutes, area) in got)
        _ring(minutes, area, paiseFrom(typed[minutes]?.fee.text ?? '') ?? 0, int.tryParse(typed[minutes]?.eta.text ?? '') ?? 0),
    ], dirty: true);
  }

  Future<void> _saveRings() async {
    final ok = await attempt(
      context,
      () => api('ops_save_store_rings', {
        'p_store': _storeId,
        'p_rings': [
          for (final r in _rings)
            {'minutes': r.minutes, 'area': r.area, 'fee_add': paiseFrom(r.fee.text) ?? 0, 'eta_add': int.tryParse(r.eta.text.trim()) ?? 0},
        ],
      }),
    );
    if (ok == null || !mounted) return;
    setState(() => _ringsDirty = false);
    showNote(context, 'Ride-time rings saved for ${_store?['code']}.');
  }

  // Numbers -------------------------------------------------------------------

  ({double km2, num customers, num unserved, num orders, double farthest, double inner}) get _stats {
    final at = _storeAt;
    var farthest = 0.0;
    num customers = 0, unserved = 0, orders = 0;
    var inner = 0;
    for (final c in _cells) {
      final h = _heat[c];
      if (h != null) {
        customers += h.$1;
        unserved += h.$2;
        orders += h.$3;
      }
      if (at != null) {
        final d = km(cellMiddle(h3, c), at);
        farthest = math.max(farthest, d);
        if (d <= 3) inner++;
      }
    }
    return (
      km2: _cells.length * h3.getHexagonAreaAvg(_res, H3MetricUnits.km),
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
    final values = {for (final e in _heat.entries) e.key: _value(e.value)}..removeWhere((_, v) => v <= 0);
    if (values.isEmpty) return [];
    final top = values.values.reduce(math.max);
    return [
      for (final e in values.entries)
        Polygon(
          points: cellCorners(h3, e.key),
          color: _heatColour(math.sqrt(e.value / top)),
          borderColor: Colors.white.withValues(alpha: 0.55),
          borderStrokeWidth: 0.8,
        ),
    ];
  }

  static Color _heatColour(double t) =>
      Color.lerp(const Color(0xFFFFD166), const Color(0xFFD62246), t)!.withValues(alpha: 0.22 + 0.5 * t);

  List<Polyline> _outline(List<List<List<LatLng>>> pieces, Color colour, double width) => [
    for (final piece in pieces)
      for (final ring in piece) Polyline(points: [...ring, if (ring.isNotEmpty) ring.first], color: colour, strokeWidth: width),
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (widget.stores.isEmpty) {
      return const PageFrame(title: 'Coverage planner', children: [Text('Add a store first (Stores page).')]);
    }
    final at = _storeAt;
    final stats = _stats;
    final painted = _cells.isEmpty ? <List<List<LatLng>>>[] : cellPieces(h3, _cells);
    final pieces = painted.length;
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
              onPointerHover: painting ? (e) => setState(() => _hover = _map.camera.screenOffsetToLatLng(e.localPosition)) : null,
              child: MouseRegion(
                cursor: painting ? SystemMouseCursors.precise : MouseCursor.defer,
                child: FlutterMap(
                  mapController: _map,
                  options: MapOptions(
                    initialCenter: at ?? const LatLng(18.5204, 73.8567),
                    initialZoom: 12,
                    interactionOptions: InteractionOptions(
                      flags: painting
                          ? InteractiveFlag.scrollWheelZoom | InteractiveFlag.pinchZoom
                          : InteractiveFlag.all & ~InteractiveFlag.rotate,
                    ),
                  ),
                  children: [
                    _tiles,
                    PolygonLayer(polygons: _heatPolygons()),
                    if (_showCustomerArea) PolylineLayer(polylines: _outline(_customerOutline, c.drone.withValues(alpha: 0.85), 1.5)),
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
                        for (final (i, r) in _rings.indexed)
                          for (final piece in geoPieces(r.area))
                            Polygon(
                              points: piece.first,
                              holePointsList: piece.skip(1).toList(),
                              color: _ringColours[i % 3].withValues(alpha: 0.06),
                              borderColor: _ringColours[i % 3],
                              borderStrokeWidth: 2,
                            ),
                      ],
                    ),
                    PolygonLayer(
                      polygons: [
                        for (final z in widget.zones)
                          if (z['id'] != _zone?['id'])
                            for (final piece in geoPieces(asJson(z['area'] ?? {})))
                              Polygon(
                                points: piece.first,
                                color: Colors.transparent,
                                borderColor: (z['store_id'] == _storeId ? c.accent : c.muted).withValues(alpha: 0.8),
                                borderStrokeWidth: 1.5,
                                pattern: StrokePattern.dashed(segments: const [8, 6]),
                              ),
                      ],
                    ),
                    PolygonLayer(
                      polygons: [
                        for (final cell in _cells) Polygon(points: cellCorners(h3, cell), color: c.accent.withValues(alpha: 0.28), borderStrokeWidth: 0),
                      ],
                    ),
                    PolylineLayer(polylines: _outline(painted, pieces > 1 ? c.danger : c.accent, 2.5)),
                    if ((_tool == _Tool.paint || _tool == _Tool.erase) && _hover != null)
                      PolygonLayer(
                        polygons: [
                          for (final cell in h3.gridDisk(h3.geoToCell(toGeo(_hover!), _res), _brush))
                            Polygon(
                              points: cellCorners(h3, cellId(cell)),
                              color: (_tool == _Tool.paint ? c.accent : c.danger).withValues(alpha: 0.2),
                              borderColor: _tool == _Tool.paint ? c.accent : c.danger,
                              borderStrokeWidth: 1.5,
                            ),
                        ],
                      ),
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
                    const MapCredit(),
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
          'See where demand is, then paint the hexagons each dark store delivers to. Saving turns the painted area into '
          'that store\'s delivery zone. Zones drawn before hexagons open converted to hexagons.',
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
        for (final t in [0.15, 0.4, 0.65, 1.0]) Container(width: 16, height: 10, color: _heatColour(t)),
        const SizedBox(width: 4),
        Text('many', style: context.text.bodySmall),
      ],
    ),
  );

  Widget _panel(
    BuildContext context,
    ({double km2, num customers, num unserved, num orders, double farthest, double inner}) s,
    int pieces,
  ) {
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
    Widget chips<T>(Map<T, String> options, T selected, ValueChanged<T> pick) => Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final o in options.entries) ChoiceChip(label: Text(o.value), selected: selected == o.key, onSelected: (_) => pick(o.key)),
      ],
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
              for (final s in widget.stores) DropdownMenuItem(value: s['id'] as String, child: Text('${s['code']} · ${s['name']}')),
            ],
            onChanged: (v) {
              setState(() {
                _storeId = v;
                _zone = null;
                _cells = {};
                _dirty = false;
              });
              _setRings([], dirty: false);
              _loadRings();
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
          chips(_metricLabels, _metric, (m) => setState(() => _metric = m)),
          const SizedBox(height: 8),
          Text('Hexagon size', style: context.text.bodySmall?.copyWith(color: c.muted)),
          const SizedBox(height: 4),
          chips(_resolutions, _res, _setRes),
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
          if (_tool == _Tool.paint || _tool == _Tool.erase) chips(_brushes, _brush, (b) => setState(() => _brush = b)),
          if (_tool == _Tool.lines) chips({true: 'Add', false: 'Cut out'}, _adding, (a) => setState(() => _adding = a)),
          if (_tool != _Tool.move) ...[
            const SizedBox(height: 6),
            Text(
              _tool == _Tool.lines
                  ? 'Click to place corners. Click the first corner, or Finish, to fill the shape with hexagons.'
                  : 'Click or drag over the map. Scroll to zoom; switch to Move to pan.',
              style: context.text.bodySmall?.copyWith(color: c.muted),
            ),
          ],
          if (_tool == _Tool.lines && _points.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                FilledButton.tonal(onPressed: _points.length >= 3 ? _finishShape : null, child: Text('Finish (${_points.length} corners)')),
                const SizedBox(width: 6),
                TextButton(onPressed: () => setState(() => _points = _points.sublist(0, _points.length - 1)), child: const Text('Undo')),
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
              IconButton(tooltip: 'Clear', onPressed: _cells.isEmpty ? null : () => _change({}), icon: const Icon(Icons.layers_clear_outlined)),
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
          chips({for (final m in [10, 15, 20, 25]) m: '$m min'}, _reachMin, (m) => setState(() => _reachMin = m)),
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
          const SectionLabel('Ride-time rings'),
          const SizedBox(height: 6),
          Text(
            'How far a rider gets from the store in 8, 10 and 12 minutes by road. Each ring can add a fee and minutes '
            'for the doors in it.',
            style: context.text.bodySmall?.copyWith(color: c.muted),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              chips({'cycling': 'Bike', 'driving': 'Car'}, _profile, (p) => setState(() => _profile = p)),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
                  onPressed: _storeAt == null ? null : _askRings,
                  child: Text(_rings.isEmpty ? 'Ride-time rings' : 'Ask again'),
                ),
              ),
            ],
          ),
          for (final (i, r) in _rings.indexed)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  Icon(Icons.circle, size: 12, color: _ringColours[i % 3]),
                  const SizedBox(width: 6),
                  SizedBox(width: 54, child: Text('${r.minutes} min', style: mono(context, weight: FontWeight.w600))),
                  Expanded(
                    child: TextField(
                      controller: r.fee,
                      onChanged: (_) => setState(() => _ringsDirty = true),
                      decoration: const InputDecoration(labelText: 'Fee +₹', isDense: true),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: TextField(
                      controller: r.eta,
                      onChanged: (_) => setState(() => _ringsDirty = true),
                      decoration: const InputDecoration(labelText: 'Time +min', isDense: true),
                    ),
                  ),
                ],
              ),
            ),
          if (_rings.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Night zone ${_clock12('${widget.config['night_from'] ?? '23:00'}')}–${_clock12('${widget.config['night_to'] ?? '06:00'}')}: '
              'only the ${widget.config['night_ring_min'] ?? 8}-min ring is served',
              style: context.text.bodySmall?.copyWith(color: c.muted),
            ),
            const SizedBox(height: 8),
            FilledButton.tonal(onPressed: _ringsDirty ? _saveRings : null, child: const Text('Save rings')),
          ],
          const SizedBox(height: 18),
          const SectionLabel('Painted area'),
          const SizedBox(height: 6),
          row('Hexagons', '${_cells.length}'),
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
            TextButton(onPressed: _cells.isEmpty || pieces > 1 ? null : () => _save(asNew: true), child: const Text('Save as a new zone instead')),
          ],
        ],
      ),
    );
  }
}
