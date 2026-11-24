import 'package:flutter_test/flutter_test.dart';
import 'package:vestra_core/src/format.dart';

void main() {
  test('a busy store shows its delivery time as a range, otherwise nothing changes', () {
    expect(busyEta({'eta_min': 12, 'eta_max': 20, 'busy': true}), '12–20 min · busy now');
    expect(busyEta({'eta_min': 12, 'eta_max': 20, 'busy': false}), isNull);
    expect(busyEta({'eta_min': 12, 'busy': true}), isNull, reason: 'no eta_max');
    expect(busyEta(null), isNull);
  });

  test("a rider's rating", () {
    expect(riderRating({'avg': 4.83, 'count': 23}), '4.8★ · 23 ratings');
    expect(riderRating({'avg': 5, 'count': 1}), '5.0★ · 1 rating');
    expect(riderRating(null), isNull);
  });
}
