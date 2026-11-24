import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:vestra_core/src/api.dart';
import 'package:vestra_core/src/map.dart';

// Published Pune sunrise and sunset times (India time), within 10 minutes.
void main() {
  String hm(int m) => '${m ~/ 60}:${(m % 60).toString().padLeft(2, '0')}';
  void near(int got, int want, String what) => expect((got - want).abs() <= 10, isTrue, reason: '$what ${hm(got)} vs ${hm(want)}');

  test('Pune sunrise and sunset through the year', () {
    final june = puneSunMinutes(DateTime.utc(2026, 6, 21));
    near(june.$1, 6 * 60 + 1, 'June sunrise');
    near(june.$2, 19 * 60 + 13, 'June sunset');
    final dec = puneSunMinutes(DateTime.utc(2026, 12, 21));
    near(dec.$1, 7 * 60 + 3, 'December sunrise');
    near(dec.$2, 18 * 60 + 2, 'December sunset');
  });

  test('day and night follow India time, whatever the device time zone', () {
    // 2026-11-14 06:30 UTC = 12:00 IST (day); 15:00 UTC = 20:30 IST (night); 00:30 UTC = 06:00 IST (before sunrise).
    expect(isPuneDaytime(DateTime.utc(2026, 11, 14, 6, 30)), isTrue);
    expect(isPuneDaytime(DateTime.utc(2026, 11, 14, 15)), isFalse);
    expect(isPuneDaytime(DateTime.utc(2026, 11, 14, 0, 30)), isFalse);
  });

  test('Vestra styles with a token, OpenStreetMap without one', () {
    expect(mapboxTiles('day', 'pk.test'), 'https://api.mapbox.com/styles/v1/prem4127/day/tiles/256/{z}/{x}/{y}@2x?access_token=pk.test');
    expect(mapboxTiles('day', ''), contains('tile.openstreetmap.org'));
    expect(mapTiles, isNot(contains('access_token=pk.ey')), reason: 'the token comes from the build, not the source');
  });

  test("the phones' 3D map uses the same Mapbox style and token as the tiles", () {
    expect(mapboxStyle(mapboxTiles('cmwfbdxn7005b01sd2ys21mol', 'pk.test')), ('mapbox://styles/prem4127/cmwfbdxn7005b01sd2ys21mol', 'pk.test'));
    expect(mapboxStyle(mapboxTiles('day', '')), isNull, reason: 'no token: phones show the flat map');
  });

  test('road routes are asked for again only when something changed', () {
    const rider = LatLng(18.5611, 73.7889), store = LatLng(18.559, 73.7868), home = LatLng(18.5631, 73.7912);
    final at = DateTime(2026, 11, 14, 12);
    bool again(List<LatLng> stops, {int secs = 10}) =>
        RoadPlanner.replanNeeded([rider, store, home], at, stops, at.add(Duration(seconds: secs)));
    expect(RoadPlanner.replanNeeded(null, null, [rider, home], at), isTrue, reason: 'first time');
    expect(again([rider, store, home]), isFalse, reason: 'nothing changed');
    expect(again([const LatLng(18.5615, 73.7889), store, home]), isFalse, reason: 'rider moved ~45 m');
    expect(again([const LatLng(18.5621, 73.7889), store, home]), isTrue, reason: 'rider moved ~110 m');
    expect(again([rider, home]), isTrue, reason: 'picked up: the store stop is gone');
    expect(again([rider, store, const LatLng(18.57, 73.79)]), isTrue, reason: 'new destination');
    expect(again([rider, store, home], secs: 61), isTrue, reason: 'a minute passed');
  });

  test('the bike faces along the road, else along its last move, else where it faced', () {
    // A road going north for ~110 m, then east.
    const road = [LatLng(18.5600, 73.7900), LatLng(18.5605, 73.7900), LatLng(18.5610, 73.7900), LatLng(18.5610, 73.7910)];
    bool near(double got, double want) => ((got - want + 540) % 360 - 180).abs() < 3;
    expect(near(bikeHeading(const LatLng(18.5600, 73.7900), road, null, 0), 0), isTrue, reason: 'start: road goes north');
    expect(near(bikeHeading(const LatLng(18.5610, 73.7900), road, null, 0), 90), isTrue, reason: 'at the corner: road turns east');
    expect(bikeHeading(const LatLng(18.5610, 73.7910), road, null, 123), 123, reason: 'end of the road: keeps its heading');
    expect(near(bikeHeading(const LatLng(18.5600, 73.7910), null, const LatLng(18.5600, 73.7900), 0), 90), isTrue, reason: 'moved east');
    expect(bikeHeading(const LatLng(18.56002, 73.7900), null, const LatLng(18.5600, 73.7900), 45), 45, reason: 'a 2 m wobble');
    // To a store 300 m north and back past the rider: still heading north, toward the store.
    const outAndBack = [LatLng(18.5600, 73.7900), LatLng(18.5627, 73.7900), LatLng(18.56002, 73.79001), LatLng(18.5590, 73.7900)];
    expect(near(bikeHeading(const LatLng(18.5600, 73.7900), outAndBack, null, 180), 0), isTrue, reason: 'out and back');
  });

  test('a bike glides to its new spot, unless it is the first, far away or motion is reduced', () {
    final t0 = DateTime(2026, 11, 24, 12);
    DateTime at(int ms) => t0.add(Duration(milliseconds: ms));
    const a = LatLng(18.5600, 73.7900), b = LatLng(18.5610, 73.7900), c = LatLng(18.5610, 73.7910); // about 110 m apart
    final g = BikeGlide()..go(a, 0, now: t0);
    expect(g.at(t0), a, reason: 'the first spot is placed');
    expect(g.movingAt(t0), isFalse);
    g.go(b, 350, now: t0);
    expect(g.at(at(1500)).latitude, closeTo(18.5605, 1e-9), reason: 'halfway, in a straight line');
    expect(g.headingAt(at(1500)), closeTo(355, 1e-9), reason: 'turns the short way round');
    expect(g.movingAt(at(1500)), isTrue);
    g.go(c, 350, now: at(1500)); // a new spot mid-glide starts from where the bike is drawn
    expect(g.at(at(1500)).latitude, closeTo(18.5605, 1e-9));
    expect(g.at(at(4500)), c);
    expect(g.movingAt(at(4500)), isFalse);
    g.go(b, 350, now: at(5000), still: true);
    expect(g.at(at(5000)), b, reason: 'reduced motion');
    g.go(const LatLng(18.5800, 73.7900), 350, now: at(6000));
    expect(g.at(at(6000)), const LatLng(18.5800, 73.7900), reason: 'over 1 km jumps');
  });

  test('reads a Directions answer', () {
    final planned = DateTime(2026, 11, 14, 12);
    final route = RoadRoute.parse({
      'code': 'Ok',
      'routes': [
        {
          'geometry': {
            'type': 'LineString',
            'coordinates': [[73.786899, 18.559249], [73.788521, 18.561326], [73.791632, 18.562685]],
          },
          'distance': 1019.819,
          'duration': 244.698,
        },
      ],
    }, planned)!;
    expect(route.points, [const LatLng(18.559249, 73.786899), const LatLng(18.561326, 73.788521), const LatLng(18.562685, 73.791632)]);
    expect(route.time, const Duration(seconds: 245));
    expect(route.meters, closeTo(1019.8, 0.1));
    expect(route.arrives, planned.add(const Duration(seconds: 245)));
    expect(RoadRoute.parse({'code': 'NoRoute', 'routes': []}, planned), isNull);
    expect(RoadRoute(const [], const Duration(minutes: 6), 1840, DateTime.now()).label, '6 min · 1.8 km');
    expect(RoadRoute(const [], const Duration(seconds: 50), 437, DateTime.now()).label, '1 min · 440 m');
  });
}
