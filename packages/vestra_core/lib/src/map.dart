import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart' hide Path;
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'theme.dart';
import 'map3d.dart' if (dart.library.js_interop) 'map3d_web.dart';

/// Vestra's map tiles for a FlutterMap: Vestra Day / Night (or Ops Day / Night for the consoles, [ops]), swapping
/// at Pune's sunrise and sunset even while the map stays open. [app] is the app id Mapbox and OSM see.
class MapTiles extends StatelessWidget {
  const MapTiles({super.key, required this.app, this.ops = false, this.traffic = false, this.detail = false});
  final String app;
  final bool ops;

  /// Mapbox's detailed Streets / Navigation Night styles ([detailMapTiles]) instead.
  final bool detail;

  /// Mapbox's live traffic styles instead (the usual style without a Mapbox token).
  final bool traffic;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: _daylight(),
        // The key makes a new layer, so the old style's tiles go when the style changes.
        builder: (_, day, _) {
          final url = (traffic ? trafficTiles : null) ?? (detail ? detailMapTiles : ops ? opsMapTiles : mapTiles);
          return TileLayer(key: ValueKey('$day$url'), urlTemplate: url, userAgentPackageName: app);
        },
      );
}

/// Whether today's Mapbox allowance for [kind] ('directions', 'isochrone' or 'geocode', set in Console) still has room, taking
/// one. False when it's used up or the check fails: the caller then does without Mapbox.
Future<bool> _mapQuota(String kind) async {
  try {
    // A hung check mustn't hold up replanning: past 5 seconds it counts as no.
    return await api('map_quota_take', {'p_kind': kind}).timeout(const Duration(seconds: 5)) == true;
  } catch (e) {
    debugPrint('map quota: $e');
    return false;
  }
}

final _day = ValueNotifier(isPuneDaytime());
Timer? _clock;

/// Whether the sun is up in Pune, checked once a minute from the first map shown.
ValueNotifier<bool> _daylight() {
  _clock ??= Timer.periodic(const Duration(minutes: 1), (_) => _day.value = isPuneDaytime());
  return _day;
}

/// One pin on a [VestraMap]: a [color] circle with a white ring and a white [icon] (a plain dot when there's none).
/// [label] names the pin for screen readers, and keeps it the same pin as it moves.
/// A [vehicle] pin (a rider) is a Vestra bike seen from above instead, lying on the road and facing where it's going.
class MapPin {
  const MapPin(this.point, {this.icon, required this.color, required this.label, this.size = 40, this.vehicle = false, this.heading = 0});
  final LatLng point;
  final IconData? icon;
  final Color color;
  final String label;
  final double size;
  final bool vehicle;

  /// Which way a [vehicle] faces, in degrees clockwise from north. [VestraMap] works it out from the road and moves.
  final double heading;

  MapPin _facing(double heading) =>
      MapPin(point, icon: icon, color: color, label: label, size: size, vehicle: vehicle, heading: heading);
}

/// The Vestra bike seen from above, nose up: a [color] scooter with a dark seat, handlebar and headlight, and the
/// rider's white helmet. Drawn in a [bikeSize] box. The 3D map turns it into an image; the flat map paints it.
class BikePainter extends CustomPainter {
  const BikePainter(this.color);
  final Color color;

