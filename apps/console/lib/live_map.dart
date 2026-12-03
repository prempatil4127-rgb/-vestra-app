import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:h3_flutter/h3_flutter.dart' show H3;
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

import 'h3_area.dart';
import 'map3d.dart';
import 'special_areas.dart' show specialKinds;

// The live map: every store, rider and order waiting for a rider, right now, refreshed every 10 seconds. Riders glide
// between refreshes. Click a rider for their trip and the road to their next drop. Layers: zones, ride-time rings,
// special areas, societies, demand, and Mapbox's live traffic. "3D" swaps in Mapbox's 3D buildings (map3d.dart).

LatLng _at(Json j) => LatLng((j['lat'] as num).toDouble(), (j['lng'] as num).toDouble());

enum _Layer { zones, rings, areas, societies, heat, traffic }

const _layerNames = {
  _Layer.zones: 'Zones',
  _Layer.rings: 'Ride-time rings',
  _Layer.areas: 'Special areas',
  _Layer.societies: 'Societies',
  _Layer.heat: 'Demand',
  _Layer.traffic: 'Traffic',
};

class LiveMapPage extends StatefulWidget {
  const LiveMapPage({super.key});

  @override
  State<LiveMapPage> createState() => _LiveMapPageState();
}

class _LiveMapPageState extends State<LiveMapPage> {
  Json? _live;
  Object? _error;
  Timer? _poll;
  String? _store; // null: every store
  String? _selected; // a rider's id
  final _on = <_Layer>{_Layer.zones};
  final _roads = RoadPlanner(); // the selected rider's road to their next drop, only theirs
  // Layer data, asked for the first time a layer is switched on and kept for the visit.
  final _layers = <String, Future<Object?>>{};
  final _map = MapController();
  bool _centred = false; // moved to the first store once the map's data came in
  bool _threeD = false; // Mapbox GL's 3D buildings instead of the flat map (stores and riders only)

