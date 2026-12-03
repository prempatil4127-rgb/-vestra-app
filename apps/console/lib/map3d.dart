import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:web/web.dart' as web;

// The Live map's 3D view: Mapbox GL JS (web/mapbox-gl.js, 3.9.4, served with the Console) with Mapbox's Standard
// style, whose buildings stand up in 3D. Stores and riders are circles from the same `ops_live_map` rows the flat map
// draws. All the JavaScript interop for it lives in this file.

/// The 3D map around [center]. [stores] and [riders] are `ops_live_map` rows; clicking a rider calls [onRider] with its id.
class Map3dView extends StatefulWidget {
  const Map3dView({super.key, required this.center, required this.stores, required this.riders, required this.onRider});
  final LatLng center;
  final List<Json> stores, riders;
  final ValueChanged<String> onRider;

  @override
  State<Map3dView> createState() => _Map3dViewState();
}

class _Map3dViewState extends State<Map3dView> {
  static int _views = 0;
  late final String _type = 'vestra-map3d-${_views++}';
  _GlMap? _map;
  web.ResizeObserver? _sizes; // GL measures its box once; Flutter sizes the view after it's made
  bool _ready = false; // the style has loaded and the layers are in
  String? _failed;

  @override
  void initState() {
    super.initState();
    ui_web.platformViewRegistry.registerViewFactory(_type, (int _) {
      final div = web.HTMLDivElement()
        ..style.width = '100%'
        ..style.height = '100%';
      _start(div);
      return div;
    });
  }

  Future<void> _start(web.HTMLDivElement div) async {
    final token = Uri.parse(opsMapTiles).queryParameters['access_token'];
    if (token == null) {
      setState(() => _failed = 'The 3D map needs the Mapbox token, which this build doesn\'t have.');
      return;
    }
    try {
      await _loadGl();
    } catch (_) {
      if (mounted) setState(() => _failed = 'The 3D map couldn\'t load. Refresh the page to try again.');
      return;
    }
    if (!mounted) return;
    final map = _GlMap({
      'container': div,
      'accessToken': token,
      'style': 'mapbox://styles/mapbox/standard',
      'config': {
        'basemap': {'lightPreset': isPuneDaytime() ? 'day' : 'night'},
      },
      'center': [widget.center.longitude, widget.center.latitude],
      'zoom': 15.5,
      'pitch': 55,
      'bearing': -20,
    }.jsify() as JSObject);
    _map = map;
    _sizes = web.ResizeObserver(((JSArray<web.ResizeObserverEntry> _, web.ResizeObserver _) => map.resize()).toJS)..observe(div);
    map.onEvent('load', (() {
      final c = context.colors;
      for (final (id, radius) in [('stores', 11), ('riders', 8)]) {
        map.addSource(id, {'type': 'geojson', 'data': _points(const [])}.jsify() as JSObject);
        map.addLayer({
          'id': id,
          'type': 'circle',
          'source': id,
          'slot': 'top', // above the 3D buildings in the Standard style
          'paint': {
            'circle-radius': radius,
            'circle-color': ['get', 'colour'],
            'circle-stroke-color': ['get', 'ring'],
            'circle-stroke-width': 2.5,
            'circle-pitch-alignment': 'map',
            'circle-emissive-strength': 1, // full colour at night too: the Standard style's light dims other layers
          },
        }.jsify() as JSObject);
        map.addLayer({
          'id': '$id-names',
          'type': 'symbol',
          'source': id,
          'slot': 'top',
          'layout': {'text-field': ['get', 'name'], 'text-size': 12, 'text-offset': [0, 1.6], 'text-anchor': 'top'},
          'paint': {'text-color': _hex(c.ink), 'text-halo-color': _hex(c.bg), 'text-halo-width': 1.5, 'text-emissive-strength': 1},
        }.jsify() as JSObject);
      }
      map.onLayer('click', 'riders', ((_Click e) {
        final id = e.features?.toDart.firstOrNull?.properties.id;
        if (id != null && mounted) widget.onRider(id);
      }).toJS);
      map.onLayer('mouseenter', 'riders', ((JSAny _) => map.getCanvas().style.cursor = 'pointer').toJS);
      map.onLayer('mouseleave', 'riders', ((JSAny _) => map.getCanvas().style.cursor = '').toJS);
      _ready = true;
      _draw();
    }).toJS);
  }

