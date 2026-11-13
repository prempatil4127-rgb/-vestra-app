import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'rider.dart';
import 'store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initBackend();
  runApp(const PartnerApp());
}

class PartnerApp extends StatelessWidget {
  const PartnerApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Vestra Partner',
        debugShowCheckedModeBanner: false,
        theme: vestraTheme(Brightness.light),
        darkTheme: vestraTheme(Brightness.dark),
        builder: (context, child) => PhoneFrame(child: child!),
        home: const Root(),
      );
}

/// One app for riders and store teams: the account's role decides which home screen opens.
class Root extends StatelessWidget {
  const Root({super.key});

  @override
  Widget build(BuildContext context) => StreamBuilder<AuthState>(
        stream: authChanges,
        builder: (context, _) {
          if (!signedIn) {
            return const PhoneLogin(
              badge: Align(alignment: Alignment.centerLeft, child: Wordmark(size: 30, suffix: 'partner')),
              title: 'For Vestra riders and store teams.',
              subtitle: 'Sign in with the mobile number registered with your Vestra lead.',
            );
          }
          return Live<Json>(
            key: ValueKey(Supabase.instance.client.auth.currentUser?.id),
            load: loadMe,
            builder: (context, me, _) {
              final Widget home = switch (me['role']) {
                'rider' => RiderHome(me: me),
                'store_staff' || 'store_manager' => StoreHome(me: me),
                _ => const NotForYou(),
              };
              if (home is NotForYou) return home;
              return UpdatePrompt(
                settings: asJson(me['settings'] ?? const {}),
                buildKey: 'partner_latest_build',
                urlKey: 'partner_update_url',
                child: home,
              );
            },
          );
        },
      );
}

class NotForYou extends StatelessWidget {
  const NotForYou({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        body: MessagePanel(
          icon: Icons.badge_outlined,
          title: 'This app is for Vestra riders and store teams',
          body: 'Shopping? Use the Vestra app. Joining as a rider? Ask your Vestra lead to add your number.',
          action: 'Sign out',
          onAction: signOut,
        ),
      );
}

Future<void> confirmSignOut(BuildContext context) async {
  if (await confirm(context, 'Sign out?', 'You can sign back in with your mobile number.', yes: 'Sign out', no: 'Stay')) {
    await signOut();
  }
}
