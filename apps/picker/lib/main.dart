import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'floor.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initBackend();
  runApp(const PickerApp());
}

/// Vestra Picker: the shop-floor app for pickers, assistant store managers and store managers. Always dark: it's used
/// on a bright warehouse floor and in dim back rooms, and dark keeps the shelf code and the timer the brightest things on
/// screen.
class PickerApp extends StatelessWidget {
  const PickerApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Vestra Picker',
    debugShowCheckedModeBanner: false,
    theme: vestraTheme(Brightness.dark),
    darkTheme: vestraTheme(Brightness.dark),
    themeMode: ThemeMode.dark,
    // Phones and handheld scanners first: on a tablet or browser the whole app, dialogs included, is a phone-shaped
    // column in the middle.
    builder: (context, child) => ColoredBox(
      color: Colors.black,
      child: Center(
        child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 430), child: child),
      ),
    ),
    home: const Root(),
  );
}

/// Signed out: phone sign-in. Signed in: the floor app, or a "not on a store team" screen.
class Root extends StatelessWidget {
  const Root({super.key});

  @override
  Widget build(BuildContext context) => StreamBuilder<AuthState>(
    stream: authChanges,
    builder: (context, _) {
      if (!signedIn) {
        return const PhoneLogin(
          badge: Align(
            alignment: Alignment.centerLeft,
            child: Wordmark(size: 30, suffix: 'picker'),
          ),
          title: 'Pick fast. Pick right.',
          subtitle: 'Sign in with the mobile number your store manager added to the team.',
        );
      }
      return FloorShell(key: ValueKey(Supabase.instance.client.auth.currentUser?.id));
    },
  );
}