  @override
  void initState() {
    super.initState();
    _roads.addListener(_changed);
    _load();
    _poll = Timer.periodic(const Duration(seconds: 10), (_) => _load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _roads.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    try {
      final live = asJson(await api('ops_live_map', {'p_store': _store}));
      if (!mounted) return;
      setState(() {
        _live = live;
        _error = null;
      });
      final store = asList(live['stores']).where((s) => s['lat'] != null).firstOrNull;
      if (!_centred && store != null) {
        try {
          _map.move(_at(store), 13);
          _centred = true;
        } catch (_) {
          // The map isn't drawn yet: try again on the next refresh.
        }
      }
      _planRoad();
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  Json? get _rider => asList(_live?['riders']).where((r) => r['id'] == _selected).firstOrNull;

  /// The next drop still to deliver on a rider's trip.
  static Json? _nextDrop(Json rider) =>
      asList(rider['drops']).where((d) => !const {'delivered', 'completed', 'cancelled'}.contains(d['status'])).firstOrNull;

  void _planRoad() {
    final r = _rider;
    final next = r == null ? null : _nextDrop(r);
    _roads.plan(r == null || next == null || r['lat'] == null ? const [] : [_at(r), _at(next)]);
  }

  Future<T?> _layer<T>(String key, Future<T> Function() load) => (_layers[key] ??= load()).then((v) => v as T?);

  Widget _toggles(BuildContext context) => Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [
      for (final l in _Layer.values)
        FilterChip(
          label: Text(_layerNames[l]!),
          selected: _on.contains(l),
          labelStyle: TextStyle(color: _on.contains(l) ? context.colors.bg : context.colors.ink),
          onSelected: (on) => setState(() => on ? _on.add(l) : _on.remove(l)),
        ),
      FilterChip(
        avatar: Icon(Icons.view_in_ar_rounded, size: 18, color: _threeD ? context.colors.bg : context.colors.ink),
        label: const Text('3D'),
        tooltip: '3D buildings, with stores and riders (the other layers are on the flat map)',
        selected: _threeD,
        showCheckmark: false,
        labelStyle: TextStyle(color: _threeD ? context.colors.bg : context.colors.ink),
        onSelected: (on) => setState(() => _threeD = on),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final live = _live;
    final stores = asList(live?['stores']);
    final riders = asList(live?['riders']);
    final waiting = asList(live?['waiting']);
    final storeIds = {for (final s in stores) s['id']};
    final rider = _rider;
    final next = rider == null ? null : _nextDrop(rider);
    final center = stores.where((s) => s['lat'] != null).map(_at).firstOrNull ?? const LatLng(18.5204, 73.8567);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text('Live map', style: context.text.headlineSmall),
              const SizedBox(width: 14),
              Text(
                live == null
                    ? 'Loading…'
                    : '${riders.where((r) => r['online'] == true).length} riders online · ${waiting.length} waiting for a rider',
                style: context.text.bodySmall,
              ),
              const Spacer(),
              SizedBox(
                width: 240,
                child: DropdownButtonFormField<String?>(
                  initialValue: _store,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Store', isDense: true),
                  items: [
                    const DropdownMenuItem(value: null, child: Text('Every store')),
                    // The list keeps every store seen, so picking one doesn't hide the others from the menu.
                    for (final s in _allStores(stores)) DropdownMenuItem(value: s['id'] as String, child: Text('${s['name']}')),
                  ],
                  onChanged: (v) {
                    setState(() => _store = v);
                    _load();
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _toggles(context),
          if (_error != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(_errorText, style: TextStyle(color: c.danger))),
          const SizedBox(height: 10),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: _threeD
                        ? Map3dView(
                            center: rider != null && rider['lat'] != null ? _at(rider) : center,
                            stores: stores,
                            riders: riders,
                            // A rider clicked in 3D opens on the flat map, with their card and road.
                            onRider: (id) => setState(() {
                              _threeD = false;
                              _selected = id;
                              _planRoad();
                            }),
                          )
                        : FlutterMap(
                            mapController: _map,
                            options: MapOptions(
                              initialCenter: rider != null && rider['lat'] != null ? _at(rider) : center,
                              initialZoom: rider != null ? 15 : 13,
                              interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
                              onTap: (_, _) => setState(() {
                                _selected = null;
                                _planRoad();
                              }),
                            ),
                            children: [
                              MapTiles(app: 'in.vestra.console', ops: true, traffic: _on.contains(_Layer.traffic)),
                              if (_on.contains(_Layer.heat)) _HeatLayer(points: _layer('heat', () => api('ops_heat_points', {'p_days': 30}))),
                              if (_on.contains(_Layer.zones))
                                _Shapes(
                                  data: _layer('zones', () => api('ops_zones')),
                                  keep: (z) => _store == null || z['store_id'] == _store,
                                  colour: (_) => c.accent,
                                  fill: false,
                                ),
                              if (_on.contains(_Layer.rings))
                                for (final s in stores)
                                  if (storeIds.contains(s['id']))
                                    _Shapes(
                                      data: _layer('rings:${s['id']}', () => api('ops_store_rings', {'p_store': s['id']})),
                                      // Inner rings teal, middle amber, outer red, as in the coverage planner.
                                      colour: (r) => switch ((r['minutes'] as num?) ?? 12) {
                                        <= 8 => const Color(0xFF2EC4B6),
                                        <= 10 => const Color(0xFFFFB703),
                                        _ => const Color(0xFFE63946),
                                      },
                                      fill: false,
                                    ),
                              if (_on.contains(_Layer.areas))
                                _Shapes(
                                  data: _layer('areas', () => api('ops_special_areas')),
                                  keep: (a) => a['is_active'] != false && (_store == null || a['store_id'] == null || a['store_id'] == _store),
                                  colour: (a) => specialKinds[a['kind']]?.$2 ?? Colors.grey,
                                  fill: true,
                                ),
                              if (_on.contains(_Layer.societies)) ...[
                                _Shapes(
                                  data: _layer('societies', () => api('ops_societies', {'p_status': 'approved'})),
                                  colour: (_) => c.ok,
                                  fill: true,
                                ),
                                _GatesLayer(data: _layer('societies', () => api('ops_societies', {'p_status': 'approved'}))),
                              ],
                              if (rider != null && next != null)
                                PolylineLayer(
                                  polylines: [
                                    Polyline(
                                      points: _roads.route?.points ?? [if (rider['lat'] != null) _at(rider), _at(next)],
                                      color: c.accent,
                                      strokeWidth: 4,
                                      borderColor: Colors.white,
                                      borderStrokeWidth: 1.5,
                                    ),
                                  ],
                                ),
                              MarkerLayer(
                                markers: [
                                  for (final o in waiting)
                                    if (o['lat'] != null)
                                      Marker(
                                        point: _at(o),
                                        width: 26,
                                        height: 26,
                                        child: Tooltip(
                                          message: '${o['order_no']} · waiting for a rider since ${clock(o['placed_at'])}',
                                          child: Icon(Icons.location_on_rounded, color: c.warn, size: 26),
                                        ),
                                      ),
                                  for (final s in stores)
                                    if (s['lat'] != null)
                                      Marker(
                                        point: _at(s),
                                        width: 34,
                                        height: 34,
                                        child: Tooltip(
                                          message: '${s['name']}${s['rain_mode'] == true ? ' · rain mode' : ''}'
                                              '${s['paused'] == true ? ' · paused' : s['busy'] == true ? ' · busy' : ''}',
                                          child: Container(
                                            decoration: BoxDecoration(
                                              color: s['paused'] == true ? c.danger : s['busy'] == true ? c.warn : c.ink,
                                              shape: BoxShape.circle,
                                              border: Border.all(color: Colors.white, width: 2),
                                            ),
                                            child: Icon(s['rain_mode'] == true ? Icons.umbrella_rounded : Icons.store_rounded, size: 17, color: c.bg),
                                          ),
                                        ),
                                      ),
                                ],
                              ),
                              _RiderLayer(
                                riders: riders,
                                selected: _selected,
                                onTap: (id) => setState(() {
                                  _selected = id;
                                  _planRoad();
                                }),
                              ),
                              const MapCredit(),
                            ],
                          ),
                  ),
                ),
                if (rider != null) ...[
                  const SizedBox(width: 12),
                  SizedBox(width: 300, child: _RiderCard(rider: rider, road: _roads.route, onClose: () => setState(() => _selected = null))),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  final _seenStores = <String, Json>{};
  List<Json> _allStores(List<Json> now) {
    for (final s in now) {
      _seenStores['${s['id']}'] = s;
    }
    return _seenStores.values.toList();
  }

  String get _errorText => _error is ApiException ? (_error as ApiException).message : 'Can\'t refresh the map right now.';
}

/// Outlines from a list of rows with an `area` (GeoJSON), each coloured by [colour], optionally filled.
class _Shapes extends StatelessWidget {
  const _Shapes({required this.data, required this.colour, this.keep, this.fill = false});
  final Future<Object?> data;
  final Color Function(Json row) colour;
  final bool Function(Json row)? keep;
  final bool fill;

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: data,
    builder: (context, snap) {
      final rows = snap.data is List ? asList(snap.data) : const <Json>[];
      return PolygonLayer(
        polygons: [
          for (final r in rows)
            if (keep?.call(r) ?? true)
              for (final piece in geoPieces(asJson(r['area'] ?? {})))
                if (piece.isNotEmpty)
                  Polygon(
                    points: piece.first,
                    holePointsList: piece.skip(1).toList(),
                    color: fill ? colour(r).withValues(alpha: 0.15) : Colors.transparent,
                    borderColor: colour(r),
                    borderStrokeWidth: 1.8,
                  ),
        ],
      );
    },
  );
}

/// The approved societies' gates, as small dark dots.
class _GatesLayer extends StatelessWidget {
  const _GatesLayer({required this.data});
  final Future<Object?> data;

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: data,
    builder: (context, snap) => CircleLayer(
      circles: [
        for (final s in snap.data is List ? asList(snap.data) : const <Json>[])
          for (final g in asList(s['gates']))
            CircleMarker(point: _at(g), radius: 4, color: const Color(0xFF24152B), borderColor: Colors.white, borderStrokeWidth: 1.5),
      ],
    ),
  );
}

/// Demand of the last 30 days (saved addresses and orders) on H3 hexagons, as the coverage planner bins it.
class _HeatLayer extends StatelessWidget {
  const _HeatLayer({required this.points});
  final Future<Object?> points;

  static Color _colour(double t) => Color.lerp(const Color(0xFFFFD166), const Color(0xFFD62246), t)!.withValues(alpha: 0.2 + 0.45 * t);

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: Future.wait([points, h3Ready]),
    builder: (context, snap) {
      final d = snap.data;
      if (d == null) return const SizedBox.shrink();
      final h3 = d[1] as H3;
      final heat = <String, num>{};
      for (final p in asList(d[0])) {
        final cell = cellAt(h3, _at(p), 8);
        heat[cell] = (heat[cell] ?? 0) + ((p['w'] as num?) ?? 1);
      }
      if (heat.isEmpty) return const SizedBox.shrink();
      final top = heat.values.reduce(math.max);
      return PolygonLayer(
        polygons: [
          for (final e in heat.entries)
            Polygon(points: cellCorners(h3, e.key), color: _colour(math.sqrt(e.value / top)), borderStrokeWidth: 0),
        ],
      );
    },
  );
}

/// The riders as dots coloured by what they're doing, gliding to each new spot ([BikeGlide]) between refreshes. Only
/// this layer redraws while they move. A battery mark when low or locked, a red ring when the signal is lost.
class _RiderLayer extends StatefulWidget {
  const _RiderLayer({required this.riders, required this.selected, required this.onTap});
  final List<Json> riders;
  final String? selected;
  final ValueChanged<String> onTap;

  @override
  State<_RiderLayer> createState() => _RiderLayerState();
}

class _RiderLayerState extends State<_RiderLayer> with SingleTickerProviderStateMixin {
  final _glides = <String, BikeGlide>{};
  late final Ticker _ticker = createTicker(_tick);

  void _tick(Duration _) {
    final now = DateTime.now();
    if (!_glides.values.any((g) => g.movingAt(now))) _ticker.stop(); // this last frame draws them where they stop
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _sync(still: true);
  }

  @override
  void didUpdateWidget(_RiderLayer old) {
    super.didUpdateWidget(old);
    _sync(still: MediaQuery.disableAnimationsOf(context));
  }

  void _sync({required bool still}) {
    final now = DateTime.now();
    _glides.removeWhere((id, _) => !widget.riders.any((r) => r['id'] == id));
    for (final r in widget.riders) {
      if (r['lat'] == null) continue;
      _glides.putIfAbsent('${r['id']}', BikeGlide.new).go(_at(r), 0, still: still, now: now);
    }
    if (!_ticker.isActive && _glides.values.any((g) => g.movingAt(now))) _ticker.start();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final now = DateTime.now();
    Color tone(Json r) => switch (r['status']) {
      'on_trip' => c.accent,
      'offer' => c.warn,
      _ => r['online'] == true ? c.ok : c.muted,
    };
    return MarkerLayer(
      markers: [
        for (final r in widget.riders)
          if (_glides['${r['id']}'] case final g?)
            Marker(
              point: g.at(now),
              width: 30,
              height: 30,
              child: GestureDetector(
                onTap: () => widget.onTap('${r['id']}'),
                child: Tooltip(
                  message: '${r['name']}',
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: tone(r),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: r['signal_lost'] == true ? c.danger : Colors.white,
                            width: r['id'] == widget.selected || r['signal_lost'] == true ? 3.5 : 2,
                          ),
                        ),
                        child: const Icon(Icons.two_wheeler_rounded, size: 16, color: Colors.white),
                      ),
                      if (r['battery_locked'] == true || ((r['battery'] as num?) ?? 100) < 20)
                        const Positioned(right: -6, top: -6, child: Icon(Icons.battery_alert_rounded, size: 16, color: Color(0xFFE63946))),
                    ],
                  ),
                ),
              ),
            ),
      ],
    );
  }
}