  static const bikeSize = Size(28, 48);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / bikeSize.width, size.height / bikeSize.height);
    const dark = Color(0xFF24152B);
    RRect box(double l, double t, double r, double b, double radius) => RRect.fromLTRBR(l, t, r, b, Radius.circular(radius));
    final body = Path()
      ..addRRect(box(8, 4, 20, 17, 6)) // front cowl
      ..addRRect(box(6, 12, 22, 43, 7)); // deck
    canvas
      ..drawPath(body.shift(const Offset(1.5, 2)), Paint()..color = Colors.black38..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5))
      ..drawRRect(box(11.5, 0.5, 16.5, 8, 2), Paint()..color = dark) // front wheel
      ..drawRRect(box(11, 40, 17, 47.5, 2), Paint()..color = dark) // back wheel
      ..drawPath(body, Paint()..color = color)
      ..drawRRect(box(1.5, 10.5, 26.5, 13.5, 1.5), Paint()..color = dark) // handlebar
      ..drawCircle(const Offset(14, 5.5), 2, Paint()..color = Colors.white) // headlight
      ..drawRRect(box(9, 25, 19, 40, 4), Paint()..color = dark) // seat
      ..drawOval(const Rect.fromLTRB(7.5, 19, 20.5, 31), Paint()..color = Color.lerp(color, dark, 0.35)!) // rider's shoulders
      ..drawCircle(const Offset(14, 21.5), 5.5, Paint()..color = Colors.white) // helmet
      ..drawArc(const Rect.fromLTRB(9.5, 17, 18.5, 26), math.pi * 1.15, math.pi * 0.7, false,
          Paint()..color = dark..style = PaintingStyle.stroke..strokeWidth = 2..strokeCap = StrokeCap.round); // visor, facing forward
  }

  @override
  bool shouldRepaint(BikePainter old) => old.color != color;
}

/// Which way a bike at [at] faces: toward the spot about 25 m ahead along [road] when there is one, otherwise along
/// its last move from [from] (when that's over 5 m, so GPS jitter doesn't spin it), otherwise [previous].
@visibleForTesting
double bikeHeading(LatLng at, List<LatLng>? road, LatLng? from, double previous) {
  const d = Distance();
  double compass(double bearing) => (bearing + 360) % 360;
  if (road != null && road.length > 1) {
    var walked = 0.0;
    for (var i = _nearest(road, at) + 1; i < road.length; i++) {
      walked += d.distance(road[i - 1], road[i]);
      if (walked >= 25 || i == road.length - 1) {
        if (d.distance(at, road[i]) > 2) return compass(d.bearing(at, road[i]));
        break;
      }
    }
  }
  if (from != null && d.distance(from, at) > 5) return compass(d.bearing(from, at));
  return previous;
}

/// The index of [road]'s point closest to [at], among its first 250 m: a route is re-planned before the rider is 100 m
/// along it, and a road that comes back past the rider (to the store and back out) mustn't skip the store.
int _nearest(List<LatLng> road, LatLng at) {
  const d = Distance();
  var best = 0, along = 0.0;
  for (var i = 1; i < road.length && along < 250; i++) {
    along += d.distance(road[i - 1], road[i]);
    if (d.distance(at, road[i]) < d.distance(at, road[best])) best = i;
  }
  return best;
}

/// A pin gliding to each new spot in a straight line over [time] (about the gap between live updates) instead of
/// jumping, turning the short way round to its new heading. A spot that comes mid-glide starts from where the pin is
/// drawn now. The first spot, a jump over 1 km, or reduced motion (`still`) places it straight away.
/// Both maps use it: the flat map redraws its bikes each frame, the phones' map moves its pins every 40 ms.
class BikeGlide {
  static const time = Duration(seconds: 3);
  LatLng? _from, _to;
  double _turnFrom = 0, _turnTo = 0;
  DateTime _since = DateTime(0);

  LatLng? get to => _to;
  double get heading => _turnTo;

  /// Sends the pin to [to], facing [heading]. Call it on every update: an unchanged spot does nothing.
  void go(LatLng to, double heading, {bool still = false, DateTime? now}) {
    if (to == _to && heading == _turnTo) return;
    now ??= DateTime.now();
    final here = _to == null ? null : at(now);
    final jump = here == null || still || const Distance().distance(here, to) > 1000;
    _turnFrom = jump ? heading : headingAt(now);
    _from = jump ? to : here;
    _to = to;
    _turnTo = heading;
    _since = now;
  }

  double _t(DateTime now) => (now.difference(_since).inMicroseconds / time.inMicroseconds).clamp(0.0, 1.0);

