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
          // A number that isn't on any Vestra team yet can apply to sell on Vestra, if it chooses to.
          'customer' => _NotOnTeam(me: me, onDone: reload),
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

/// A number that isn't on a Vestra team (usually a shopper's). Says so, and offers the brand application rather than
/// opening it straight away, since applying turns this number into a brand login.
class _NotOnTeam extends StatefulWidget {
  const _NotOnTeam({required this.me, required this.onDone});
  final Json me;
  final VoidCallback onDone;

  @override
  State<_NotOnTeam> createState() => _NotOnTeamState();
}

class _NotOnTeamState extends State<_NotOnTeam> {
  bool _applying = false;

  @override
  Widget build(BuildContext context) {
    if (_applying) {
      return Stack(children: [
        BrandSignUp(me: widget.me, onDone: widget.onDone),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: IconButton(
              tooltip: 'Back',
              icon: const Icon(Icons.arrow_back_rounded),
              onPressed: () => setState(() => _applying = false),
            ),
          ),
        ),
      ]);
    }
    final c = context.colors;
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.lock_outline_rounded, size: 44, color: c.muted),
              const SizedBox(height: 14),
              Text('This number isn\'t on a Vestra team', textAlign: TextAlign.center, style: context.text.titleLarge),
              const SizedBox(height: 6),
              Text(
                '+${widget.me['phone']} is a shopper account. The console is for the Vestra team and partner brands: '
                'ask a Vestra admin for access, or apply to sell your brand on Vestra.',
                textAlign: TextAlign.center,
                style: context.text.bodyMedium?.copyWith(color: c.muted),
              ),
              const SizedBox(height: 22),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () => setState(() => _applying = true),
                  child: const Text('Apply to sell on Vestra'),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton(onPressed: signOut, child: const Text('Sign out')),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
