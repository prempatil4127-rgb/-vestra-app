import 'package:flutter/material.dart';

import 'api.dart';
import 'format.dart';
import 'glow.dart';
import 'theme.dart';
import 'widgets.dart';

// The web consoles' frame (Vestra Console, Store Console): sectioned side navigation, page frame, tables, prompts.

class ConsolePage {
  const ConsolePage(this.label, this.icon, this.builder, {this.group});
  final String label;
  final IconData icon;
  final WidgetBuilder builder;

  /// The sidebar section it sits in (e.g. 'Riders'); none sits at the top, above the sections.
  final String? group;
}

/// Side navigation in sections + content, used by Vestra Console and Store Console. Narrow windows show icons only,
/// with a line between sections; phones get a top bar and a slide-out menu instead.
class Shell extends StatefulWidget {
  const Shell({super.key, required this.me, required this.pages, this.title = 'console', this.subtitle});
  final Json me;
  final List<ConsolePage> pages;

  /// Shown after the Vestra wordmark ('console', 'store').
  final String title;

  /// Under the wordmark; by default the person's brand or role.
  final String? subtitle;

  @override
  State<Shell> createState() => _ShellState();
}

/// Opens another console page by its label (e.g. from a dashboard number), with an optional filter for it.
void openPage(BuildContext context, String label, [Json? arg]) =>
    context.findAncestorStateOfType<_ShellState>()?._open(label, arg);

/// The filter the current page was opened with, if any.
Json? pageArg(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_PageArg>()?.arg;

class _PageArg extends InheritedWidget {
  const _PageArg({required this.arg, required super.child});
  final Json? arg;

  @override
  bool updateShouldNotify(_PageArg old) => old.arg != arg;
}

class _ShellState extends State<Shell> {
  int _index = 0;
  Json? _arg;
  int _opened = 0; // a fresh page each time one is opened with a filter
  final Set<String> _openGroups = {};

  void _go(int i, [Json? arg]) => setState(() {
    _index = i;
    _arg = arg;
    _opened++;
    final g = widget.pages[i].group;
    if (g != null) _openGroups.add(g);
  });

  void _open(String label, Json? arg) {
    final i = widget.pages.indexWhere((p) => p.label == label);
    if (i >= 0) _go(i, arg);
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final phone = width < 600;
    final wide = phone || width >= 1000; // the phone menu shows labels too
    final c = context.colors;
    final brands = asList(widget.me['brands']);
    final subtitle = widget.subtitle ??
        (brands.isNotEmpty ? brands.first['name'] as String : humanize(widget.me['role'] as String));
    // Sections in the order their first page appears.
    final groups = <String?, List<int>>{};
    for (var i = 0; i < widget.pages.length; i++) {
      groups.putIfAbsent(widget.pages[i].group, () => []).add(i);
    }

    Widget item(int i) {
      final p = widget.pages[i];
      final selected = i == _index;
      final tile = Material(
        color: selected ? c.accent.withValues(alpha: 0.16) : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () {
            if (phone) Navigator.pop(context); // close the slide-out menu
            _go(i);
          },
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: wide ? 12 : 0, vertical: 9),
            child: Row(
              mainAxisAlignment: wide ? MainAxisAlignment.start : MainAxisAlignment.center,
              children: [
                Icon(p.icon, size: 20, color: selected ? c.accent : c.muted),
                if (wide) ...[
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      p.label,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodyMedium?.copyWith(
                        color: selected ? c.accent : c.ink,
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 1),
        child: wide ? tile : Tooltip(message: p.label, child: tile),
      );
    }

    Widget section(String? name, List<int> pages) {
      if (name == null) return Column(children: [for (final i in pages) item(i)]);
      final current = pages.contains(_index);
      final open = !wide || current || _openGroups.contains(name);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (wide)
            InkWell(
              onTap: () => setState(() => open ? _openGroups.remove(name) : _openGroups.add(name)),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(22, 14, 16, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        name.toUpperCase(),
                        style: context.text.labelSmall?.copyWith(
                          color: current ? c.accent : c.muted,
                          letterSpacing: 1.1,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (!current)
                      Icon(open ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 18, color: c.muted),
                  ],
                ),
              ),
            )
          else
            Divider(height: 18, indent: 18, endIndent: 18, color: c.line),
          if (open) for (final i in pages) item(i),
        ],
      );
    }

    final content = _PageArg(
      arg: _arg,
      child: KeyedSubtree(
        key: ValueKey('$_index/$_opened'),
        child: Builder(builder: (context) => widget.pages[_index].builder(context)),
      ),
    );
    final sidebar = Container(
      width: wide ? 248 : 76,
      color: c.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(wide ? 22 : 0, 22, 12, 14),
            child: wide
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wordmark(size: 24, suffix: widget.title),
                      const SizedBox(height: 4),
                      Text(subtitle, style: context.text.bodySmall),
                    ],
                  )
                : const Center(child: Wordmark(size: 15)),
          ),
          // 20+ pages don't fit a laptop screen: the sections scroll, the wordmark and sign-out stay put.
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: 12),
              children: [for (final e in groups.entries) section(e.key, e.value)],
            ),
          ),
          Divider(height: 1, color: c.line),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: wide
                ? TextButton.icon(
                    onPressed: signOut,
                    icon: const Icon(Icons.logout_rounded),
                    label: Text(widget.me['full_name'] as String? ?? 'Sign out', overflow: TextOverflow.ellipsis),
                  )
                : IconButton(tooltip: 'Sign out', onPressed: signOut, icon: const Icon(Icons.logout_rounded)),
          ),
        ],
      ),
    );
    if (phone) {
      return Scaffold(
        appBar: AppBar(
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(widget.pages[_index].label, style: context.text.titleMedium),
              Text(subtitle, style: context.text.bodySmall),
            ],
          ),
        ),
        drawer: Drawer(width: 270, child: SafeArea(child: sidebar)),
        body: content,
      );
    }
    return Scaffold(
      body: Row(
        children: [
          sidebar,
          const VerticalDivider(width: 1),
          Expanded(child: content),
        ],
      ),
    );
  }
}