  /// Where the pin is drawn at [now].
  LatLng at(DateTime now) {
    final from = _from!, to = _to!, t = _t(now);
    return LatLng(from.latitude + (to.latitude - from.latitude) * t, from.longitude + (to.longitude - from.longitude) * t);
  }

  /// Which way it faces at [now], in degrees clockwise from north.
  double headingAt(DateTime now) => (_turnFrom + ((_turnTo - _turnFrom + 540) % 360 - 180) * _t(now)) % 360;

  bool movingAt(DateTime now) => _t(now) < 1 && (_from != _to || _turnFrom != _turnTo);
}

/// A small Vestra map of a few [pins] and a [route] line. On Android and iOS it's Mapbox's 3D map (tilted, buildings
/// standing up); on the web and desktop it's the flat FlutterMap. Both follow Pune's day and night.
/// Rebuild it with moved pins and they glide there ([BikeGlide]). The camera follows the rider's bike and the road ahead (zoom 13 to 18),
/// pausing while someone moves the map and coming back 6 seconds after their last touch.
/// With a [road] (from a [RoadPlanner]) it draws that solid line instead of [route], and a "6 min · 1.8 km" pill.
class VestraMap extends StatefulWidget {
  const VestraMap({super.key, required this.app, required this.pins, this.route = const [], this.road, required this.routeColor,
      this.routeWidth = 3, this.dashed = false});
  final String app;
  final List<MapPin> pins;
  final List<LatLng> route;
  final RoadRoute? road;
  final Color routeColor;
  final double routeWidth;
  final bool dashed;

  @override
  State<VestraMap> createState() => _VestraMapState();
}

class _VestraMapState extends State<VestraMap> {
  // Kept across rebuilds: the screens around these maps rebuild every few seconds and the tiles must survive that.
  late final _tiles = MapTiles(app: widget.app);
  final _flatCamera = MapController();
  bool _flatReady = false;
  final _bikes = <String, (LatLng, double)>{}; // per bike: where it last moved from, and which way it faces
  late List<MapPin> _pins;
  late List<LatLng> _frame;
  List<LatLng>? _ahead;
  DateTime? _touched;
  Timer? _recenter;
  int _recenters = 0;

  @override
  void initState() {
    super.initState();
    _place();
  }

  @override
  void didUpdateWidget(VestraMap old) {
    super.didUpdateWidget(old);
    final frame = _frame;
    _place();
    if (!listEquals(frame, _frame) && _following) _fitFlat();
  }

  @override
  void dispose() {
    _recenter?.cancel();
    super.dispose();
  }

  /// The pins, each bike turned to face where it's going; the road still ahead of the bike (the route was planned
  /// from up to 100 m back); and what the camera keeps in view: the bike and that road, which passes the next stop,
  /// or every pin when there's no bike or no road.
  void _place() {
    _pins = [for (final p in widget.pins) p.vehicle ? p._facing(_turn(p)) : p];
    final bike = _pins.where((p) => p.vehicle).firstOrNull;
    final road = widget.road?.points;
    _ahead = bike == null || road == null || road.length < 2 ? null : [bike.point, ...road.skip(_nearest(road, bike.point) + 1)];
    _frame = _ahead ?? [for (final p in _pins) p.point];
  }

  double _turn(MapPin bike) {
    final last = _bikes[bike.label];
    final heading = bikeHeading(bike.point, widget.road?.points, last?.$1, last?.$2 ?? bike.heading);
    final moved = last == null || const Distance().distance(last.$1, bike.point) > 5;
    _bikes[bike.label] = (moved ? bike.point : last.$1, heading);
    return heading;
  }

  // Following pauses while someone moves the map, and picks up again 6 seconds after their last touch.
  bool get _following => _touched == null || DateTime.now().difference(_touched!) > const Duration(seconds: 6);

  void _touch(PointerEvent _) {
    _touched = DateTime.now();
    _recenter?.cancel();
    _recenter = Timer(const Duration(milliseconds: 6100), () {
      if (!mounted) return;
      setState(() => _recenters++);
      _fitFlat();
    });
  }

