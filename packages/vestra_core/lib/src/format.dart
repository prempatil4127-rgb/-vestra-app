import 'package:intl/intl.dart';

final _whole = NumberFormat.currency(locale: 'en_IN', symbol: '₹', decimalDigits: 0);
final _exact = NumberFormat.currency(locale: 'en_IN', symbol: '₹', decimalDigits: 2);

/// Formats paise as rupees with Indian grouping: 129900 -> ₹1,299, 109950 -> ₹1,099.50.
String rupees(num? paise) {
  final p = (paise ?? 0).round();
  return p % 100 == 0 ? _whole.format(p ~/ 100) : _exact.format(p / 100);
}

int percentOff(num price, num mrp) => mrp <= 0 || price >= mrp ? 0 : ((mrp - price) * 100 / mrp).round();

DateTime? parseTime(dynamic v) => v == null ? null : DateTime.tryParse(v.toString())?.toLocal();

String clock(dynamic v) {
  final t = parseTime(v);
  return t == null ? '' : DateFormat('h:mm a').format(t);
}

String dayAndTime(dynamic v) {
  final t = parseTime(v);
  if (t == null) return '';
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(t.year, t.month, t.day);
  if (day == today) return 'Today, ${DateFormat('h:mm a').format(t)}';
  if (day == today.subtract(const Duration(days: 1))) return 'Yesterday, ${DateFormat('h:mm a').format(t)}';
  return DateFormat('d MMM, h:mm a').format(t);
}

/// "12 Dec": the day and month of a time, for dates like a membership's end.
String dayMonth(dynamic v) {
  final t = parseTime(v);
  return t == null ? '' : DateFormat('d MMM').format(t);
}

/// "3 min" / "45 sec" between now and a time (negative durations read as "now").
String until(dynamic v) {
  final t = parseTime(v);
  if (t == null) return '';
  final d = t.difference(DateTime.now());
  if (d.inSeconds <= 30) return 'any moment';
  if (d.inMinutes < 1) return '${d.inSeconds} sec';
  return '${d.inMinutes + (d.inSeconds % 60 > 0 ? 1 : 0)} min';
}

/// While a store is short of riders (`busy`), its delivery time as a range from `eta_min` to `eta_max`:
/// "12–20 min · busy now". Null otherwise (or without an `eta_max`), so callers keep their usual single number.
String? busyEta(Map<String, dynamic>? j) {
  final max = j?['eta_max'];
  return j?['busy'] == true && max != null ? '${j!['eta_min']}–$max min · busy now' : null;
}

/// A rider's rating from `{avg, count}`: "4.8★ · 23 ratings". Null when there's none yet.
String? riderRating(dynamic r) {
  if (r is! Map || r['avg'] is! num || r['count'] is! num) return null;
  final n = (r['count'] as num).toInt();
  return '${(r['avg'] as num).toStringAsFixed(1)}★ · $n rating${n == 1 ? '' : 's'}';
}

String humanize(String? code) {
  if (code == null || code.isEmpty) return '';
  final s = code.replaceAll('_', ' ');
  return s[0].toUpperCase() + s.substring(1);
}

/// Normalises an Indian mobile number to +91XXXXXXXXXX, or null if it isn't one.
String? indianMobile(String input) {
  var d = input.replaceAll(RegExp(r'\D'), '');
  if (d.length == 12 && d.startsWith('91')) d = d.substring(2);
  if (d.length == 11 && d.startsWith('0')) d = d.substring(1);
  return RegExp(r'^[6-9]\d{9}$').hasMatch(d) ? '+91$d' : null;
}