/// The clicked rider: what they're doing, battery, last seen, their drops, and the road time to the next one.
class _RiderCard extends StatelessWidget {
  const _RiderCard({required this.rider, required this.road, required this.onClose});
  final Json rider;
  final RoadRoute? road;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final r = rider;
    final drops = asList(r['drops']);
    final seen = parseTime(r['last_seen_at']);
    final ago = seen == null ? null : DateTime.now().difference(seen);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: ListView(
        children: [
          Row(
            children: [
              Expanded(child: Text('${r['name']}', style: context.text.titleMedium)),
              IconButton(tooltip: 'Close', icon: const Icon(Icons.close_rounded), onPressed: onClose),
            ],
          ),
          Text(
            switch (r['status']) {
              'on_trip' => 'On a trip',
              'offer' => 'Has an order offer',
              _ => r['online'] == true ? 'Free' : 'Offline',
            },
            style: context.text.bodyMedium,
          ),
          const SizedBox(height: 8),
          if (r['battery'] != null)
            Text(
              'Battery ${r['battery']}%${r['battery_locked'] == true ? ' · locked until charged' : ''}',
              style: context.text.bodySmall?.copyWith(color: ((r['battery'] as num) < 20 || r['battery_locked'] == true) ? c.danger : null),
            ),
          if (ago != null)
            Text(
              ago.inMinutes < 1
                  ? 'Seen just now'
                  : ago.inHours < 1
                  ? 'Seen ${ago.inMinutes} min ago'
                  : 'Seen ${dayAndTime(r['last_seen_at'])}',
              style: context.text.bodySmall,
            ),
          if (r['signal_lost'] == true) Text('Signal lost', style: context.text.bodySmall?.copyWith(color: c.danger, fontWeight: FontWeight.w700)),
          if (road != null) ...[
            const SizedBox(height: 8),
            Text('To the next drop: ${road!.label}', style: mono(context, weight: FontWeight.w700, color: c.accent)),
          ],
          const SizedBox(height: 12),
          Text('Drops', style: context.text.titleSmall),
          if (drops.isEmpty) Text('None right now.', style: context.text.bodySmall),
          for (final d in drops)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text('${d['order_no']}', style: mono(context, weight: FontWeight.w700)),
              subtitle: Text('${humanize(d['status'] as String?)}${d['eta_at'] == null ? '' : ' · due ${clock(d['eta_at'])}'}'),
            ),
        ],
      ),
    );
  }
}
