import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';

// Alerts for the floor: a fast SOS siren (... --- ... in beeps that switch pitch) at full volume. While an order is
// waiting to be started it repeats about every 3 seconds with a strong vibration, until Start picking. A new task
// or a late pick plays it once. Plays as an alarm on Android so it sounds with media volume down. In a browser,
// sound starts only after the first tap on the page; the app taps Go online first, so it's allowed.

final _player = AudioPlayer();
bool _ringing = false;
Timer? _repeat;

final _alarm = AudioContext(
  android: const AudioContextAndroid(
    usageType: AndroidUsageType.alarm,
    contentType: AndroidContentType.sonification,
    audioFocus: AndroidAudioFocus.gainTransientMayDuck,
    stayAwake: true,
  ),
);

Future<void> _sos() async {
  HapticFeedback.heavyImpact();
  try {
    await _player.setAudioContext(_alarm);
    await _player.setVolume(1);
    await _player.play(AssetSource('sos.wav'));
  } catch (_) {
    // e.g. sound blocked before a tap; the next repeat tries again
  }
}

/// Sounds the SOS siren again and again while [on] (an order is waiting); stops otherwise.
Future<void> ring(bool on) async {
  if (on == _ringing) return;
  _ringing = on;
  _repeat?.cancel();
  if (!on) {
    await _player.stop();
    return;
  }
  await _sos();
  _repeat = Timer.periodic(const Duration(milliseconds: 3200), (_) => _sos());
}

/// The SOS siren once, for a new task or a late pick.
Future<void> alertOnce() => _sos();
