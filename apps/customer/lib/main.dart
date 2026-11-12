import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vestra_core/vestra_core.dart';

import 'screens/address.dart';
import 'screens/diwali_art.dart';
import 'screens/season.dart';
import 'screens/tabs.dart';
import 'screens/start.dart';
import 'state.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initBackend();
  // The last look seen, so the launch and sign-in match it before the server answers.
  app.seasonMode.value = (await SharedPreferences.getInstance()).getString(seasonKey) ?? 'default';
  runApp(const CustomerApp());
}

class CustomerApp extends StatelessWidget {
  const CustomerApp({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: app.seasonMode,
        // Dark only, in Vestra's colours. A festival look adds its art and animations, not new colours.
        builder: (context, season, _) => MaterialApp(
          title: 'Vestra',
          debugShowCheckedModeBanner: false,
          theme: _withTamil(
              season == 'diwali' ? vestraTheme(Brightness.dark).copyWith(pageTransitionsTheme: _archPages) : vestraTheme(Brightness.dark)),
          builder: (context, child) {
            Loader.art = season == 'diwali' ? const DiyaLoader() : null;
            return PhoneFrame(child: _Intro(child: child!));
          },
          home: const Root(),
        ),
      );
}

/// Tamil letters fall back to Noto Sans Tamil, bundled with this app only, after the shared Devanagari fallback.
ThemeData _withTamil(ThemeData t) {
  final fallback = [...?t.textTheme.bodyMedium?.fontFamilyFallback, 'Noto Sans Tamil'];
  return t.copyWith(
    textTheme: t.textTheme.apply(fontFamilyFallback: fallback),
    primaryTextTheme: t.primaryTextTheme.apply(fontFamilyFallback: fallback),
  );
}

// iPhones keep their own transition, because it carries the swipe to go back.
const _archPages = PageTransitionsTheme(builders: {
  TargetPlatform.android: ArchPageTransitions(),
  TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
  TargetPlatform.macOS: ArchPageTransitions(),
  TargetPlatform.windows: ArchPageTransitions(),
  TargetPlatform.linux: ArchPageTransitions(),
  TargetPlatform.fuchsia: ArchPageTransitions(),
});

/// The first two seconds of every launch: the wordmark builds itself letter by letter, the dot drops in and settles,
/// and the promise fades up. In the Diwali look a lamp lights above it, under fireworks and falling petals. The app loads
/// underneath, so this covers the wait rather than adding one. Skipped when the phone asks for less motion.
class _Intro extends StatefulWidget {
  const _Intro({required this.child});
  final Widget child;

  @override
  State<_Intro> createState() => _IntroState();
}

class _IntroState extends State<_Intro> with SingleTickerProviderStateMixin {
  bool _done = false;
  late final _t = AnimationController(vsync: this, duration: Duration(milliseconds: isDiwali ? 2800 : 2200))
    ..forward().whenComplete(() {
      if (mounted) setState(() => _done = true);
    });

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  // How far along one beat of the intro is, from 0 to 1, between two points of the timeline.
  double _beat(double from, double to, [Curve curve = Curves.easeOutCubic]) =>
      curve.transform(((_t.value - from) / (to - from)).clamp(0.0, 1.0));

