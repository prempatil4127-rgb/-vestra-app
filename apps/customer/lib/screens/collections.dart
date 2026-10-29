import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'effects.dart';
import 'poll.dart';
import 'share.dart';
import 'shop.dart';

/// Named boards of saved pieces ("Goa trip", "Wedding guest").
class CollectionsScreen extends StatelessWidget {
  const CollectionsScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Collections')),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => _newCollection(context),
          icon: const Icon(Icons.create_new_folder_outlined),
          label: const Text('New collection'),
        ),
        body: ListenableBuilder(
          listenable: app,
          builder: (context, _) => app.collections.isEmpty
              ? const MessagePanel(
                  icon: Icons.collections_bookmark_outlined,
                  title: 'No collections yet',
                  body: 'Group pieces you like, say for a trip or a wedding. Tap "Save to collection" on any product.',
                )
              : GridView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 220, mainAxisSpacing: 14, crossAxisSpacing: 14, childAspectRatio: 0.78),
                  itemCount: app.collections.length,
                  itemBuilder: (context, i) => _CollectionTile(collection: app.collections[i]),
                ),
        ),
      );
}

class _CollectionTile extends StatelessWidget {
  const _CollectionTile({required this.collection});
  final Json collection;

  @override
  Widget build(BuildContext context) {
    final n = (collection['product_ids'] as List).length;
    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => CollectionScreen(id: collection['id'] as String))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
          child: ProductSwatch(hex: null, image: collection['cover'] as String?, category: 'women', radius: 18),
        ),
        const SizedBox(height: 8),
        Text(collection['name'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
        Text(_pieces(n), style: context.text.bodySmall?.copyWith(color: context.colors.muted)),
      ]),
    );
  }
}

/// One collection's pieces, as the shop's own cards. Share, rename or delete from the top bar.
class CollectionScreen extends StatelessWidget {
  const CollectionScreen({super.key, required this.id});
  final String id;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final col = app.collections.where((c) => c['id'] == id).firstOrNull;
          if (col == null) return const Scaffold();
          final ids = [for (final p in col['product_ids'] as List) '$p'];
          return Scaffold(
            appBar: AppBar(title: Text(col['name'] as String), actions: [
              PopupMenuButton<String>(
                onSelected: (v) => switch (v) {
                  'rename' => _rename(context, col),
                  _ => _delete(context, col),
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'rename', child: Text('Rename')),
                  PopupMenuItem(value: 'delete', child: Text('Delete collection')),
                ],
              ),
            ]),
            body: ids.isEmpty
                ? const MessagePanel(
                    icon: Icons.add_photo_alternate_outlined,
                    title: 'This collection is empty',
                    body: 'Open any product and tap "Save to collection".',
                  )
                : FutureBuilder<List<Json>>(
                    // Keyed by the pieces, so taking one out refreshes the grid.
                    key: ValueKey(ids.join()),
                    future: api('browse', {'p_store': app.storeId, 'p_ids': ids, 'p_limit': 200}).then(asList),
                    builder: (context, snap) {
                      if (snap.hasError) return Center(child: Text('${snap.error}'));
                      if (!snap.hasData) return const SkeletonGrid();
                      final order = {for (final (i, id) in ids.indexed) id: i};
                      final cards = [...snap.data!]..sort((a, b) => (order[a['id']] ?? 0).compareTo(order[b['id']] ?? 0));
                      return Column(children: [
                        Expanded(
                          child: GridView.builder(
                            padding: const EdgeInsets.all(16),
                            gridDelegate: productGridDelegate,
                            itemCount: cards.length,
                            itemBuilder: (context, i) => ProductCard(product: cards[i]),
                          ),
                        ),
                        SafeArea(
                          top: false,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                            child: Row(children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => shareCollection(context, col['name'] as String, cards),
                                  icon: const Icon(Icons.ios_share_rounded),
                                  label: const Text('Share'),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: FilledButton.icon(
                                  // Friends on Vestra vote fire or no on each piece, by a code.
                                  onPressed: () => attempt(context, () async {
                                    final poll = asJson(await api('poll_create', {'p_collection': id}));
                                    if (!context.mounted) return;
                                    await Navigator.push(
                                        context, MaterialPageRoute(builder: (_) => PollScreen(code: poll['code'] as String)));
                                  }),
                                  icon: const Icon(Icons.how_to_vote_outlined),
                                  label: const Text('Ask friends'),
                                ),
                              ),
                            ]),
                          ),
                        ),
                      ]);
                    },
                  ),
          );
        },
      );

  Future<void> _rename(BuildContext context, Json col) async {
    final name = await _askName(context, 'Rename collection', col['name'] as String);
    if (name != null && context.mounted) await attempt(context, () => app.renameCollection(id, name));
  }

  Future<void> _delete(BuildContext context, Json col) async {
    if (!await confirm(context, 'Delete "${col['name']}"?', 'The pieces stay on Vestra; only this collection goes.',
        yes: 'Delete', no: 'Keep')) {
      return;
    }
    if (!context.mounted) return;
    await attempt(context, () => app.deleteCollection(id));
    if (context.mounted) Navigator.pop(context);
  }
}

Future<void> _newCollection(BuildContext context, {String? product}) async {
  final name = await _askName(context, 'New collection', '');
  if (name != null && context.mounted) await attempt(context, () => app.createCollection(name, product: product));
}

Future<String?> _askName(BuildContext context, String title, String initial) =>
    showDialog<String>(context: context, builder: (_) => _NameDialog(title: title, initial: initial));

// Owns its text box, so the box lives until the dialog has finished closing.
class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.initial});
  final String title, initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _field = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          controller: _field,
          autofocus: true,
          maxLength: 40,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(hintText: 'e.g. Goa trip'),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, _field.text), child: const Text('Save')),
        ],
      );
}

/// The product page's "Save to collection": tick the collections this piece belongs in, or start a new one.
Future<void> showSaveToCollection(BuildContext context, String product) => showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) => SafeArea(
          child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 16), children: [
            Text('Save to collection', style: context.text.titleLarge),
            const SizedBox(height: 8),
            for (final c in app.collections)
              CheckboxListTile(
                value: (c['product_ids'] as List).contains(product),
                onChanged: (_) => attempt(context, () => app.toggleInCollection(c['id'] as String, product)),
                title: Text(c['name'] as String, style: context.text.titleSmall),
                subtitle: Text(_pieces((c['product_ids'] as List).length)),
                secondary: SizedBox(
                  width: 44,
                  height: 44,
                  child: ProductSwatch(hex: null, image: c['cover'] as String?, category: 'women', radius: 10),
                ),
              ),
            ListTile(
              leading: const Icon(Icons.add_rounded),
              title: const Text('New collection'),
              onTap: () => _newCollection(context, product: product),
            ),
          ]),
        ),
      ),
    );

String _pieces(int n) => '$n piece${n == 1 ? '' : 's'}';