  void _fitFlat() {
    if (_flatReady && _frame.length > 1) _flatCamera.fitCamera(CameraFit.coordinates(coordinates: _frame, padding: const EdgeInsets.all(48), maxZoom: 16));
  }

  List<LatLng> get _line => _ahead ?? widget.road?.points ?? widget.route;
  bool get _dashed => widget.road == null && widget.dashed; // roads are solid; only straight (drone) legs are dashed
  // A road route is full strength, wider and white-edged, so it stands out from the styles' own pink main roads.
  Color get _color => widget.road == null ? widget.routeColor : widget.routeColor.withValues(alpha: 1);
  double get _width => widget.road == null ? widget.routeWidth : 5;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final road = widget.road;
    return Stack(children: [
      Positioned.fill(
        child: Listener(
          onPointerDown: _touch,
          onPointerMove: _touch,
          onPointerUp: _touch,
          child: ValueListenableBuilder(
            valueListenable: _daylight(),
            builder: (context, _, _) {
              final mapbox = mapboxStyle();
              final phone = defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;
              if (!kIsWeb && phone && mapbox != null) {
                return Map3d(style: mapbox.$1, token: mapbox.$2, pins: _pins, route: _line, routeColor: _color, routeWidth: _width,
                    dashed: _dashed, edged: widget.road != null, frame: _frame, follow: _following, recenters: _recenters);
              }
              return _flat(context);
            },
          ),
        ),
      ),
      if (road != null)
        Positioned(
          left: 10,
          top: 10,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(color: c.ink, borderRadius: BorderRadius.circular(99),
                boxShadow: const [BoxShadow(blurRadius: 6, color: Colors.black26)]),
            child: Text(road.label, style: mono(context, size: 12, color: c.bg, weight: FontWeight.w700)),
          ),
        ),
    ]);
  }

  Widget _flat(BuildContext context) {
    final points = _frame;
    return FlutterMap(
      mapController: _flatCamera,
      options: MapOptions(
        initialCameraFit:
            points.length < 2 ? null : CameraFit.coordinates(coordinates: points, padding: const EdgeInsets.all(48), maxZoom: 16),
        initialCenter: points.first,
        initialZoom: 15,
        minZoom: 13, // a customer can't zoom far out of their own delivery
        maxZoom: 18,
        onMapReady: () => _flatReady = true,
        interactionOptions: const InteractionOptions(flags: InteractiveFlag.drag | InteractiveFlag.pinchZoom | InteractiveFlag.doubleTapZoom),
      ),
      children: [
        _tiles,
        if (_line.length > 1)
          PolylineLayer(polylines: [
            Polyline(points: _line, strokeWidth: _width, color: _color, borderStrokeWidth: widget.road == null ? 0 : 2,
                borderColor: const Color(0xFFFFFFFF),
                pattern: _dashed ? StrokePattern.dashed(segments: const [8, 8]) : const StrokePattern.solid()),
          ]),
        // Bikes first, so the store and home pins sit on top of them.
        _FlatBikes([for (final p in _pins) if (p.vehicle) p]),
        MarkerLayer(markers: [
          for (final p in _pins.where((p) => !p.vehicle))
            Marker(
              point: p.point,
              width: p.size,
              height: p.size,
              child: Tooltip(
                message: p.label,
                child: Container(
                  decoration: BoxDecoration(color: p.color, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 2.5),
                      boxShadow: const [BoxShadow(blurRadius: 6, color: Colors.black26)]),
                  child: p.icon == null ? null : Icon(p.icon, size: p.size / 2, color: Colors.white),
                ),
              ),
            ),
        ]),
        const MapCredit(),
      ],
    );
  }
}

/// The flat map's bikes, each gliding to its new spot ([BikeGlide]). Only this layer redraws while they move.
class _FlatBikes extends StatefulWidget {
  const _FlatBikes(this.bikes);
  final List<MapPin> bikes;

  @override
  State<_FlatBikes> createState() => _FlatBikesState();
}

