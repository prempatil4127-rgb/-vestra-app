import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'ui.dart';

// Catalogs: catalog > category > sub-category, side by side. Pick a node to set its rules (size type, GST),
// its catalog manager and its search words, switch it on or off, or add what goes under it.

const sizeTypes = {
  'clothing': 'Clothing sizes (XS to XXL)',
  'kids': 'Kids ages (0-3 m to 14 y)',
  'footwear': 'Shoe sizes (UK 3 to 12)',
  'free': 'One size',
  'shade': 'Shades',
  'volume': 'Pack sizes (ml / g)',
  'none': 'No size',
};

const _levelNames = ['Catalog', 'Category', 'Sub-category'];

class CatalogPage extends StatefulWidget {
  const CatalogPage({super.key});

  @override
  State<CatalogPage> createState() => _CatalogPageState();
}

class _CatalogPageState extends State<CatalogPage> {
  String? _catalog;
  String? _category;
  String? _sub;
  String _filter = '';

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    load: () async => (asList(await api('ops_catalog')), asList(await api('ops_catalog_team'))),
    builder: (context, data, reload) {
      final (tree, team) = data;
      Json? find(List<Json> list, String? id) => list.where((n) => n['id'] == id).firstOrNull;
      final catalog = find(tree, _catalog) ?? tree.firstOrNull;
      final categories = asList(catalog?['children']);
      final category = find(categories, _category);
      final subs = asList(category?['children']);
      final sub = find(subs, _sub);
      final selected = sub ?? category ?? catalog;
      var nodes = 0;
      void count(List<Json> l) {
        for (final n in l) {
          nodes++;
          count(asList(n['children']));
        }
      }

      count(tree);
      final f = _filter.toLowerCase();
      bool matches(Json n) =>
          f.isEmpty ||
          (n['name'] as String).toLowerCase().contains(f) ||
          asList(n['children']).any((k) => matches(asJson(k)));

      Widget column(String title, int level, List<Json> items, String? selectedId, ValueChanged<Json> pick, {Json? parent}) =>
          Expanded(
            child: _Column(
              title: title,
              items: items.where(matches).toList(),
              selectedId: selectedId,
              onPick: pick,
              onAdd: level == 0 || parent != null
                  ? () async {
                      if (await _add(context, level, parent)) await reload();
                    }
                  : null,
              addLabel: 'Add ${_levelNames[level].toLowerCase()}',
              emptyText: parent == null && level > 0
                  ? 'Pick a ${_levelNames[level - 1].toLowerCase()} on the left.'
                  : 'Nothing here yet.',
            ),
          );

      return PageFrame(
        title: 'Catalogs',
        subtitle: '${tree.length} catalogs, $nodes groups in all. Pick a catalog, then a category, then a sub-category. '
            'Rules and the catalog manager pass down unless a group sets its own.',
        actions: [
          SizedBox(
            width: 260,
            child: TextField(
              decoration: const InputDecoration(prefixIcon: Icon(Icons.search_rounded), hintText: 'Find a category'),
              onChanged: (v) => setState(() => _filter = v.trim()),
            ),
          ),
        ],
        children: [
          SizedBox(
            height: 640,
            // Narrow windows scroll sideways instead of squashing the three columns, like the tables do.
            child: LayoutBuilder(
              builder: (context, box) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: box.maxWidth < 1000 ? 1000 : box.maxWidth,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      column('Catalogs', 0, tree, catalog?['id'] as String?, (n) => setState(() {
                        _catalog = n['id'] as String;
                        _category = null;
                        _sub = null;
                      })),
                      const SizedBox(width: 12),
                      column('Categories', 1, categories, _category, (n) => setState(() {
                        _category = n['id'] as String;
                        _sub = null;
                      }), parent: catalog),
                      const SizedBox(width: 12),
                      column('Sub-categories', 2, subs, _sub, (n) => setState(() => _sub = n['id'] as String), parent: category),
                      const SizedBox(width: 12),
                      SizedBox(
                        width: 360,
                        child: selected == null
                            ? const SizedBox()
                            : _Details(key: ValueKey(selected['id']), node: selected, team: team, reload: reload),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );

  Future<bool> _add(BuildContext context, int level, Json? parent) async {
    final name = await askText(
      context,
      parent == null ? 'New catalog' : 'New ${_levelNames[level].toLowerCase()} in ${parent['name']}',
      hint: level == 0 ? 'e.g. Lingerie' : (level == 1 ? 'e.g. Ethnic wear' : 'e.g. Anarkali kurtas'),
    );
    if (name == null || name.trim().isEmpty || !context.mounted) return false;
    final res = await attempt(
      context,
      () => api('ops_save_catalog_node', {
        'p': {'name': name.trim(), 'parent_slug': parent?['slug']},
      }),
    );
    if (res == null) return false;
    setState(() {
      final id = asJson(res)['id'] as String;
      if (level == 0) {
        _catalog = id;
        _category = null;
        _sub = null;
      } else if (level == 1) {
        _category = id;
        _sub = null;
      } else {
        _sub = id;
      }
    });
    return true;
  }
}

class _Column extends StatelessWidget {
  const _Column({
    required this.title,
    required this.items,
    required this.selectedId,
    required this.onPick,
    required this.addLabel,
    required this.emptyText,
    this.onAdd,
  });
  final String title;
  final List<Json> items;
  final String? selectedId;
  final ValueChanged<Json> onPick;
  final VoidCallback? onAdd;
  final String addLabel;
  final String emptyText;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
            child: Row(
              children: [
                Expanded(child: SectionLabel('$title${onAdd == null ? '' : ' · ${items.length}'}')),
                if (onAdd != null) IconButton(tooltip: addLabel, icon: const Icon(Icons.add_rounded), onPressed: onAdd),
              ],
            ),
          ),
          Divider(height: 1, color: c.line),
          Expanded(
            child: items.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text(onAdd == null ? emptyText : 'Nothing here yet.', style: context.text.bodySmall),
                    ),
                  )
                : ListView.builder(
                    itemCount: items.length,
                    itemBuilder: (context, i) {
                      final n = items[i];
                      final on = n['is_active'] == true;
                      final kids = asList(n['children']).length;
                      return ListTile(
                        dense: true,
                        selected: n['id'] == selectedId,
                        selectedTileColor: c.accent.withValues(alpha: 0.08),
                        title: Text(
                          n['name'] as String,
                          style: TextStyle(
                            color: on ? null : c.muted,
                            decoration: on ? null : TextDecoration.lineThrough,
                            fontWeight: n['id'] == selectedId ? FontWeight.w700 : null,
                          ),
                        ),
                        subtitle: Text(
                          [
                            '${n['live']} live',
                            if (kids > 0) '$kids inside',
                            if (n['manager_id'] != null) 'manager set',
                          ].join(' · '),
                          style: context.text.bodySmall,
                        ),
                        trailing: kids > 0 ? const Icon(Icons.chevron_right_rounded, size: 18) : null,
                        onTap: () => onPick(n),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// The picked node: what it holds, its rules, its manager, its search words, and the actions on it.
class _Details extends StatefulWidget {
  const _Details({super.key, required this.node, required this.team, required this.reload});
  final Json node;
  final List<Json> team;
  final Future<void> Function() reload;

  @override
  State<_Details> createState() => _DetailsState();
}

class _DetailsState extends State<_Details> {
  late final _name = TextEditingController(text: widget.node['name'] as String);
  late final _gst = TextEditingController(text: widget.node['gst_rate'] == null ? '' : '${widget.node['gst_rate']}');
  late final _words = TextEditingController(text: ((widget.node['keywords'] as List?) ?? []).join(', '));
  late String? _size = widget.node['size_type'] as String?;
  late String? _manager = widget.node['manager_id'] as String?;

  Json get n => widget.node;

  Future<void> _save(Map<String, dynamic> p) async {
    final res = await attempt(context, () => api('ops_save_catalog_node', {'p': {'id': n['id'], ...p}}));
    if (res != null) await widget.reload();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rules = asJson(n['rules']);
    final level = n['level'] as int;
    final inherited = level > 0;
    String from(String key, String Function(dynamic) show) =>
        rules[key] == null ? 'not set' : '${show(rules[key])}${n[key] == null && inherited ? ' (from above)' : ''}';

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: ListView(
        children: [
          Text(_levelNames[level].toUpperCase(), style: context.text.labelSmall?.copyWith(color: c.muted)),
          const SizedBox(height: 2),
          Text(rules['path'] as String? ?? n['name'] as String, style: context.text.titleMedium),
          const SizedBox(height: 4),
          Text(
            '${n['products']} products, ${n['live']} live · /${n['slug']}',
            style: context.text.bodySmall,
          ),
          const SizedBox(height: 10),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: n['is_active'] == true,
            title: const Text('Show to customers'),
            subtitle: Text(
              n['is_active'] == true ? 'Shown in the app and in search' : 'Hidden, with everything inside it',
              style: context.text.bodySmall,
            ),
            onChanged: (v) => _save({'is_active': v}),
          ),
          const Divider(),
          TextField(controller: _name, decoration: const InputDecoration(labelText: 'Name')),
          const SizedBox(height: 14),
          const SectionLabel('Rules for products here'),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: _size ?? '',
            isExpanded: true,
            decoration: InputDecoration(labelText: 'Size type', helperText: 'Now: ${from('size_type', (v) => sizeTypes[v] ?? v)}'),
            items: [
              DropdownMenuItem(value: '', child: Text(inherited ? 'Same as above' : 'Not set')),
              for (final e in sizeTypes.entries) DropdownMenuItem(value: e.key, child: Text(e.value)),
            ],
            onChanged: (v) => _size = v == '' ? null : v,
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _gst,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: 'Suggested GST %',
              hintText: inherited ? 'Same as above' : '',
              helperText: 'Now: ${from('gst_rate', (v) => '$v%')}. Brands can still pick their own.',
            ),
          ),
          const SizedBox(height: 14),
          const SectionLabel('Catalog manager'),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: _manager ?? '',
            isExpanded: true,
            decoration: InputDecoration(
              labelText: 'Who looks after this',
              helperText: 'Now: ${rules['manager'] ?? 'nobody'}${n['manager_id'] == null && rules['manager'] != null ? ' (from above)' : ''}',
            ),
            items: [
              DropdownMenuItem(value: '', child: Text(inherited ? 'Same as above' : 'Nobody')),
              for (final m in widget.team)
                DropdownMenuItem(value: m['id'] as String, child: Text('${m['name']} · ${humanize(m['role'] as String)}')),
            ],
            onChanged: (v) => _manager = v == '' ? null : v,
          ),
          const SizedBox(height: 14),
          const SectionLabel('Search words'),
          const SizedBox(height: 8),
          TextField(
            controller: _words,
            minLines: 2,
            maxLines: 4,
            decoration: const InputDecoration(
              hintText: 'kurti, ethnic, indian wear',
              helperText: 'Customers who search any of these find products here.',
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: () => _save({
              'name': _name.text.trim(),
              'size_type': _size,
              'gst_rate': _gst.text.trim().isEmpty ? null : num.tryParse(_gst.text.trim()),
              'manager_id': _manager,
              'keywords': _words.text.split(',').map((w) => w.trim()).where((w) => w.isNotEmpty).toList(),
            }),
            child: const Text('Save changes'),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              if ((n['products'] as num) > 0)
                TextButton.icon(
                  icon: const Icon(Icons.drive_file_move_outline, size: 18),
                  label: const Text('Move products'),
                  onPressed: () async {
                    final to = await askText(
                      context,
                      'Move all ${n['products']} products to',
                      hint: 'Category link, e.g. women-kurtas-kurtis',
                    );
                    if (to == null || to.trim().isEmpty || !context.mounted) return;
                    final moved = await attempt(
                      context,
                      () => api('ops_move_catalog_products', {'p_from': n['slug'], 'p_to': to.trim().replaceAll('/', '')}),
                    );
                    if (moved != null && context.mounted) {
                      showNote(context, '$moved products moved.');
                      await widget.reload();
                    }
                  },
                ),
              const Spacer(),
              TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: c.danger),
                icon: const Icon(Icons.delete_outline_rounded, size: 18),
                label: const Text('Remove'),
                onPressed: () async {
                  await attempt(context, () => api('ops_delete_catalog_node', {'p_id': n['id']}));
                  await widget.reload();
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}
