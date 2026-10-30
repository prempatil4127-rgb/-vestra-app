import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'look.dart';

/// A creator's post photo, from the public creators bucket.
String creatorPhotoUrl(String path) => '$supabaseUrl/storage/v1/object/public/creators/$path';

/// The look's own photo: a creator's upload, or else the first piece's photo.
Widget lookPhoto(Json look) => look['creator_photo'] is String
    ? Image.network(creatorPhotoUrl(look['creator_photo'] as String), fit: BoxFit.cover,
        errorBuilder: (_, _, _) => ProductSwatch(hex: null, image: look['image'] as String?, radius: 0))
    : ProductSwatch(hex: null, image: look['image'] as String?, radius: 0);

/// "Become a Vestra influencer": apply, then wait for the review, then post looks from the creator studio.
class CreatorScreen extends StatelessWidget {
  const CreatorScreen({super.key});

  @override
  Widget build(BuildContext context) => Live<Json?>(
        load: () async {
          final me = await api('my_creator');
          return me == null ? null : asJson(me);
        },
        builder: (context, me, reload) => Scaffold(
          appBar: AppBar(title: Text(me?['status'] == 'approved' ? 'Creator studio' : 'Vestra influencers')),
          body: switch (me?['status']) {
            'approved' => _Studio(me: me!, reload: reload),
            'pending' => MessagePanel(
                icon: Icons.hourglass_top_rounded,
                title: 'Thanks, @${me!['handle']}',
                body: 'We\'re looking at your profile. You\'ll hear from us in a day or two.',
              ),
            _ => _Apply(previous: me, reload: reload),
          },
        ),
      );
}

class _Apply extends StatefulWidget {
  const _Apply({required this.previous, required this.reload});
  final Json? previous;
  final Future<void> Function() reload;

  @override
  State<_Apply> createState() => _ApplyState();
}

class _ApplyState extends State<_Apply> {
  late final Json p = widget.previous ?? {};
  late final _handle = TextEditingController(text: p['handle'] as String?);
  late final _city = TextEditingController(text: p['city'] as String? ?? 'Pune');
  late final _about = TextEditingController(text: p['about'] as String?);
  late String? _followers = p['followers'] as String?;
  late final Set<String> _niches = {for (final n in (p['niches'] as List? ?? const [])) n as String};

  static const _followerBands = {'under_10k': 'Under 10K', '10k_100k': '10K to 100K', 'over_100k': 'Over 100K'};
  static const _nicheNames = {'fashion': 'Fashion', 'beauty': 'Beauty', 'home': 'Home decor'};

  @override
  void dispose() {
    for (final c in [_handle, _city, _about]) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListView(padding: const EdgeInsets.all(20), children: [
      Text('Become a Vestra influencer', style: editorial(context, size: 32)),
      const SizedBox(height: 8),
      Text('Post your looks on Vestra. Your followers shop every piece and get it at their door in minutes.',
          style: context.text.bodyMedium?.copyWith(color: c.muted)),
      const SizedBox(height: 16),
      for (final (icon, text) in const [
        (Icons.auto_awesome_outlined, 'Your looks show in Explore, under "Styled by creators"'),
        (Icons.shopping_bag_outlined, 'Tag 2 to 8 pieces in each look. Every piece is shoppable.'),
        (Icons.verified_outlined, 'Our team checks every profile before it goes live'),
      ])
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(children: [
            Icon(icon, color: c.accent, size: 20),
            const SizedBox(width: 10),
            Expanded(child: Text(text, style: context.text.bodyMedium)),
          ]),
        ),
      if (p['status'] == 'rejected') ...[
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: c.tint, borderRadius: BorderRadius.circular(12)),
          child: Text('Last time: ${p['review_note'] ?? 'not approved'}. Fix it and apply again.', style: context.text.bodyMedium),
        ),
      ],
      const SizedBox(height: 18),
      TextField(
        controller: _handle,
        decoration: const InputDecoration(labelText: 'Instagram handle', prefixText: '@'),
      ),
      const SizedBox(height: 16),
      const SectionLabel('Followers'),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (final e in _followerBands.entries)
          ChoiceChip(label: Text(e.value), selected: _followers == e.key, onSelected: (_) => setState(() => _followers = e.key)),
      ]),
      const SizedBox(height: 16),
      const SectionLabel('You post about'),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (final e in _nicheNames.entries)
          FilterChip(
            label: Text(e.value),
            selected: _niches.contains(e.key),
            onSelected: (on) => setState(() => on ? _niches.add(e.key) : _niches.remove(e.key)),
          ),
      ]),
      const SizedBox(height: 16),
      TextField(controller: _city, decoration: const InputDecoration(labelText: 'City')),
      const SizedBox(height: 12),
      TextField(
        controller: _about,
        maxLength: 300,
        minLines: 2,
        maxLines: 4,
        decoration: const InputDecoration(labelText: 'Tell us about your style (optional)'),
      ),
      const SizedBox(height: 12),
      BusyButton(
        onPressed: () async {
          await api('creator_apply', {
            'p': {
              'handle': _handle.text.trim(),
              'followers': _followers,
              'niches': _niches.toList(),
              'city': _city.text.trim(),
              'about': _about.text.trim(),
            },
          });
          await widget.reload();
        },
        child: const Text('Apply'),
      ),
    ]);
  }
}