class _FlatBikesState extends State<_FlatBikes> with SingleTickerProviderStateMixin {
  final _glides = <String, BikeGlide>{};
  late final _ticker = createTicker(_tick);

  @override
  void initState() {
    super.initState();
    for (final p in widget.bikes) {
      _glides[p.label] = BikeGlide()..go(p.point, p.heading);
    }
  }

  @override
  void didUpdateWidget(_FlatBikes old) {
    super.didUpdateWidget(old);
    final still = MediaQuery.disableAnimationsOf(context);
    _glides.removeWhere((label, _) => !widget.bikes.any((p) => p.label == label));
    for (final p in widget.bikes) {
      _glides.putIfAbsent(p.label, BikeGlide.new).go(p.point, p.heading, still: still);
    }
    final now = DateTime.now();
    if (!_ticker.isActive && _glides.values.any((g) => g.movingAt(now))) _ticker.start();
  }

  void _tick(Duration _) {
    final now = DateTime.now();
    if (!_glides.values.any((g) => g.movingAt(now))) _ticker.stop(); // this last frame draws them where they stop
    setState(() {});
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    return MarkerLayer(markers: [
      for (final p in widget.bikes)
        Marker(
          point: _glides[p.label]!.at(now),
          width: BikePainter.bikeSize.height,
          height: BikePainter.bikeSize.height,
          child: Tooltip(
            message: p.label,
            child: Transform.rotate(
              angle: _glides[p.label]!.headingAt(now) * math.pi / 180,
              child: Center(child: CustomPaint(size: BikePainter.bikeSize, painter: BikePainter(p.color))),
            ),
          ),
        ),
    ]);
  }
}

/// The Mapbox style behind [mapTiles] (`mapbox://styles/<account>/<style>`) and its token, for the phones' 3D map.
/// Null when `MAP_TILES` points somewhere else (e.g. offline tiles): then phones show the flat map too.
@visibleForTesting
(String, String)? mapboxStyle([String? tiles]) {
  final url = Uri.parse(tiles ?? mapTiles);
  if (url.host != 'api.mapbox.com') return null;
  final path = url.pathSegments; // styles/v1/<account>/<style>/tiles/...
  return ('mapbox://styles/${path[2]}/${path[3]}', url.queryParameters['access_token']!);
}

/// A way along real roads (Mapbox Directions): its line, how long it takes from when it was planned, and how far.
class RoadRoute {
  const RoadRoute(this.points, this.time, this.meters, this.planned);
  final List<LatLng> points;
  final Duration time;
  final double meters;
  final DateTime planned;

  DateTime get arrives => planned.add(time);

  /// "6 min · 1.8 km", the minutes counting down from when it was planned.
  String get label {
    final min = math.max(1, (arrives.difference(DateTime.now()).inSeconds / 60).ceil());
    return '$min min · ${meters < 1000 ? '${(meters / 10).round() * 10} m' : '${(meters / 1000).toStringAsFixed(1)} km'}';
  }

  /// Reads a Directions answer (`geometries=geojson`); null when it has no route.
  static RoadRoute? parse(Map<String, dynamic> json, DateTime planned) {
    final routes = json['routes'];
    if (json['code'] != 'Ok' || routes is! List || routes.isEmpty) return null;
    final r = routes.first as Map<String, dynamic>;
    final line = (r['geometry'] as Map<String, dynamic>)['coordinates'] as List;
    final points = [for (final p in line) LatLng(((p as List)[1] as num).toDouble(), (p[0] as num).toDouble())];
    return RoadRoute(points, Duration(seconds: (r['duration'] as num).round()), (r['distance'] as num).toDouble(), planned);
  }
}

/// Plans a [RoadRoute] through some stops (the first one moving, like a rider) and keeps the last answer. It asks
/// Mapbox again only when [replanNeeded] says so: Directions is free up to 100k requests a month. When there's no
/// answer (offline, an error), [route] is null and the maps draw their straight line as before.
class RoadPlanner extends ChangeNotifier {
  RoadRoute? route;
  List<LatLng>? _stops;
  DateTime? _planned;
  bool _asking = false, _gone = false;

