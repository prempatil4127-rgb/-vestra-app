import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import 'api.dart';

// Each app's Firebase settings, passed at build time (see README). Without them push is simply off.
const _appId = String.fromEnvironment('FIREBASE_APP_ID');
const _options = FirebaseOptions(
  appId: _appId,
  apiKey: String.fromEnvironment('FIREBASE_API_KEY'),
  messagingSenderId: String.fromEnvironment('FIREBASE_SENDER_ID'),
  projectId: String.fromEnvironment('FIREBASE_PROJECT_ID'),
);

String? _token;

/// Registers this phone for pushes for whoever is signed in. Safe to call on every sign-in.
/// Mobile only: the web builds are for the console and testing.
Future<void> setupPush() async {
  if (kIsWeb || _appId.isEmpty) return;
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: _options);
      FirebaseMessaging.instance.onTokenRefresh.listen(_register);
    }
    await FirebaseMessaging.instance.requestPermission();
    final token = await FirebaseMessaging.instance.getToken();
    if (token != null) await _register(token);
  } catch (e) {
    // Push is a nice-to-have: the apps refresh themselves, so a failure here mustn't block sign-in.
    debugPrint('push setup failed: $e');
  }
}

Future<void> _register(String token) async {
  _token = token;
  await api('register_push_token', {
    'p_token': token,
    'p_platform': defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android',
  });
}

/// Stops pushes to this phone for the account that's signing out.
Future<void> forgetPush() async {
  final token = _token;
  if (token == null) return;
  _token = null;
  try {
    await api('unregister_push_token', {'p_token': token});
  } catch (_) {
    // Offline: the token moves to the next person who signs in on this phone anyway.
  }
}