class _Studio extends StatelessWidget {
  const _Studio({required this.me, required this.reload});
  final Json me;
  final Future<void> Function() reload;

  Future<void> _edit(BuildContext context, [Json? look]) async {
    final saved = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => _PostEditor(look: look)));
    if (saved == true) await reload();
  }

  @override
  Widget build(BuildContext context) {
    final looks = asList(me['looks']);
    return ListView(padding: const EdgeInsets.all(16), children: [
      Text('@${me['handle']}', style: context.text.headlineSmall),
      Text('${me['followers']} followers · ${me['sales']} sales · ${rupees(me['earned'] as num)} earned', style: context.text.titleSmall),
      const SizedBox(height: 4),
      Text('Your looks show in Explore under "Styled by creators". You earn ${me['commission_pct']}% on pieces people '
          'buy within 7 days of opening your look. It reaches your Vestra wallet once their return window ends.',
          style: context.text.bodySmall),
      const SizedBox(height: 14),
      FilledButton.icon(onPressed: () => _edit(context), icon: const Icon(Icons.add_rounded), label: const Text('New look')),
      const SizedBox(height: 16),
      if (looks.isEmpty)
        const MessagePanel(icon: Icons.photo_camera_outlined, title: 'No looks yet', body: 'Post your first one: a photo and the pieces in it.')
      else
        for (final l in looks)
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            clipBehavior: Clip.antiAlias,
            child: ListTile(
              leading: SizedBox(width: 48, height: 60, child: ClipRRect(borderRadius: BorderRadius.circular(8), child: lookPhoto(
                  {...l, 'creator_photo': l['image']}))),
              title: Text(l['title'] as String, style: context.text.titleSmall),
              subtitle: Text('${asList(l['products']).length} pieces${l['is_active'] == true ? '' : ' · hidden by Vestra'}'),
              trailing: IconButton(
                tooltip: 'Delete',
                icon: const Icon(Icons.delete_outline_rounded),
                onPressed: () async {
                  await attempt(context, () => api('creator_delete_look', {'p_look': l['id']}));
                  await reload();
                },
              ),
              onTap: () => _edit(context, l),
            ),
          ),
    ]);
  }
}

class _PostEditor extends StatefulWidget {
  const _PostEditor({this.look});
  final Json? look;

  @override
  State<_PostEditor> createState() => _PostEditorState();
}

class _PostEditorState extends State<_PostEditor> {
  late final Json l = widget.look ?? {};
  late final _title = TextEditingController(text: l['title'] as String?);
  late final _line = TextEditingController(text: l['line'] as String?);
  final _find = TextEditingController();
  late String? _photo = l['image'] as String?;
  late String? _video = l['video'] as String?;
  late final List<Json> _pieces = [for (final p in asList(l['products'])) p];
  List<Json> _found = const [];

