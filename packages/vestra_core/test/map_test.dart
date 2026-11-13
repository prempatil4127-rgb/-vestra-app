import 'package:flutter_test/flutter_test.dart';
import 'package:vestra_core/src/api.dart';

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

  test('styles swap with the sun', () {
    expect(mapTiles, contains('api.mapbox.com/styles/v1/prem4127/'));
    expect(opsMapTiles, isNot(mapTiles));
  });
}
