import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:mapbox_maps_flutter/mapbox_maps_flutter.dart' as mb;

import 'map.dart';

/// The phones' map behind [VestraMap]: Mapbox's own map, tilted so the style's 3D buildings stand up. Pins that keep
/// their label glide to a new spot instead of being redrawn. Web builds use map3d_web.dart instead (see map.dart).
class Map3d extends StatefulWidget {
  const Map3d({super.key, required this.style, required this.token, required this.pins, required this.route,
      required this.routeColor, required this.routeWidth, required this.dashed, this.edged = false,
      required this.frame, required this.follow, required this.recenters});
  final String style;
  final String token;
  final List<MapPin> pins;
  final List<LatLng> route;
  final Color routeColor;
  final double routeWidth;
  final bool dashed;
  final bool edged; // a white edge around the route line
  final List<LatLng> frame; // what the camera keeps in view
  final bool follow; // false while someone is moving the map
  final int recenters; // goes up when the camera should come back after someone moved the map

  @override
  State<Map3d> createState() => _Map3dState();
}

class _Map3dState extends State<Map3d> {
  mb.PointAnnotationManager? _pinLayer;
  mb.PointAnnotationManager? _bikeLayer; // its own layer: bikes lie flat and turn with the map, pins stand upright
  mb.PolylineAnnotationManager? _lineLayer;
  final _drawn = <String, (mb.PointAnnotationManager, mb.PointAnnotation)>{};
  final _glides = <String, BikeGlide>{}; // per drawn pin: where it's headed
  final _moving = <BikeGlide>{};
  bool _still = false; // reduced motion: pins jump to their new spot
  mb.PolylineAnnotation? _line;
  bool _dashed = false;
  mb.MapboxMap? _map;
  late final _start = _opening();
  Future<void> _busy = Future.value();
  double _dpr = 2;

  @override
  void initState() {
    super.initState();
    mb.MapboxOptions.setAccessToken(widget.token);
  }

  @override
  void didUpdateWidget(Map3d old) {
    super.didUpdateWidget(old);
    // Follow the bike: ease to the new view after it moves, unless someone is moving the map right now.
    if (old.recenters != widget.recenters || (widget.follow && !listEquals(old.frame, widget.frame))) _fit(ease: true);
    _sync();
  }

  /// Facing along the route: its start at the bottom of the screen, its end at the top.
  double get _bearing {
    final route = widget.route;
    return route.length < 2 ? 0.0 : const Distance().bearing(route.first, route.last);
  }

  /// Where the map opens, before it's sized: the pins' middle, close enough that the buildings stand up (zoom 15+).
  mb.CameraViewportState _opening() {
    final pins = widget.pins;
    final lat = pins.fold(0.0, (s, p) => s + p.point.latitude) / pins.length;
    final lng = pins.fold(0.0, (s, p) => s + p.point.longitude) / pins.length;
    return mb.CameraViewportState(center: mb.Point(coordinates: mb.Position(lng, lat)), zoom: 15.5, pitch: 55, bearing: _bearing);
  }

  /// The camera: the [Map3d.frame] in view, tilted 55°, facing along the route. Runs once the map has its size, then
  /// eases (about a second) to each new view as the bike moves.
  Future<void> _fit({bool ease = false}) async {
    final map = _map;
    if (map == null || widget.frame.isEmpty) return;
    try {
      final fit = await map.cameraForCoordinatesPadding([for (final p in widget.frame) mb.Point(coordinates: _at(p))],
          mb.CameraOptions(pitch: 55, bearing: _bearing), mb.MbxEdgeInsets(top: 64, left: 48, bottom: 48, right: 48), 16.5, null);
      // Tilt and turn set again (the fit may drop them). The styles' buildings fade in from zoom 14 and are solid at
      // 15, so a fit just under 15 rounds up to it; pins far apart stay in view with fainter buildings instead.
      final zoom = fit.zoom ?? 15.5;
      final camera = mb.CameraOptions(center: fit.center, zoom: zoom >= 14.5 ? math.max(zoom, 15) : zoom, pitch: 55, bearing: _bearing);
      await (ease ? map.easeTo(camera, mb.MapAnimationOptions(duration: 1000)) : map.setCamera(camera));
    } catch (e) {
      debugPrint('map: $e'); // the map closed mid-fit; it keeps the opening camera
    }
  }