/// Page frame: a glowing title banner (the same look as the customer app's home header), the page's actions
/// right-aligned under it, then scrollable content.
class PageFrame extends StatelessWidget {
  const PageFrame({super.key, required this.title, required this.children, this.actions = const [], this.subtitle});
  final String title;
  final String? subtitle;
  final List<Widget> actions;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final p = glowPalette(context.colors.accent);
    final side = MediaQuery.sizeOf(context).width < 600 ? 14.0 : 28.0;
    return ListView(
      padding: EdgeInsets.fromLTRB(side, 24, side, 40),
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: GlowBackdrop(
            palette: p,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 22),
              child: SizedBox(
                width: double.infinity,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: context.text.headlineMedium
                          ?.copyWith(color: Colors.white, shadows: [Shadow(color: p.glow, blurRadius: 20)]),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 4),
                      Text(subtitle!, style: context.text.bodyMedium?.copyWith(color: Colors.white.withValues(alpha: 0.88))),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
        if (actions.isNotEmpty) ...[
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: actions,
          ),
        ],
        const SizedBox(height: 20),
        ...children,
      ],
    );
  }
}

/// A data table that scrolls sideways on narrow screens instead of squashing.
class TableCard extends StatelessWidget {
  const TableCard({super.key, required this.columns, required this.rows, this.empty = 'Nothing here yet.'});
  final List<String> columns;
  final List<DataRow> rows;
  final String empty;

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
    clipBehavior: Clip.antiAlias,
    child: rows.isEmpty
        ? Padding(
            padding: const EdgeInsets.all(24),
            child: Text(empty, style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
          )
        : SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              showCheckboxColumn: false, // rows that open something aren't for multi-select
              headingTextStyle: context.text.labelSmall,
              dataTextStyle: context.text.bodyMedium,
              columns: [for (final c in columns) DataColumn(label: Text(c.toUpperCase()))],
              rows: rows,
            ),
          ),
  );
}

DataCell monoCell(BuildContext context, String text, {Color? color}) =>
    DataCell(Text(text, style: mono(context, color: color)));

/// Asks for one line of text in a dialog.
Future<String?> askText(
  BuildContext context,
  String title, {
  String hint = '',
  String initial = '',
  bool multiline = false,
}) =>
    showDialog<String>(
      context: context,
      builder: (_) => _AskText(title: title, hint: hint, initial: initial, multiline: multiline),
    );

// Owns its controller so it lives until the dialog has fully gone. Disposing it when the result returns broke the
// closing animation on phones, where the keyboard hiding rebuilds the dialog.
class _AskText extends StatefulWidget {
  const _AskText({required this.title, required this.hint, required this.initial, required this.multiline});
  final String title, hint, initial;
  final bool multiline;

  @override
  State<_AskText> createState() => _AskTextState();
}

class _AskTextState extends State<_AskText> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: _text,
            autofocus: true,
            minLines: widget.multiline ? 3 : 1,
            maxLines: widget.multiline ? 8 : 1,
            decoration: InputDecoration(hintText: widget.hint),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
            onPressed: () => Navigator.pop(context, _text.text),
            child: const Text('Save'),
          ),
        ],
      );
}