  @override
  void didUpdateWidget(Map3dView old) {
    super.didUpdateWidget(old);
    _draw();
  }

  /// Puts the latest stores and riders on the map (every refresh).
  void _draw() {
    final map = _map;
    if (map == null || !_ready) return;
    final c = context.colors;
    map.getSource('stores')?.setData(_points([
      for (final s in widget.stores)
        if (s['lat'] != null)
          (s, '${s['name']}', s['paused'] == true ? c.danger : s['busy'] == true ? c.warn : c.ink, Colors.white),
    ]));
    map.getSource('riders')?.setData(_points([
      for (final r in widget.riders)
        if (r['lat'] != null)
          (
            r,
            '${r['name']}',
            switch (r['status']) {
              'on_trip' => c.accent,
              'offer' => c.warn,
              _ => r['online'] == true ? c.ok : c.muted,
            },
            r['signal_lost'] == true ? c.danger : Colors.white,
          ),
    ]));
  }

  @override
  void dispose() {
    _sizes?.disconnect();
    _map?.remove();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _failed != null
      ? Center(child: Text(_failed!, style: context.text.bodyMedium))
      : HtmlElementView(viewType: _type);
}

/// GeoJSON points for a GL source: each row's spot, id, name and colours.
JSAny _points(List<(Json, String, Color, Color)> rows) => {
      'type': 'FeatureCollection',
      'features': [
        for (final (r, name, colour, ring) in rows)
          {
            'type': 'Feature',
            'geometry': {
              'type': 'Point',
              'coordinates': [(r['lng'] as num).toDouble(), (r['lat'] as num).toDouble()],
            },
            'properties': {'id': '${r['id']}', 'name': name, 'colour': _hex(colour), 'ring': _hex(ring)},
          },
      ],
    }.jsify()!;

String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

Future<void>? _gl;

/// Adds mapbox-gl.css and mapbox-gl.js to the page, once, the first time a 3D map is shown: most visits never need it.
Future<void> _loadGl() => _gl ??= () {
      final done = Completer<void>();
      web.document.head!.append(web.HTMLLinkElement()
        ..rel = 'stylesheet'
        ..href = 'mapbox-gl.css');
      final script = web.HTMLScriptElement()..src = 'mapbox-gl.js';
      script.onload = ((web.Event _) => done.complete()).toJS;
      script.onerror = ((web.Event _) {
        _gl = null; // let the next try load it again
        done.completeError('mapbox-gl.js failed to load');
      }).toJS;
      web.document.head!.append(script);
      return done.future;
    }();

@JS('mapboxgl.Map')
extension type _GlMap._(JSObject _) implements JSObject {
  external factory _GlMap(JSObject options);
  @JS('on')
  external void onEvent(String type, JSFunction listener);
  @JS('on')
  external void onLayer(String type, String layer, JSFunction listener);
  external void addSource(String id, JSObject source);
  external void addLayer(JSObject layer);
  external _GeoSource? getSource(String id);
  external web.HTMLCanvasElement getCanvas();
  external void resize();
  external void remove();
}

extension type _GeoSource._(JSObject _) implements JSObject {
  external void setData(JSAny data);
}

extension type _Click._(JSObject _) implements JSObject {
  external JSArray<_Feature>? get features;
}

extension type _Feature._(JSObject _) implements JSObject {
  external _Props get properties;
}

extension type _Props._(JSObject _) implements JSObject {
  external String? get id;
}