  // Runs one update at a time: the map's calls are async, and the order screen can rebuild mid-update.
  void _sync() => _busy = _busy.then((_) => _syncNow()).catchError((Object e) {
        // The map was closed or replaced (new day/night style) mid-update; the next update redraws everything.
        debugPrint('map: $e');
      });

  Future<void> _syncNow() async {
    final pins = _pinLayer, bikes = _bikeLayer, lines = _lineLayer;
    if (pins == null || bikes == null || lines == null || !mounted) return;
    final want = {for (final p in widget.pins) p.label};
    for (final gone in _drawn.keys.where((k) => !want.contains(k)).toList()) {
      final (layer, a) = _drawn.remove(gone)!;
      _glides.remove(gone);
      await layer.delete(a);
    }
    for (final p in widget.pins) {
      final drawn = _drawn[p.label];
      if (drawn == null) {
        final layer = p.vehicle ? bikes : pins;
        _glides[p.label] = BikeGlide()..go(p.point, p.heading);
        _drawn[p.label] = (
          layer,
          await layer.create(mb.PointAnnotationOptions(geometry: mb.Point(coordinates: _at(p.point)),
              image: await (p.vehicle ? _bikeImage(p, _dpr) : _pinImage(p, _dpr)), iconRotate: p.vehicle ? p.heading : null)),
        );
      } else {
        final glide = _glides[p.label]!;
        if (glide.to != p.point || glide.heading != p.heading) {
          glide.go(p.point, p.heading, still: _still);
          unawaited(_glide(p.label, drawn.$1, drawn.$2, glide, p.vehicle)); // not awaited: a newer spot can come mid-glide
        }
      }
    }
    if (_dashed != widget.dashed) {
      // A road route (solid) replaces the straight dashed line when it arrives, and the other way round.
      await lines.setLineDasharray(widget.dashed ? [2, 2] : [1, 0]);
      _dashed = widget.dashed;
    }
    final route = [for (final p in widget.route) _at(p)];
    final line = _line;
    if (route.length < 2) {
      if (line != null) await lines.delete(line);
      _line = null;
    } else if (line == null) {
      _line = await lines.create(mb.PolylineAnnotationOptions(geometry: mb.LineString(coordinates: route), lineColor: widget.routeColor.toARGB32(),
          lineWidth: widget.routeWidth, lineBorderColor: 0xFFFFFFFF, lineBorderWidth: widget.edged ? 2 : 0));
    } else {
      line
        ..geometry = mb.LineString(coordinates: route)
        ..lineColor = widget.routeColor.toARGB32()
        ..lineWidth = widget.routeWidth
        ..lineBorderWidth = widget.edged ? 2 : 0;
      await lines.update(line);
    }
  }

