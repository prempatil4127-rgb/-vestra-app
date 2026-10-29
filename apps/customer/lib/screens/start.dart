import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'home.dart' show occasionNames;

const languages = {'en': 'English', 'hi': 'हिंदी', 'mr': 'मराठी'};

/// First run: what to call the customer and which language they prefer.
class ProfileSetup extends StatefulWidget {
  const ProfileSetup({super.key});

  @override
  State<ProfileSetup> createState() => _ProfileSetupState();
}

class _ProfileSetupState extends State<ProfileSetup> {
  final _name = TextEditingController();
  final _language = 'en';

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
            // shortcut: the language choice is hidden until the app is translated into Hindi and Marathi.
            const SizedBox(height: 32),
            BusyButton(
              onPressed: () => app.updateProfile(_name.text, _language),
              child: const Text('Continue'),
            ),
          ]),
        ),
      );
}

/// First run, after the name: who they shop for and the vibes they like, so home opens on what suits them.
class StyleQuiz extends StatefulWidget {
  const StyleQuiz({super.key});

  @override
  State<StyleQuiz> createState() => _StyleQuizState();
}

class _StyleQuizState extends State<StyleQuiz> {
  String? _for;
  final _vibes = <String>{};

  static const _choices = [
    ('women', Icons.woman_rounded, 'Women'),
    ('men', Icons.man_rounded, 'Men'),
    ('all', Icons.people_alt_rounded, 'Both'),
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.all(24), children: [
          Row(children: [
            const Wordmark(size: 26),
            const Spacer(),
            TextButton(onPressed: () => attempt(context, () => app.setStyle('all', const [])), child: const Text('Skip')),
          ]),
          const SizedBox(height: 28),
          _Welcome(name: '${app.me?['full_name'] ?? ''}'.trim().split(' ').first),
          const SizedBox(height: 26),
          Text('Who are you shopping for?', style: context.text.headlineMedium),
          const SizedBox(height: 16),
          Row(children: [
            for (final (key, icon, label) in _choices) ...[
              if (key != 'women') const SizedBox(width: 10),
              Expanded(
                child: _Choice(
                  icon: icon,
                  label: label,
                  selected: _for == key,
                  onTap: () => setState(() => _for = key),
                ),
              ),
            ],
          ]),
          const SizedBox(height: 32),
          Text('Pick your vibes', style: context.text.headlineSmall),
          const SizedBox(height: 4),
          Text("We'll show these first. Pick as many as you like.", style: context.text.bodyMedium?.copyWith(color: c.muted)),
          const SizedBox(height: 14),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final e in occasionNames.entries)
              ChoiceChip(
                label: Text(e.value),
                selected: _vibes.contains(e.key),
                onSelected: (on) => setState(() => on ? _vibes.add(e.key) : _vibes.remove(e.key)),
              ),
          ]),
          const SizedBox(height: 36),
          BusyButton(
            onPressed: _for == null ? null : () => app.setStyle(_for!, [..._vibes]),
            child: const Text('Start shopping'),
          ),
        ]),
      ),
    );
  }
}

/// Right after they give their name: a greeting in the magazine serif that rises into place, then one plain line.
class _Welcome extends StatelessWidget {
  const _Welcome({required this.name});
  final String name;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: Duration(milliseconds: MediaQuery.of(context).disableAnimations ? 0 : 900),
        curve: Curves.easeOutCubic,
        builder: (context, t, _) => Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, 18 * (1 - t)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text.rich(
                TextSpan(children: [
                  TextSpan(text: name.isEmpty ? 'Welcome' : 'Welcome, $name'),
                  TextSpan(text: '.', style: TextStyle(color: context.colors.accent)),
                ]),
                style: editorial(context, size: 42),
              ),
              const SizedBox(height: 6),
              Text('Two quick questions, and home is set up for you.',
                  style: context.text.bodyLarge?.copyWith(color: context.colors.muted)),
            ]),
          ),
        ),
      );
}

class _Choice extends StatelessWidget {
  const _Choice({required this.icon, required this.label, required this.selected, required this.onTap});
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(vertical: 18),
          decoration: BoxDecoration(
            color: selected ? c.accent.withValues(alpha: 0.12) : c.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: selected ? c.accent : c.line, width: selected ? 2 : 1),
          ),
          child: Column(children: [
            Icon(icon, size: 34, color: selected ? c.accent : c.muted),
            const SizedBox(height: 6),
            Text(label, style: context.text.titleSmall),
          ]),
        ),
      ),
    );
  }
}
