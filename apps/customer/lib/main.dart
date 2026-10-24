import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'screens/address.dart';
import 'screens/home.dart';
import 'screens/start.dart';
import 'state.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initBackend();
  runApp(const CustomerApp());
}

class CustomerApp extends StatelessWidget {
  const CustomerApp({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: app.appearanceMode,
        builder: (context, appearance, _) => MaterialApp(
          title: 'Vestra',
          debugShowCheckedModeBanner: false,
          theme: vestraTheme(Brightness.light),
          darkTheme: vestraTheme(Brightness.dark),
          themeMode: switch (appearance) { 'light' => ThemeMode.light, 'dark' => ThemeMode.dark, _ => ThemeMode.system },
          builder: (context, child) => PhoneFrame(child: child!),
          home: const Root(),
        ),
      );
}

/// Signed out -> login. Signed in -> load profile and addresses, then ask for whatever is missing.
class Root extends StatelessWidget {
  const Root({super.key});

  @override
  Widget build(BuildContext context) => StreamBuilder<AuthState>(
        stream: authChanges,
        builder: (context, _) {
          if (!signedIn) {
            app.reset();
            return const PhoneLogin(
              badge: Align(alignment: Alignment.centerLeft, child: Wordmark(size: 34)),
              title: 'Fashion, beauty and home decor in under 15 minutes.',
              subtitle: 'From stores near you in Pune. Try it on at the door and pay only for what you keep.',
            );
          }
          return const _Ready();
        },
      );
}

class _Ready extends StatelessWidget {
  const _Ready();

  @override
  Widget build(BuildContext context) => Live<void>(
        load: app.load,
        builder: (context, _, _) => ListenableBuilder(
          listenable: app,
          builder: (context, _) {
            if ((app.me?['full_name'] as String?)?.isNotEmpty != true) return const ProfileSetup();
            if (app.addresses.isEmpty) return const AddressPicker(first: true);
            return const HomeScreen();
          },
        ),
      );
}
