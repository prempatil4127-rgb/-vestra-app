import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';

/// This app's build number (the +N in pubspec), compared with the *_latest_build and min_app_build settings.
Future<int> appBuild() async =>
    // Android APKs split per ABI report 1000 × ABI + build (arm64 build 3 is 2003); keep the pubspec +N ops type in.
    (int.tryParse((await PackageInfo.fromPlatform()).buildNumber) ?? 0) % 1000;

/// Where Update goes (settings[key] in Console > Settings, the APK while the app is outside the Play Store); null when
/// not set, not https or on the web, which is always current.
String? updateUrl(Json settings, String key) {
  final url = settings[key];
  return !kIsWeb && url is String && url.startsWith('https://') ? url : null;
}

Future<void> openUpdate(String url) => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);

/// Ops set a newer build in Console > Settings (settings[buildKey]): offers it once per launch, with Later to carry on.
/// Settings may arrive after the first build (the picker loads them on the side): each new settings map is checked.
class UpdatePrompt extends StatefulWidget {
  const UpdatePrompt({
    super.key,
    required this.settings,
    required this.buildKey,
    required this.urlKey,
    this.title = 'A new version is here',
    required this.child,
  });
  final Json settings;
  final String buildKey;
  final String urlKey;
  final String title;
  final Widget child;

  @override
  State<UpdatePrompt> createState() => _UpdatePromptState();
}

class _UpdatePromptState extends State<UpdatePrompt> {
  static bool _asked = false;

  @override
  void initState() {
    super.initState();
    _check();
  }

  @override
  void didUpdateWidget(UpdatePrompt old) {
    super.didUpdateWidget(old);
    final s = widget.settings, o = old.settings;
    if (s[widget.buildKey] != o[widget.buildKey] || s[widget.urlKey] != o[widget.urlKey]) _check();
  }

  Future<void> _check() async {
    final latest = (widget.settings[widget.buildKey] as num?) ?? 0;
    final url = updateUrl(widget.settings, widget.urlKey);
    if (_asked || url == null || latest <= 0) return;
    final build = await appBuild();
    if (_asked || !mounted || build <= 0 || build >= latest) return;
    _asked = true;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.system_update_rounded),
        title: Text(widget.title),
        content: const Text('Update to get the newest features and fixes. It takes a minute.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Later')),
          FilledButton(
            onPressed: () {
              Navigator.pop(context);
              openUpdate(url);
            },
            child: const Text('Update'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
