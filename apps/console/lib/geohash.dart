import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

/// Geohash map squares, as PostGIS st_geohash makes them.
const _base32 = '0123456789bcdefghjkmnpqrstuvwxyz';

String ghEncode(double lat, double lng, [int precision = 7]) {
  var latLo = -90.0, latHi = 90.0, lngLo = -180.0, lngHi = 180.0;
  final out = StringBuffer();
  var even = true, bit = 0, ch = 0;
  while (out.length < precision) {
    if (even) {
      final mid = (lngLo + lngHi) / 2;
      ch = ch * 2 + (lng >= mid ? 1 : 0);
      lng >= mid ? lngLo = mid : lngHi = mid;
    } else {
      final mid = (latLo + latHi) / 2;
      ch = ch * 2 + (lat >= mid ? 1 : 0);
      lat >= mid ? latLo = mid : latHi = mid;
    }
    even = !even;
    if (++bit == 5) {
      out.write(_base32[ch]);
      bit = 0;
      ch = 0;
    }
  }
  return out.toString();
}

/// The square a geohash covers: south, west, north, east.
(double, double, double, double) ghBounds(String gh) {
  var latLo = -90.0, latHi = 90.0, lngLo = -180.0, lngHi = 180.0;
  var even = true;
  for (final c in gh.split('')) {
    final v = _base32.indexOf(c);
    for (var b = 4; b >= 0; b--) {
      final on = (v >> b) & 1 == 1;
      if (even) {
        final mid = (lngLo + lngHi) / 2;
        on ? lngLo = mid : lngHi = mid;
      } else {
        final mid = (latLo + latHi) / 2;
        on ? latLo = mid : latHi = mid;
      }
      even = !even;
    }
  }
  return (latLo, lngLo, latHi, lngHi);
}

List<LatLng> ghSquare(String gh) {
  final (s, w, n, e) = ghBounds(gh);
  return [LatLng(s, w), LatLng(n, w), LatLng(n, e), LatLng(s, e)];
}

/// Precision 7 squares (about 150 m) on a grid: column i counts east from 180°W, row j north from the South Pole.
typedef Cell = (int, int);

const cellW = 360 / 262144; // 18 bits of longitude
const cellH = 180 / 131072; // 17 bits of latitude

Cell cellAt(LatLng p) => (((p.longitude + 180) / cellW).floor(), ((p.latitude + 90) / cellH).floor());
LatLng cellCentre(Cell c) => LatLng(-90 + (c.$2 + 0.5) * cellH, -180 + (c.$1 + 0.5) * cellW);
LatLng cellCorner(int i, int j) => LatLng(-90 + j * cellH, -180 + i * cellW);
String cellGh(Cell c) {
  final p = cellCentre(c);
  return ghEncode(p.latitude, p.longitude);
}

Cell ghCell(String gh) {
  final (s, w, n, e) = ghBounds(gh);
  return cellAt(LatLng((s + n) / 2, (w + e) / 2));
}

/// Square kilometres of one cell at this latitude.
double cellKm2(double lat) => cellW * 111.32 * math.cos(lat * math.pi / 180) * cellH * 110.57;

/// Fewest geohashes that cover the same squares: every complete group of 32 becomes its parent.
List<String> ghCompress(Iterable<String> cells) {
  final out = <String>[];
  var level = cells.toSet();
  while (level.isNotEmpty) {
    if (level.first.length <= 4) {
      out.addAll(level);
      break;
    }
    final groups = <String, List<String>>{};
    for (final c in level) {
      groups.putIfAbsent(c.substring(0, c.length - 1), () => []).add(c);
    }
    final next = <String>{};
    groups.forEach((parent, kids) => kids.length == 32 ? next.add(parent) : out.addAll(kids));
    level = next;
  }
  return out;
}

/// Edges of the painted area, as straight runs, for drawing its outline.
List<List<LatLng>> cellOutline(Set<Cell> cells) {
  final runs = <List<LatLng>>[];
  // Horizontal edges: a cell's south edge shows when the cell below is empty, and its north edge likewise.
  for (final (dj, edge) in [(-1, 0), (1, 1)]) {
    final byRow = <int, List<int>>{};
    for (final (i, j) in cells) {
      if (!cells.contains((i, j + dj))) byRow.putIfAbsent(j + edge, () => []).add(i);
    }
    byRow.forEach((row, cols) => runs.addAll(_runs(cols, (a, b) => [cellCorner(a, row), cellCorner(b, row)])));
  }
  for (final (di, edge) in [(-1, 0), (1, 1)]) {
    final byCol = <int, List<int>>{};
    for (final (i, j) in cells) {
      if (!cells.contains((i + di, j))) byCol.putIfAbsent(i + edge, () => []).add(j);
    }
    byCol.forEach((col, rows) => runs.addAll(_runs(rows, (a, b) => [cellCorner(col, a), cellCorner(col, b)])));
  }
  return runs;
}

Iterable<List<LatLng>> _runs(List<int> xs, List<LatLng> Function(int from, int to) edge) sync* {
  xs.sort();
  var start = xs.first, prev = xs.first;
  for (final x in xs.skip(1)) {
    if (x != prev + 1) {
      yield edge(start, prev + 1);
      start = x;
    }
    prev = x;
  }
  yield edge(start, prev + 1);
}

/// How many separate pieces the painted area is in (squares touching side by side count as one piece).
int cellPieces(Set<Cell> cells) {
  final seen = <Cell>{};
  var pieces = 0;
  for (final start in cells) {
    if (!seen.add(start)) continue;
    pieces++;
    final stack = [start];
    while (stack.isNotEmpty) {
      final (i, j) = stack.removeLast();
      for (final n in [(i + 1, j), (i - 1, j), (i, j + 1), (i, j - 1)]) {
        if (cells.contains(n) && seen.add(n)) stack.add(n);
      }
    }
  }
  return pieces;
}

const _distance = Distance();
double km(LatLng a, LatLng b) => _distance.as(LengthUnit.Meter, a, b) / 1000;