  /// Call on every refresh. Fewer than two stops clears the route.
  void plan(List<LatLng> stops) {
    if (stops.length < 2) {
      _stops = null;
      if (route != null) {
        route = null;
        notifyListeners();
      }
      return;
    }
    if (_asking || !replanNeeded(_stops, _planned, stops, DateTime.now())) return;
    _ask(stops);
  }

  Future<void> _ask(List<LatLng> stops) async {
    _asking = true;
    final now = DateTime.now();
    RoadRoute? found;
    try {
      final token = mapboxStyle()?.$2;
      // Within today's allowance only; otherwise the straight line stays.
      if (token != null && await _mapQuota('directions')) {
        final where = stops.map((p) => '${p.longitude},${p.latitude}').join(';');
        final url = 'https://api.mapbox.com/directions/v5/mapbox/driving-traffic/$where?geometries=geojson&overview=full&access_token=$token';
        final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 10));
        if (res.statusCode == 200) found = RoadRoute.parse(jsonDecode(res.body) as Map<String, dynamic>, now);
      }
    } catch (e) {
      debugPrint('road route: $e'); // offline or a bad answer: the straight line stays
    }
    _asking = false;
    // On a failed ask the last route stays while it still ends at the same place (its time keeps counting down).
    final last = _stops;
    found ??= last != null && const Distance().distance(last.last, stops.last) < 10 ? route : null;
    // A failure also waits for the next re-plan, so a dead network isn't asked on every refresh.
    _stops = stops;
    _planned = now;
    if (_gone) return;
    route = found;
    notifyListeners();
  }

  /// Whether to ask Mapbox again: the first time, when a later stop (the destination) changed, when the first stop
  /// moved more than 100 m from where the last route started, or after 60 seconds.
  @visibleForTesting
  static bool replanNeeded(List<LatLng>? last, DateTime? planned, List<LatLng> stops, DateTime now) {
    if (last == null || planned == null || last.length != stops.length) return true;
    for (var i = 1; i < stops.length; i++) {
      if (const Distance().distance(last[i], stops[i]) > 10) return true;
    }
    return const Distance().distance(last.first, stops.first) > 100 || now.difference(planned) > const Duration(seconds: 60);
  }

  @override
  void dispose() {
    _gone = true;
    super.dispose();
  }
}

/// Ride-time areas around [at] (Mapbox Isochrone): for each of [minutes], the GeoJSON polygon a [profile] ('cycling'
/// or 'driving') reaches in that time, smallest first. Ops ask for these by pressing a button, never on their own.
Future<List<(int, Json)>> isochrones(LatLng at, List<int> minutes, {String profile = 'driving'}) async {
  final token = mapboxStyle()?.$2;
  if (token == null) throw ApiException('NO_MAPBOX', 'Ride-time rings need the Mapbox map, which isn\'t set up here.');
  // Asked directly, not through _mapQuota: a network or permission error shows its own message here.
  if (await api('map_quota_take', {'p_kind': 'isochrone'}) != true) {
    throw ApiException('MAP_QUOTA', 'Today\'s Mapbox allowance for ride-time rings is used up. Try again tomorrow.');
  }
  final url = 'https://api.mapbox.com/isochrone/v1/mapbox/$profile/${at.longitude},${at.latitude}'
      '?contours_minutes=${minutes.join(',')}&polygons=true&access_token=$token';
  final http.Response res;
  try {
    res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 15));
  } catch (_) {
    throw ApiException('NETWORK', 'Can\'t reach the map service. Check your internet and try again.');
  }
  if (res.statusCode != 200) throw ApiException('ISOCHRONE', 'The map service couldn\'t work out the rings (${res.statusCode}).');
  final features = asList((jsonDecode(res.body) as Map<String, dynamic>)['features']);
  return [for (final f in features) ((asJson(f['properties'])['contour'] as num).toInt(), asJson(f['geometry']))]
    ..sort((a, b) => a.$1.compareTo(b.$1));
}