  @override
  void dispose() {
    for (final c in [_title, _line, _find]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _search(String q) async {
    final found = q.trim().length < 2 ? const <Json>[] : asList(await api('search_suggest', {'p_query': q.trim(), 'p_store': app.storeId}));
    if (mounted) setState(() => _found = [for (final s in found) if (s['kind'] == 'product') s]);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(widget.look == null ? 'New look' : 'Edit look')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          AspectRatio(
            aspectRatio: 4 / 5,
            child: Material(
              color: context.colors.tint,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () async {
                  final path = await attempt(context, () => pickPrivatePhoto(context, 'creators'));
                  if (path != null) setState(() => _photo = path);
                },
                child: _photo == null
                    ? const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.add_a_photo_outlined, size: 36),
                        SizedBox(height: 8),
                        Text('Add your photo'),
                      ]))
                    : Image.network(creatorPhotoUrl(_photo!), fit: BoxFit.cover),
              ),
            ),
          ),
          const SizedBox(height: 8),
          _video == null
              ? OutlinedButton.icon(
                  onPressed: () async {
                    final path = await attempt(context, () => pickPrivateVideo('creators'));
                    if (path != null) setState(() => _video = path);
                  },
                  icon: const Icon(Icons.videocam_outlined),
                  label: const Text('Add a video, up to 60 seconds (optional)'),
                )
              : ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.play_circle_outline_rounded),
                  title: const Text('Video added'),
                  subtitle: const Text('It plays on your look. Your photo shows in Explore.'),
                  trailing: TextButton(onPressed: () => setState(() => _video = null), child: const Text('Remove')),
                ),
          const SizedBox(height: 14),
          TextField(controller: _title, maxLength: 40, decoration: const InputDecoration(labelText: 'Name, e.g. Office, easy')),
          TextField(controller: _line, maxLength: 80, decoration: const InputDecoration(labelText: 'A short line (optional)')),
          const SizedBox(height: 8),
          const SectionLabel('Pieces in this look (2 to 8)'),
          for (final (i, p) in _pieces.indexed)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Text('${i + 1}'),
              title: Text(p['title'] as String),
              trailing: IconButton(
                tooltip: 'Remove',
                icon: const Icon(Icons.close_rounded),
                onPressed: () => setState(() => _pieces.removeAt(i)),
              ),
            ),
          if (_pieces.length < 8) ...[
            TextField(
              controller: _find,
              onChanged: _search,
              decoration: const InputDecoration(labelText: 'Add a piece: type its name', prefixIcon: Icon(Icons.search_rounded)),
            ),
            for (final s in _found.where((s) => !_pieces.any((p) => p['id'] == s['ref'])))
              ListTile(
                dense: true,
                leading: const Icon(Icons.add_rounded),
                title: Text(s['label'] as String),
                onTap: () => setState(() {
                  _pieces.add({'id': s['ref'], 'title': s['label']});
                  _find.clear();
                  _found = const [];
                }),
              ),
          ],
          const SizedBox(height: 16),
          BusyButton(
            onPressed: () async {
              await api('creator_save_look', {
                'p': {
                  'id': l['id'],
                  'title': _title.text.trim(),
                  'line': _line.text.trim(),
                  'image': _photo,
                  'video': _video,
                  'product_ids': [for (final p in _pieces) p['id']],
                },
              });
              if (context.mounted) Navigator.pop(context, true);
            },
            child: const Text('Post'),
          ),
        ]),
      );
}

/// Explore's row of creators' looks, newest first. Hidden while there are none.
class CreatorFeedRow extends StatelessWidget {
  const CreatorFeedRow({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => asList(await api('creator_feed')),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, looks, _) => looks.isEmpty
            ? const SizedBox.shrink()
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
                  child: Text('Styled by creators', style: editorial(context, size: 26)),
                ),
                SizedBox(
                  height: 250,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: looks.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 10),
                    itemBuilder: (context, i) {
                      final l = looks[i];
                      return Semantics(
                        button: true,
                        label: '${l['title']}, by ${asJson(l['creator'])['handle']}${l['video'] != null ? ', video' : ''}',
                        excludeSemantics: true,
                        child: GestureDetector(
                          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => LookScreen(look: l))),
                          child: SizedBox(
                            width: 168,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(16),
                              child: Stack(fit: StackFit.expand, children: [
                                lookPhoto(l),
                                if (l['video'] != null)
                                  const Positioned(top: 10, right: 10, child: Icon(Icons.play_circle_fill_rounded, color: Colors.white)),
                                const DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      stops: [0.45, 1],
                                      colors: [Color(0x00000000), Color(0xB8000000)],
                                    ),
                                  ),
                                ),
                                Positioned(
                                  left: 12,
                                  right: 12,
                                  bottom: 12,
                                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                    Text(l['title'] as String, maxLines: 2, style: editorial(context, size: 22, color: Colors.white)),
                                    Text('@${asJson(l['creator'])['handle']}',
                                        style: context.text.bodySmall?.copyWith(color: Colors.white.withValues(alpha: 0.9))),
                                  ]),
                                ),
                              ]),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ]),
      );
}
