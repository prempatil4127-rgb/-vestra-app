import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'pages.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initBackend();
  runApp(const StoreConsoleApp());
}

class StoreConsoleApp extends StatelessWidget {
  const StoreConsoleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Vestra Store Console',
        debugShowCheckedModeBanner: false,
        theme: vestraTheme(Brightness.light),
        darkTheme: vestraTheme(Brightness.dark),
        home: const Root(),
      );
}

/// Signed out: phone sign-in. Signed in: Store Console for the person's store and role, or a "not on a store team"
/// screen. Access is checked again every minute, so someone central removes loses it within a minute (and every
/// server call is refused straight away).
class Root extends StatelessWidget {
  const Root({super.key});

  @override
  Widget build(BuildContext context) => StreamBuilder<AuthState>(
        stream: authChanges,
        builder: (context, _) {
          if (!signedIn) {
            return const PhoneLogin(
              badge: Align(alignment: Alignment.centerLeft, child: Wordmark(size: 30, suffix: 'store')),
              title: 'For Vestra dark store teams.',
              subtitle: 'Sign in with the mobile number your Vestra lead added to your store.',
            );
          }
          return Live<Json>(
            key: ValueKey(Supabase.instance.client.auth.currentUser?.id),
            every: const Duration(minutes: 1),
            load: () async {
              try {
                return asJson(await api('store_console_me'));
              } catch (e) {
                if ('$e'.contains('NOT_ALLOWED') || '$e'.contains('NO_STORE')) return {'denied': true};
                rethrow;
              }
            },
            builder: (context, me, _) => me['denied'] == true
                ? const _NotOnStoreTeam()
                : Shell(
                    me: me,
                    title: 'store',
                    subtitle: '${asJson(me['store'])['code']} · ${roleLabel(me['role'])}',
                    pages: storePages(me),
                  ),
          );
        },
      );
}

class _NotOnStoreTeam extends StatelessWidget {
  const _NotOnStoreTeam();

  @override
  Widget build(BuildContext context) => const Scaffold(
        body: MessagePanel(
          icon: Icons.lock_outline_rounded,
          title: 'This app is for Vestra store teams',
          body: 'Your number isn\'t on a store team. Ask your store manager or Vestra lead to add you, then sign in again.',
          action: 'Sign out',
          onAction: signOut,
        ),
      );
}