/// A place from Mapbox Geocoding: its [name], the [area] around it ("Baner, Pune, Maharashtra") and where it is.
typedef MapPlace = ({String name, String area, LatLng at});

/// The place at [at] (Mapbox Geocoding, reverse). Null without a Mapbox token, past today's geocode allowance, or on
/// any error: the caller shows the pin's own coordinates instead.
Future<MapPlace?> placeAt(LatLng at) async =>
    (await _geocode('reverse?longitude=${at.longitude}&latitude=${at.latitude}')).firstOrNull;

/// Up to five places matching [q] within about 50 km of [near], nearest first (Mapbox Geocoding, forward). Empty in
/// the same cases as [placeAt].
Future<List<MapPlace>> searchPlaces(String q, LatLng near) {
  // Proximity alone still lets "West Society" in Punjab through: keep to the shopper's own city.
  final box = [near.longitude - 0.5, near.latitude - 0.5, near.longitude + 0.5, near.latitude + 0.5].join(',');
  return _geocode('forward?q=${Uri.encodeQueryComponent(q)}&proximity=${near.longitude},${near.latitude}&bbox=$box&limit=5');
}

Future<List<MapPlace>> _geocode(String ask) async {
  final token = mapboxStyle()?.$2;
  if (token == null || !await _mapQuota('geocode')) return const [];
  try {
    final url = 'https://api.mapbox.com/search/geocode/v6/$ask&country=in&language=en&access_token=$token';
    final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 8));
    if (res.statusCode != 200) return const [];
    return [
      for (final f in asList((jsonDecode(res.body) as Map<String, dynamic>)['features']))
        if (asJson(f['properties']) case final p when p['coordinates'] is Map)
          (
            name: '${p['name'] ?? p['full_address'] ?? ''}',
            area: _placeArea(asJson(p['context'] ?? {})) ?? '${p['place_formatted'] ?? ''}',
            at: LatLng((p['coordinates']['latitude'] as num).toDouble(), (p['coordinates']['longitude'] as num).toDouble()),
          ),
    ];
  } catch (e) {
    debugPrint('geocode: $e'); // offline or a bad answer: no Mapbox names this time
    return const [];
  }
}

/// "Locality, place, region" from a Geocoding v6 `context`, skipping missing and repeated names. Null when it has none.
String? _placeArea(Json context) {
  final names = <String>[
    for (final k in const ['locality', 'place', 'region'])
      if (asJson(context[k] ?? {})['name'] case final String n when n.isNotEmpty) n,
  ];
  return names.isEmpty ? null : names.toSet().join(', ');
}

/// Who the map comes from, as a small (i) button in the map's bottom-left corner, like Mapbox's own phone maps.
/// Tapping it shows the credit (Mapbox's and OpenStreetMap's terms require it), and tapping that opens the credits
/// page, where people can also report a mistake in the map.
class MapCredit extends StatefulWidget {
  const MapCredit({super.key});

  @override
  State<MapCredit> createState() => _MapCreditState();
}

class _MapCreditState extends State<MapCredit> {
  bool _open = false;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.bottomLeft,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: _open
              ? Semantics(
                  link: true,
                  child: GestureDetector(
                    onTap: () => launchUrl(
                        Uri.parse(mapCredit.contains('Mapbox') ? 'https://www.mapbox.com/about/maps' : 'https://www.openstreetmap.org/copyright'),
                        mode: LaunchMode.externalApplication),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(99)),
                      child: Text(mapCredit, style: const TextStyle(fontSize: 10, color: Colors.white, height: 1.2)),
                    ),
                  ),
                )
              : Semantics(
                  button: true,
                  label: 'Map credits',
                  child: GestureDetector(
                    onTap: () => setState(() => _open = true),
                    child: Container(
                      width: 22,
                      height: 22,
                      decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.35), shape: BoxShape.circle),
                      child: const Icon(Icons.info_outline_rounded, size: 14, color: Colors.white),
                    ),
                  ),
                ),
        ),
      );
}
