import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';

import 'api.dart';

// Instant refresh. The backend adds a live_events row (user_id, topic, ref) for each person who should look again;
// this listens for the signed-in person's rows over Supabase Realtime and tells screens to re-call the RPC they
// already poll. The row only says "look again": screens never read order data from it. The local dev API has no
// Realtime, so there this does nothing and the screens' polling does the work.

final _topics = StreamController<String>.broadcast();
RealtimeChannel? _channel;
String? _channelUser;
bool _connected = false, _wasConnected = false;

/// Whether instant updates are coming in, so screens can poll less often.
bool get liveConnected => _connected;

/// Called by [initBackend]: follows sign-in, sign-out and switching accounts.
void startLive() {
  if (localBackend) return;
  final auth = Supabase.instance.client.auth;
  _follow(auth.currentUser?.id);
  auth.onAuthStateChange.listen((s) => _follow(s.session?.user.id));
}

void _follow(String? uid) {
  if (uid == _channelUser) return;
  final db = Supabase.instance.client;
  if (_channel != null) db.removeChannel(_channel!);
  _channel = null;
  _channelUser = uid;
  _connected = _wasConnected = false;
  if (uid == null) return;
  _channel = db
      .channel('live:$uid')
      .onPostgresChanges(
        event: PostgresChangeEvent.insert,
        schema: 'public',
        table: 'live_events',
        filter: PostgresChangeFilter(type: PostgresChangeFilterType.eq, column: 'user_id', value: uid),
        callback: (p) {
          final topic = p.newRecord['topic'];
          if (topic is String) _topics.add(topic);
        },
      )
      .subscribe((status, _) {
        _connected = status == RealtimeSubscribeStatus.subscribed;
        // Back after a drop: events may have been missed, so every screen looks again.
        if (_connected && _wasConnected) _topics.add('*');
        if (_connected) _wasConnected = true;
      });
}

/// Calls [refresh] soon after a live event with one of [topics] arrives for the signed-in person. A burst of events
/// gives one call. Cancel the subscription in dispose.
StreamSubscription<void> onLive(Set<String> topics, void Function() refresh) {
  Timer? soon;
  late final StreamSubscription<String> source;
  final out = StreamController<void>(onCancel: () {
    soon?.cancel();
    return source.cancel();
  });
  source = _topics.stream.where((t) => t == '*' || topics.contains(t)).listen((_) {
    soon?.cancel();
    soon = Timer(const Duration(milliseconds: 300), () => out.add(null));
  });
  return out.stream.listen((_) => refresh());
}
