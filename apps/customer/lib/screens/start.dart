import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';

const languages = {'en': 'English', 'hi': 'हिंदी', 'mr': 'मराठी'};

/// First run: what to call the customer and which language they prefer.
class ProfileSetup extends StatefulWidget {
  const ProfileSetup({super.key});

  @override
  State<ProfileSetup> createState() => _ProfileSetupState();
}

class _ProfileSetupState extends State<ProfileSetup> {
  final _name = TextEditingController();
  String _language = 'en';

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          child: ListView(padding: const EdgeInsets.all(24), children: [
            const Wordmark(size: 26),
            const SizedBox(height: 28),
            Text('What should we call you?', style: context.text.headlineMedium),
            const SizedBox(height: 8),
            Text('Your rider sees your first name at the door.',
                style: context.text.bodyLarge?.copyWith(color: context.colors.muted)),
            const SizedBox(height: 24),
            TextField(
              key: const Key('name'),
              controller: _name,
              autofocus: true,
              textCapitalization: TextCapitalization.words,
              autofillHints: const [AutofillHints.name],
              maxLength: 80,
              decoration: const InputDecoration(hintText: 'Full name', counterText: ''),
            ),
            const SizedBox(height: 24),
            Text('Language', style: context.text.titleSmall),
            const SizedBox(height: 8),
            SegmentedButton<String>(
              segments: [for (final e in languages.entries) ButtonSegment(value: e.key, label: Text(e.value))],
              selected: {_language},
              showSelectedIcon: false,
              onSelectionChanged: (s) => setState(() => _language = s.first),
            ),
            const SizedBox(height: 32),
            BusyButton(
              onPressed: () => app.updateProfile(_name.text, _language),
              child: const Text('Continue'),
            ),
          ]),
        ),
      );
}
