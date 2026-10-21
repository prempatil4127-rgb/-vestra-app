import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';

// Sound and vibration for the floor: a looping alarm while an order is waiting to be started, and a short alert
// (the late warning). Plays as an alarm on Android so it rings with media volume down. In a browser, sound starts only
// after the first tap on the page (browsers block it before that); the app taps Go online first, so it's allowed.

final _loop = AudioPlayer();
final _once = AudioPlayer();
bool _ringing = false;
Timer? _buzz;

final _alarm = AudioContext(
  android: const AudioContextAndroid(
    usageType: AndroidUsageType.alarm,
    contentType: AndroidContentType.sonification,
    audioFocus: AndroidAudioFocus.gainTransientMayDuck,
    stayAwake: true,
  ),
);

/// Rings (sound plus a vibration every second) while [on]; stops otherwise.
Future<void> ring(bool on) async {
  if (on == _ringing) return;
  _ringing = on;
  _buzz?.cancel();
  try {
    if (on) {
      _buzz = Timer.periodic(const Duration(seconds: 1), (_) => HapticFeedback.heavyImpact());
      await _loop.setAudioContext(_alarm);
      await _loop.setReleaseMode(ReleaseMode.loop);
      await _loop.play(AssetSource('siren.wav'));
    } else {
      await _loop.stop();
    }
  } catch (_) {
    _ringing = false; // e.g. sound blocked before a tap; the next refresh tries again
  }
}

/// One short alert: about a second of the alarm and a strong vibration.
Future<void> alertOnce() async {
  HapticFeedback.heavyImpact();
  try {
    await _once.setAudioContext(_alarm);
    await _once.play(AssetSource('siren.wav'));
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    await _once.stop();
  } catch (_) {}
}
