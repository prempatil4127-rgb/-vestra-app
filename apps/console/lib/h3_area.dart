import 'dart:math' as math;

import 'package:h3_flutter/h3_flutter.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/vestra_core.dart';

// H3 hexagons for delivery zones. Cells travel as H3's usual hex strings ("88608b..."). On the web H3 is h3-js, which
// the package adds to the page the first time [h3Ready] is awaited.

// web/h3-js.umd.js is h3-js 4.5.0 (the version h3_flutter 0.8.0 is built for), served with the Console, not a CDN.
final Future<H3> h3Ready = Future.value(const H3Factory().load(libraryUrl: 'h3-js.umd.js'));

String cellId(BigInt c) => c.toRadixString(16);
BigInt cellOf(String id) => BigInt.parse(id, radix: 16);
LatLng toLatLng(GeoCoord g) => LatLng(g.lat, g.lon);
GeoCoord toGeo(LatLng p) => GeoCoord(lon: p.longitude, lat: p.latitude);

String cellAt(H3 h3, LatLng p, int res) => cellId(h3.geoToCell(toGeo(p), res));
List<LatLng> cellCorners(H3 h3, String cell) => [for (final g in h3.cellToBoundary(cellOf(cell))) toLatLng(g)];
LatLng cellMiddle(H3 h3, String cell) => toLatLng(h3.cellToGeo(cellOf(cell)));

/// The cells' outline: one entry a separate piece, each its rings (the outside first, then any holes).
List<List<List<LatLng>>> cellPieces(H3 h3, Iterable<String> cells) => [
      for (final piece in h3.cellsToMultiPolygon([for (final c in cells) cellOf(c)]))
        [for (final ring in piece) [for (final g in ring) toLatLng(g)]],
    ];

List<List<double>> _closed(List<LatLng> ring) => [
      for (final p in ring) [p.longitude, p.latitude],
      if (ring.isNotEmpty && ring.first != ring.last) [ring.first.longitude, ring.first.latitude],
    ];

/// GeoJSON for a list of rings (outside first, then holes) as a Polygon, or for several pieces as a MultiPolygon.
Json geoJson(List<List<List<LatLng>>> pieces) => pieces.length == 1
    ? {'type': 'Polygon', 'coordinates': [for (final r in pieces.first) _closed(r)]}
    : {
        'type': 'MultiPolygon',
        'coordinates': [
          for (final p in pieces) [for (final r in p) _closed(r)],
        ],
      };

/// The rings of a GeoJSON Polygon or MultiPolygon, piece by piece (outside first, then holes).
List<List<List<LatLng>>> geoPieces(Json? area) {
  if (area == null) return const [];
  List<LatLng> ring(dynamic r) => [for (final p in r as List) LatLng(((p as List)[1] as num).toDouble(), (p[0] as num).toDouble())];
  final c = area['coordinates'] as List? ?? const [];
  return switch (area['type']) {
    'Polygon' => [[for (final r in c) ring(r)]],
    'MultiPolygon' => [for (final p in c) [for (final r in p as List) ring(r)]],
    _ => const [],
  };
}

/// Every cell whose centre is inside [area] (a GeoJSON Polygon or MultiPolygon).
Set<String> cellsIn(H3 h3, Json? area, int res) => {
      for (final piece in geoPieces(area))
        if (piece.isNotEmpty)
          for (final c in h3.polygonToCells(
            perimeter: [for (final p in piece.first) toGeo(p)],
            holes: [for (final h in piece.skip(1)) [for (final p in h) toGeo(p)]],
            resolution: res,
          ))
            cellId(c),
    };

/// A circle of [km] around [at], as a polygon of 48 corners.
List<LatLng> circle(LatLng at, double km) {
  final kx = 111.32 * math.cos(at.latitude * math.pi / 180);
  return [
    for (var i = 0; i < 48; i++)
      LatLng(at.latitude + km * math.sin(i * math.pi / 24) / 110.57, at.longitude + km * math.cos(i * math.pi / 24) / kx),
  ];
}

/// Straight-line km between two points.
double km(LatLng a, LatLng b) => const Distance().as(LengthUnit.Meter, a, b) / 1000;
