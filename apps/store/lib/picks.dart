import 'package:vestra_core/vestra_core.dart';

// Time helpers shared by the Store Console pages. Picking itself happens in the picker app (apps/picker), which keeps
// attendance, the pick timer and PNA.

String mins(num? seconds) {
  if (seconds == null) return '—';
  final s = seconds.round();
  return s < 60
      ? '${s}s'
      : s < 3600
      ? '${s ~/ 60} min'
      : '${s ~/ 3600} h ${(s % 3600) ~/ 60} min';
}

String since(dynamic at) => parseTime(at) == null ? '—' : mins(DateTime.now().difference(parseTime(at)!).inSeconds);
