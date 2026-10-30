import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'creator.dart';
import 'creator_video.dart';
import 'effects.dart';

/// Creators' looks in three tabs: For you (everyone, followed creators first), Following and Saved. A sliver, so Home's
/// Creators tab and the full-screen hub share it.
class CreatorsHub extends StatefulWidget {
  const CreatorsHub({super.key});

  @override
  State<CreatorsHub> createState() => _CreatorsHubState();
}

class _CreatorsHubState extends State<CreatorsHub> {
  static const _tabs = [('for_you', 'For you'), ('following', 'Following'), ('saved', 'Saved')];
  static const _empty = {
    'for_you': ('No creator looks yet', 'Creators\' videos and looks show up here.', Icons.play_circle_outline_rounded),
    'following': ('No one followed yet', 'Follow creators you like and their new looks land here first.', Icons.person_add_alt_rounded),
    'saved': ('Nothing saved yet', 'Tap the bookmark on a video to keep it here.', Icons.bookmark_border_rounded),
  };
  String _tab = 'for_you';
  int _version = 0;

  @override
  Widget build(BuildContext context) => SliverMainAxisGroup(slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
            child: _Segments(tabs: _tabs, selected: _tab, onSelected: (t) => setState(() => _tab = t)),
          ),
        ),
        if (_tab == 'for_you') SliverToBoxAdapter(child: _SuggestedCreators(key: ValueKey(_version))),
        Live<List<Json>>(
          key: ValueKey('$_tab|$_version'),
          load: () async => asList(await api('creator_tab', {'p_tab': _tab})),
          wrap: (w) => SliverToBoxAdapter(child: SizedBox(height: 320, child: w)),
          placeholder: const SkeletonGrid(padding: EdgeInsets.fromLTRB(16, 0, 16, 24)),
          builder: (context, looks, _) {
            if (looks.isEmpty) {
              final (title, body, icon) = _empty[_tab]!;
              return SliverToBoxAdapter(child: MessagePanel(icon: icon, title: title, body: body));
            }
            return SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 96), // clears the floating pill and the bag bar
              sliver: SliverGrid.builder(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2, childAspectRatio: 0.62, mainAxisSpacing: 12, crossAxisSpacing: 12),
                itemCount: looks.length,
                itemBuilder: (context, i) => CreatorTile(
                  look: looks[i],
                  onTap: () async {
                    await openCreatorLook(context, looks, looks[i]);
                    if (mounted) setState(() => _version++); // likes, saves and follows may have changed
                  },
                ),
              ),
            );
          },
        ),
      ]);
}

/// For you, Following, Saved: one pill, the picked tab raised.
class _Segments extends StatelessWidget {
  const _Segments({required this.tabs, required this.selected, required this.onSelected});
  final List<(String, String)> tabs;
  final String selected;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      height: 42,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: c.tint, borderRadius: BorderRadius.circular(99)),
      child: Row(children: [
        for (final (key, label) in tabs)
          Expanded(
            child: Semantics(
              button: true,
              selected: key == selected,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onSelected(key),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: key == selected ? c.surface : Colors.transparent,
                    borderRadius: BorderRadius.circular(99),
                    boxShadow: key == selected ? const [BoxShadow(color: Color(0x14000000), blurRadius: 6, offset: Offset(0, 2))] : null,
                  ),
                  child: Text(label,
                      style: context.text.labelLarge?.copyWith(
                          color: key == selected ? c.ink : c.muted, fontWeight: key == selected ? FontWeight.w800 : FontWeight.w600)),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}

/// A row of creators the shopper doesn't follow yet, each with Follow. Hidden when there are none.
class _SuggestedCreators extends StatelessWidget {
  const _SuggestedCreators({super.key});

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => asList(await api('creators_to_follow')),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, creators, _) => creators.isEmpty
            ? const SizedBox.shrink()
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: Text('Creators you might like', style: context.text.titleMedium),
                ),
                SizedBox(
                  height: 150,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: creators.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 10),
                    itemBuilder: (context, i) => _CreatorChip(creator: creators[i]),
                  ),
                ),
                const SizedBox(height: 16),
              ]),
      );
}

