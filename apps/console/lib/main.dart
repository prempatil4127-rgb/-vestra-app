import 'package:flutter/material.dart';
import 'package:vetsra_core/vetsra_core.dart';

import 'brand.dart';
import 'ops.dart';
import 'ui.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initBackend();
  runApp(const ConsoleApp());
}

class ConsoleApp extends StatelessWidget {
  const ConsoleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Vetsra Console',
    debugShowCheckedModeBanner: false,
    theme: vetsraTheme(Brightness.light),
    darkTheme: vetsraTheme(Brightness.dark),
    home: const Root(),
  );
}

/// Vetsra staff get the ops pages; brand accounts get the brand portal.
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
            child: Wordmark(size: 30, suffix: 'console'),
          ),
          title: 'Vetsra Console',
          subtitle: 'For the Vetsra team and partner brands. Sign in with your registered mobile number.',
        );
      }
      return Live<Json>(
        key: ValueKey(Supabase.instance.client.auth.currentUser?.id),
        load: loadMe,
        builder: (context, me, _) => switch (me['role']) {
          'ops' || 'admin' => Shell(
            me: me,
            pages: opsPages(admin: me['role'] == 'admin'),
          ),
          'brand_user' => Shell(me: me, pages: brandPages),
          _ => Scaffold(
            body: MessagePanel(
              icon: Icons.lock_outline_rounded,
              title: 'This console is for the Vetsra team and partner brands',
              body: 'Ask a Vetsra admin to give your number access.',
              action: 'Sign out',
              onAction: signOut,
            ),
          ),
        },
      );
    },
  );
}