  /// Moves a pin along its [glide] a step every 40 ms until it arrives (a bike also turns). One loop per pin: a newer
  /// spot mid-glide just changes where the running loop is headed.
  Future<void> _glide(String label, mb.PointAnnotationManager layer, mb.PointAnnotation a, BikeGlide glide, bool vehicle) async {
    if (!_moving.add(glide)) return;
    try {
      while (mounted && _glides[label] == glide && (layer == _pinLayer || layer == _bikeLayer)) {
        final now = DateTime.now();
        a.geometry = mb.Point(coordinates: _at(glide.at(now)));
        if (vehicle) a.iconRotate = glide.headingAt(now);
        await layer.update(a);
        if (!glide.movingAt(now)) break;
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
    } catch (e) {
      debugPrint('map: $e'); // the map was closed or replaced mid-glide; the next update redraws everything
    } finally {
      _moving.remove(glide);
    }
  }

  Future<void> _ready(mb.MapboxMap map) async {
    _map = map;
    await map.scaleBar.updateSettings(mb.ScaleBarSettings(enabled: false));
    await map.setBounds(mb.CameraBoundsOptions(minZoom: 13, maxZoom: 18)); // a customer can't zoom far out of their delivery
    _drawn.clear();
    _line = null;
    // Made in this order so they stack: the road at the bottom, the bike on it, the store and home pins on top.
    final lines = await map.annotations.createPolylineAnnotationManager();
    final bikes = await map.annotations.createPointAnnotationManager();
    final pins = await map.annotations.createPointAnnotationManager();
    for (final layer in [bikes, pins]) {
      await layer.setIconAllowOverlap(true); // every pin always shows, even when two are close
      await layer.setIconIgnorePlacement(true);
    }
    await bikes.setIconRotationAlignment(mb.IconRotationAlignment.MAP); // turns with the map, so it follows the road
    await bikes.setIconPitchAlignment(mb.IconPitchAlignment.MAP); // lies flat on the road in the tilted view
    await lines.setLineCap(mb.LineCap.ROUND);
    _dashed = false; // a new line layer starts solid
    _bikeLayer = bikes;
    _pinLayer = pins;
    _lineLayer = lines;
    _sync();
  }

  @override
  Widget build(BuildContext context) {
    _dpr = MediaQuery.devicePixelRatioOf(context);
    _still = MediaQuery.disableAnimationsOf(context);
    return Semantics(
      label: 'Map: ${widget.pins.map((p) => p.label).join(', ')}',
      child: mb.MapWidget(
        key: ValueKey(widget.style), // a new day/night style gets a fresh map
        styleUri: widget.style,
        viewport: _start,
        onMapCreated: _ready,
        onStyleLoadedListener: (_) => _fit(),
        // Drags on the map move the map, not the page around it.
        gestureRecognizers: {Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer())},
      ),
    );
  }
}

mb.Position _at(LatLng p) => mb.Position(p.longitude, p.latitude);

/// The Vestra bike as a PNG, nose up (the map turns it with iconRotate).
Future<Uint8List> _bikeImage(MapPin p, double dpr) async {
  final size = BikePainter.bikeSize * dpr;
  final recorder = ui.PictureRecorder();
  BikePainter(p.color).paint(Canvas(recorder), size);
  final image = await recorder.endRecording().toImage(size.width.ceil(), size.height.ceil());
  return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}

/// A pin as a PNG, drawn like the flat map's: a coloured circle, white ring and soft shadow, with a white icon.
Future<Uint8List> _pinImage(MapPin p, double dpr) async {
  final side = (p.size + 8) * dpr, mid = Offset(side / 2, side / 2), r = p.size / 2 * dpr;
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)
    ..drawCircle(mid.translate(0, dpr), r, Paint()..color = Colors.black26..maskFilter = MaskFilter.blur(BlurStyle.normal, 3 * dpr))
    ..drawCircle(mid, r, Paint()..color = Colors.white)
    ..drawCircle(mid, r - 2.5 * dpr, Paint()..color = p.color);
  final icon = p.icon;
  if (icon != null) {
    final text = TextPainter(
      text: TextSpan(text: String.fromCharCode(icon.codePoint),
          style: TextStyle(fontFamily: icon.fontFamily, package: icon.fontPackage, fontSize: p.size / 2 * dpr, color: Colors.white)),
      textDirection: TextDirection.ltr,
    )..layout();
    text.paint(canvas, mid - Offset(text.width / 2, text.height / 2));
  }
  final image = await recorder.endRecording().toImage(side.ceil(), side.ceil());
  return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}
