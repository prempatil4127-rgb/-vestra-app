import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

class ConsolePage {
  const ConsolePage(this.label, this.icon, this.builder, {this.group});
  final String label;
  final IconData icon;
  final WidgetBuilder builder;

  /// The sidebar section it sits in (e.g. 'Riders'); none sits at the top, above the sections.
  final String? group;
}

/// Side navigation in sections + content. Narrow windows show icons only, with a line between sections.
class Shell extends StatefulWidget {
  const Shell({super.key, required this.me, required this.pages});
  final Json me;
  final List<ConsolePage> pages;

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
    final wide = MediaQuery.sizeOf(context).width >= 1000;
    final c = context.colors;
    final brands = asList(widget.me['brands']);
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
          onTap: () => _go(i),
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

    return Scaffold(
      body: Row(
        children: [
          Container(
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
                            const Wordmark(size: 24, suffix: 'console'),
                            const SizedBox(height: 4),
                            Text(
                              brands.isNotEmpty ? brands.first['name'] as String : humanize(widget.me['role'] as String),
                              style: context.text.bodySmall,
                            ),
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
          ),
          const VerticalDivider(width: 1),
          Expanded(
            child: _PageArg(
              arg: _arg,
              child: KeyedSubtree(
                key: ValueKey('$_index/$_opened'),
                child: Builder(builder: (context) => widget.pages[_index].builder(context)),
              ),
            ),
          ),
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
    return ListView(
      padding: const EdgeInsets.fromLTRB(28, 24, 28, 40),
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
}) {
  final text = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 420,
        child: TextField(
          controller: text,
          autofocus: true,
          minLines: multiline ? 3 : 1,
          maxLines: multiline ? 8 : 1,
          decoration: InputDecoration(hintText: hint),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(80, 44)),
          onPressed: () => Navigator.pop(context, text.text),
          child: const Text('Save'),
        ),
      ],
    ),
  ).whenComplete(text.dispose);
}

/// Rupee amount typed by a person ("1299" or "1,299.50") to paise. Null if it isn't a number.
int? paiseFrom(String text) {
  final v = double.tryParse(text.replaceAll(',', '').replaceAll('₹', '').trim());
  return v == null ? null : (v * 100).round();
}

/// Picks a JPG, PNG or WebP (up to 5 MB) and uploads it into [folder]. Returns its storage path, or null
/// if the person cancels.
Future<String?> pickAndUploadImage(String folder) async {
  final file = (await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['jpg', 'jpeg', 'png', 'webp'])).firstOrNull;
  if (file == null) return null;
  final bytes = await file.readAsBytes();
  if (bytes.length > 5 * 1024 * 1024) throw ApiException('TOO_BIG', 'That photo is over 5 MB. Use a smaller one.');
  return uploadImage(folder, bytes, file.name.split('.').last);
}

/// A picture setting in a form: preview, upload, paste a link, or clear.
class ImageField extends StatefulWidget {
  const ImageField({super.key, required this.value, required this.onChanged, this.folder = 'vestra', this.hint});
  final String? value;
  final ValueChanged<String?> onChanged;
  final String folder;
  final String? hint;

  @override
  State<ImageField> createState() => _ImageFieldState();
}

class _ImageFieldState extends State<ImageField> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final v = widget.value;
    return Row(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Container(
            width: 88,
            height: 66,
            color: c.tint,
            child: _busy
                ? const Loader()
                : v == null
                    ? Icon(Icons.image_outlined, color: c.muted)
                    : Image.network(imageUrl(v), fit: BoxFit.cover, errorBuilder: (_, _, _) => Icon(Icons.broken_image_outlined, color: c.muted)),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Wrap(
            spacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton.icon(
                icon: const Icon(Icons.upload_rounded),
                label: const Text('Upload'),
                onPressed: _busy
                    ? null
                    : () async {
                        setState(() => _busy = true);
                        final path = await attempt(context, () => pickAndUploadImage(widget.folder));
                        if (mounted) setState(() => _busy = false);
                        if (path != null) widget.onChanged(path);
                      },
              ),
              TextButton.icon(
                icon: const Icon(Icons.link_rounded),
                label: const Text('Link'),
                onPressed: () async {
                  final link = await askText(context, 'Picture link', hint: 'https://…', initial: v ?? '');
                  if (link == null) return;
                  if (link.trim().isNotEmpty && !link.trim().startsWith('https://')) {
                    if (context.mounted) showNote(context, 'Links start with https://');
                    return;
                  }
                  widget.onChanged(link.trim().isEmpty ? null : link.trim());
                },
              ),
              if (v != null) TextButton(onPressed: () => widget.onChanged(null), child: const Text('Clear')),
              if (widget.hint != null) Text(widget.hint!, style: context.text.bodySmall),
            ],
          ),
        ),
      ],
    );
  }
}