class _CreatorChip extends StatelessWidget {
  const _CreatorChip({required this.creator});
  final Json creator;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Follow(
      creator: creator,
      builder: (context, following, followers, toggle) => Material(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => openCreatorProfile(context, creator['id'] as String),
          child: SizedBox(
            width: 112,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
              child: Column(children: [
                CreatorAvatar(creator: creator, radius: 24),
                const SizedBox(height: 6),
                Text('@${creator['handle']}', maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.labelLarge),
                Text('$followers follower${followers == 1 ? '' : 's'}', style: context.text.labelSmall?.copyWith(color: c.muted)),
                const Spacer(),
                SizedBox(
                  height: 30,
                  width: double.infinity,
                  child: following
                      ? OutlinedButton(style: OutlinedButton.styleFrom(padding: EdgeInsets.zero), onPressed: toggle, child: const Text('Following'))
                      : FilledButton(style: FilledButton.styleFrom(padding: EdgeInsets.zero), onPressed: toggle, child: const Text('Follow')),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// A creator's round picture: their latest post photo, or the first letter of their handle.
class CreatorAvatar extends StatelessWidget {
  const CreatorAvatar({super.key, required this.creator, this.radius = 18});
  final Json creator;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final photo = creator['creator_photo'] as String?;
    return CircleAvatar(
      radius: radius,
      backgroundColor: context.colors.accent,
      foregroundImage: photo == null ? null : NetworkImage(creatorPhotoUrl(photo)),
      child: Text((creator['handle'] as String).characters.first.toUpperCase(),
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: radius * 0.8)),
    );
  }
}

/// One post in the hub's grid: photo, views, a play mark for videos, the name and the creator.
class CreatorTile extends StatelessWidget {
  const CreatorTile({super.key, required this.look, required this.onTap});
  final Json look;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final creator = asJson(look['creator']);
    const white = Colors.white;
    final small = context.text.labelSmall?.copyWith(color: white, fontWeight: FontWeight.w700);
    return Semantics(
      button: true,
      label: '${look['title']} by ${creator['handle']}${look['video'] != null ? ', video' : ''}, ${look['views']} views',
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: Stack(fit: StackFit.expand, children: [
            lookPhoto(look),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: [0, 0.22, 0.55, 1],
                  colors: [Color(0x66000000), Color(0x00000000), Color(0x00000000), Color(0xCC000000)],
                ),
              ),
            ),
            Positioned(
              top: 10,
              left: 10,
              right: 10,
              child: Row(children: [
                const Icon(Icons.visibility_outlined, color: white, size: 14),
                const SizedBox(width: 4),
                Text('${look['views'] ?? 0}', style: small),
                const Spacer(),
                if (look['saved'] == true) ...[const Icon(Icons.bookmark_rounded, color: white, size: 18), const SizedBox(width: 6)],
                if (look['video'] != null) const Icon(Icons.play_circle_fill_rounded, color: white, size: 20),
              ]),
            ),
            Positioned(
              left: 10,
              right: 10,
              bottom: 10,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(look['title'] as String, maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: editorial(context, size: 20, color: white)),
                const SizedBox(height: 6),
                Row(children: [
                  CreatorAvatar(creator: {...creator, 'creator_photo': null}, radius: 10),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('@${creator['handle']}', maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: context.text.labelMedium?.copyWith(color: white)),
                  ),
                ]),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The creators hub on its own screen, opened from Home's floating pill.
class CreatorsHubScreen extends StatelessWidget {
  const CreatorsHubScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Creators')),
        body: const CustomScrollView(slivers: [CreatorsHub()]),
      );
}

/// Floats over Home and opens the creators hub. A dot shows when a creator posted in the last three days; it folds to
/// a round button while the page scrolls down.
class CreatorsPill extends StatelessWidget {
  const CreatorsPill({super.key, required this.compact});
  final bool compact;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
        load: () async => asList(await api('creator_feed')),
        wrap: (_) => const SizedBox.shrink(),
        builder: (context, looks, _) {
          if (looks.isEmpty) return const SizedBox.shrink();
          final c = context.colors;
          final fresh = looks.any((l) => DateTime.now().difference(DateTime.parse(l['created_at'] as String)).inDays < 3);
          return Semantics(
            button: true,
            label: fresh ? 'Creators, new looks' : 'Creators',
            excludeSemantics: true,
            child: Material(
              color: c.ink,
              elevation: 6,
              shadowColor: const Color(0x55000000),
              shape: const StadiumBorder(),
              child: InkWell(
                customBorder: const StadiumBorder(),
                onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CreatorsHubScreen())),
                child: AnimatedSize(
                  duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: compact ? 14 : 18, vertical: 14),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Stack(clipBehavior: Clip.none, children: [
                        Icon(Icons.play_circle_fill_rounded, color: c.accent, size: 24),
                        if (fresh)
                          Positioned(
                            top: -2,
                            right: -2,
                            child: Container(
                              width: 10,
                              height: 10,
                              decoration: BoxDecoration(color: c.accent, shape: BoxShape.circle, border: Border.all(color: c.ink, width: 2)),
                            ),
                          ),
                      ]),
                      if (!compact) ...[
                        const SizedBox(width: 8),
                        Text('Creators', style: context.text.titleSmall?.copyWith(color: c.surface, fontWeight: FontWeight.w800)),
                      ],
                    ]),
                  ),
                ),
              ),
            ),
          );
        },
      );
}
