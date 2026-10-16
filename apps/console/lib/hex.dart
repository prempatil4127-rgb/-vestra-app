import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

/// A flat grid of pointy-top hexagons over the city, for binning the demand heatmap. Distances are in km on a plane
/// that is true to scale around [refLat] (Pune is small enough that this stays accurate across the city).
class HexGrid {
  const HexGrid(this.sizeKm, {this.refLat = 18.52});

  /// Centre to corner, in km.
  final double sizeKm;
  final double refLat;

  double get _kx => 111.32 * math.cos(refLat * math.pi / 180);
  static const _ky = 110.57;

  /// The hexagon a point falls in, as axial coordinates (q, r).
  (int, int) hexAt(LatLng p) {
    final x = p.longitude * _kx, y = p.latitude * _ky;
    final q = (math.sqrt(3) / 3 * x - y / 3) / sizeKm;
    final r = (2 / 3 * y) / sizeKm;
    // Round in cube coordinates so points near an edge land in the nearest hexagon.
    final s = -q - r;
    var rq = q.roundToDouble(), rr = r.roundToDouble();
    final rs = s.roundToDouble();
    final dq = (rq - q).abs(), dr = (rr - r).abs(), ds = (rs - s).abs();
    if (dq > dr && dq > ds) {
      rq = -rr - rs;
    } else if (dr > ds) {
      rr = -rq - rs;
    }
    return (rq.toInt(), rr.toInt());
  }

  LatLng centre((int, int) h) {
    final x = sizeKm * math.sqrt(3) * (h.$1 + h.$2 / 2), y = sizeKm * 1.5 * h.$2;
    return LatLng(y / _ky, x / _kx);
  }

  List<LatLng> corners((int, int) h) {
    final c = centre(h);
    return [
      for (var i = 0; i < 6; i++)
        LatLng(
          c.latitude + sizeKm * math.sin((60 * i - 30) * math.pi / 180) / _ky,
          c.longitude + sizeKm * math.cos((60 * i - 30) * math.pi / 180) / _kx,
        ),
    ];
  }
}