  @override
  Widget build(BuildContext context) {
    if (_done || MediaQuery.of(context).disableAnimations) return widget.child;
    final c = context.colors;
    // The Diwali logo: the wordmark in gold, and its dot a diya flame that lights where the pink dot would land.
    final word = context.text.headlineMedium?.copyWith(
        fontFamily: 'Bricolage Grotesque', package: 'vestra_core', fontSize: 56, fontWeight: FontWeight.w800, letterSpacing: -1.2,
        color: isDiwali ? diwaliGold : null);
    return Stack(children: [
      widget.child,
      IgnorePointer(
        child: AnimatedBuilder(
          animation: _t,
          builder: (context, _) => Opacity(
            opacity: 1 - _beat(0.84, 1, Curves.easeIn),
            // Material, not a plain box: the intro sits above the app's pages, so its text needs a text style of its own.
            child: Material(
              color: c.bg,
              child: Stack(fit: StackFit.expand, children: [
                if (isDiwali) DiwaliIntroSky(progress: _t.value),
                Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (isDiwali) ...[DiwaliIntroLamp(progress: _t.value), const SizedBox(height: 12)],
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    for (final (i, letter) in 'vestra'.split('').indexed)
                      Opacity(
                        opacity: _beat(0.04 + i * 0.045, 0.24 + i * 0.045),
                        child: Transform.translate(
                          offset: Offset(0, 26 * (1 - _beat(0.04 + i * 0.045, 0.3 + i * 0.045))),
                          child: Text(letter, style: word),
                        ),
                      ),
                    if (isDiwali)
                      DiwaliLogoFlame(lit: _beat(0.38, 0.62, Curves.easeOutBack), progress: _t.value)
                    // The dot falls from above and lands with a small bounce.
                    else Opacity(
                      opacity: _beat(0.38, 0.42),
                      child: Transform.translate(
                        offset: Offset(0, -80 * (1 - _beat(0.38, 0.62, Curves.bounceOut))),
                        child: Text('.', style: word?.copyWith(color: c.accent)),
                      ),
                    ),
                  ]),
                  const SizedBox(height: 10),
                  Opacity(
                    opacity: _beat(0.56, 0.76),
                    child: Transform.translate(
                      offset: Offset(0, 12 * (1 - _beat(0.56, 0.78))),
                      child: Text(isDiwali ? 'Dressed for Diwali. At your door.' : 'Dressed for tonight. At your door.',
                          style: editorial(context, size: 22, italic: true, color: c.muted)),
                    ),
                  ),
                ]),
                ),
              ]),
            ),
          ),
        ),
      ),
    ]);
  }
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
            if (app.settings['maintenance'] == true) return const _Maintenance();
            if (app.build > 0 && app.build < ((app.settings['min_app_build'] as num?) ?? 0)) {
              final link = _updateUrl() != null;
              return Scaffold(
                body: MessagePanel(
                  icon: Icons.system_update_rounded,
                  title: 'Time for a quick update',
                  body: link
                      ? 'This version of Vestra can\'t place orders any more. Tap Update to get the new one. It takes a minute.'
                      : 'This version of Vestra can\'t place orders any more. Update it from the Play Store or App Store. It takes a minute.',
                  action: link ? 'Update' : null,
                  onAction: link ? _openUpdate : null,
                ),
              );
            }
            if ((app.me?['full_name'] as String?)?.isNotEmpty != true) return const ProfileSetup();
            if (app.me?['shop_for'] == null) return const StyleQuiz();
            if (app.addresses.isEmpty) return const AddressPicker(first: true);
            return const _UpdatePrompt(child: MainTabs());
          },
        ),
      );
}

/// Where Update goes (app_update_url in Console > Settings, the APK while the app is outside the Play Store); null when
/// not set or on the web, which is always current.
String? _updateUrl() {
  final url = app.settings['app_update_url'];
  return !kIsWeb && url is String && url.startsWith('https://') ? url : null;
}

Future<void> _openUpdate() => launchUrl(Uri.parse(_updateUrl()!), mode: LaunchMode.externalApplication);

/// Ops set a newer build in Console > Settings (latest_app_build): offers it once per launch, with Later to carry on.
class _UpdatePrompt extends StatefulWidget {
  const _UpdatePrompt({required this.child});
  final Widget child;

  @override
  State<_UpdatePrompt> createState() => _UpdatePromptState();
}

class _UpdatePromptState extends State<_UpdatePrompt> {
  static bool _asked = false;

  @override
  void initState() {
    super.initState();
    final newer = app.build > 0 && app.build < ((app.settings['latest_app_build'] as num?) ?? 0);
    if (_asked || !newer || _updateUrl() == null) return;
    _asked = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          icon: const Icon(Icons.system_update_rounded),
          title: const Text('A new Vestra is here'),
          content: const Text('Update to get the newest features and fixes. It takes a minute.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Later')),
            FilledButton(
              onPressed: () {
                Navigator.pop(context);
                _openUpdate();
              },
              child: const Text('Update'),
            ),
          ],
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Ops switched on maintenance in Console > Settings. Try again reloads the settings.
class _Maintenance extends StatelessWidget {
  const _Maintenance();

  @override
  Widget build(BuildContext context) => Scaffold(
        body: MessagePanel(
          icon: Icons.construction_rounded,
          title: 'Back soon',
          body: app.settings['maintenance_message'] as String? ?? "We're making Vestra better. Back in a few minutes.",
          action: 'Try again',
          onAction: () => attempt(context, app.load),
        ),
      );
}
