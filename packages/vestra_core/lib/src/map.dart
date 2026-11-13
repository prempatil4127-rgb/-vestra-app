import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';

import 'api.dart';

/// Vestra's map tiles for a FlutterMap: Vestra Day / Night (or Ops Day / Night for the consoles, [ops]), swapping
/// at Pune's sunrise and sunset even while the map stays open. [app] is the app id Mapbox and OSM see.
class MapTiles extends StatelessWidget {
  const MapTiles({super.key, required this.app, this.ops = false});
  final String app;
  final bool ops;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: _daylight(),
        // The key makes a new layer, so the old style's tiles go when the style changes.
        builder: (_, day, _) => TileLayer(key: ValueKey(day), urlTemplate: ops ? opsMapTiles : mapTiles, userAgentPackageName: app),
      );
}

final _day = ValueNotifier(isPuneDaytime());
Timer? _clock;

/// Whether the sun is up in Pune, checked once a minute from the first map shown.
ValueNotifier<bool> _daylight() {
  _clock ??= Timer.periodic(const Duration(minutes: 1), (_) => _day.value = isPuneDaytime());
  return _day;
}
