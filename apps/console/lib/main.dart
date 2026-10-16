import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'brand.dart';
import 'brand_account.dart';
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
    title: 'Vestra Console',
    debugShowCheckedModeBanner: false,
    theme: vestraTheme(Brightness.light),
    darkTheme: vestraTheme(Brightness.dark),
    home: const Root(),
  );
}

/// Vestra staff get the ops pages; brand accounts get the brand portal.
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
          title: 'Vestra Console',
          subtitle: 'For the Vestra team and partner brands. Sign in with your registered mobile number.',
        );
      }
      return Live<Json>(
        key: ValueKey(Supabase.instance.client.auth.currentUser?.id),
        load: loadMe,
        builder: (context, me, reload) => switch (me['role']) {
          'ops' || 'admin' => Shell(
            me: me,
            pages: opsPages(admin: me['role'] == 'admin'),
          ),
          'brand_user' => Shell(me: me, pages: brandPages),
          // A number that isn't on any Vestra team yet can apply to sell on Vestra.
          'customer' => BrandSignUp(me: me, onDone: reload),
          _ => Scaffold(
            body: MessagePanel(
              icon: Icons.lock_outline_rounded,
              title: 'This console is for the Vestra team and partner brands',
              body: 'Ask a Vestra admin to give your number access.',
              action: 'Sign out',
              onAction: signOut,
            ),
          ),
        },
      );
    },
  );
}
