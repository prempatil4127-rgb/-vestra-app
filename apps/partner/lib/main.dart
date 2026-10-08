import 'package:flutter/material.dart';
import 'package:vetsra_core/vetsra_core.dart';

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
        title: 'Vetsra Partner',
        debugShowCheckedModeBanner: false,
        theme: vetsraTheme(Brightness.light),
        darkTheme: vetsraTheme(Brightness.dark),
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
              title: 'For Vetsra riders and store teams.',
              subtitle: 'Sign in with the mobile number registered with your Vetsra lead.',
            );
          }
          return Live<Json>(
            key: ValueKey(Supabase.instance.client.auth.currentUser?.id),
            load: loadMe,
            builder: (context, me, _) => switch (me['role']) {
              'rider' => RiderHome(me: me),
              'store_staff' || 'store_manager' => StoreHome(me: me),
              _ => const NotForYou(),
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
          title: 'This app is for Vetsra riders and store teams',
          body: 'Shopping? Use the Vetsra app. Joining as a rider? Ask your Vetsra lead to add your number.',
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
