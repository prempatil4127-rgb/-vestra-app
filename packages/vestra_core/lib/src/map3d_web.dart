import 'package:flutter/widgets.dart';
import 'package:latlong2/latlong.dart';

import 'map.dart';

/// Web builds never show the 3D map (VestraMap draws the flat one), so they don't load Mapbox's SDK at all.
class Map3d extends StatelessWidget {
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
  final List<LatLng> frame;
  final bool follow;
  final int recenters;

  @override
  Widget build(BuildContext context) => const SizedBox();
}
