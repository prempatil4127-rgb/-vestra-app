import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:video_player/video_player.dart';

import '../state.dart';
import 'complete_look.dart';
import 'creator.dart';
import 'effects.dart';
import 'shop.dart';

/// One look: the styled photo, its line, and every piece in it, in the order Ops set.
class LookScreen extends StatelessWidget {
  const LookScreen({super.key, required this.look});
  final Json look;

  @override
  Widget build(BuildContext context) {
    final ids = [for (final i in look['product_ids'] as List) i as String];
    final screen = MediaQuery.sizeOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(look['title'] as String)),
      bottomNavigationBar: const BagBar(),
      body: Live<List<Json>>(
        load: () async {
          if (look['creator'] != null) {
            lookOpened(look);
          }
          final cards = asList(await api('browse', {'p_store': app.storeId, 'p_ids': ids, 'p_limit': ids.length}));
          return cards..sort((a, b) => ids.indexOf(a['id'] as String).compareTo(ids.indexOf(b['id'] as String)));
        },
        placeholder: const SkeletonGrid(padding: EdgeInsets.fromLTRB(16, 16, 16, 24)),
        builder: (context, pieces, _) => CustomScrollView(slivers: [
          SliverToBoxAdapter(
            child: SizedBox(
              height: math.min(screen.width * 1.25, screen.height * 0.55),
              child: look['video'] is String ? _LookVideo(look: look) : lookPhoto(look),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (look['creator'] case final Json creator) _Creator(creator: creator),
                if (look['line'] case final String line) ...[
                  Text(line, style: editorial(context, size: 24)),
                  const SizedBox(height: 6),
                ],
                Row(children: [
                  Expanded(
                    child: Text('${pieces.length} piece${pieces.length == 1 ? '' : 's'} in this look', style: context.text.bodySmall),
                  ),
                  if (pieces.any((p) => p['in_stock'] == true))
                    FilledButton.tonalIcon(
                      onPressed: () => showBuyLookSheet(context, [for (final p in pieces) if (p['in_stock'] == true) p['id'] as String]),
                      icon: const Icon(Icons.shopping_bag_outlined, size: 18),
                      label: const Text('Buy the look'),
                    ),
                ]),
              ]),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            sliver: SliverGrid.builder(
              gridDelegate: productGridDelegate,
              itemCount: pieces.length,
              itemBuilder: (context, i) => ProductCard(product: pieces[i]),
            ),
          ),
        ]),
      ),
    );
  }
}

/// "by @handle" (opens their profile), the follower count and Follow.
class _Creator extends StatelessWidget {
  const _Creator({required this.creator});
  final Json creator;

  @override
  Widget build(BuildContext context) => Follow(
        creator: creator,
        builder: (context, following, followers, toggle) => Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(children: [
            Expanded(
              child: InkWell(
                onTap: creator['id'] == null ? null : () => openCreatorProfile(context, creator['id'] as String),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('by @${creator['handle']}', style: context.text.titleSmall?.copyWith(color: context.colors.accent)),
                  Text('$followers follower${followers == 1 ? '' : 's'}', style: context.text.bodySmall),
                ]),
              ),
            ),
            if (creator['id'] != null)
              following
                  ? OutlinedButton(onPressed: toggle, child: const Text('Following'))
                  : FilledButton(onPressed: toggle, child: const Text('Follow')),
          ]),
        ),
      );
}

/// A creator's video, muted and looping, over their photo until it loads. Paused when the phone asks for less motion.
class _LookVideo extends StatefulWidget {
  const _LookVideo({required this.look});
  final Json look;

  @override
  State<_LookVideo> createState() => _LookVideoState();
}

class _LookVideoState extends State<_LookVideo> {
  late final _video = VideoPlayerController.networkUrl(Uri.parse(creatorPhotoUrl(widget.look['video'] as String)));

  @override
  void initState() {
    super.initState();
    _video.addListener(() => setState(() {}));
    _video.setLooping(true);
    _video.setVolume(0);
    _video.initialize().then((_) {
      if (mounted && !MediaQuery.disableAnimationsOf(context)) _video.play();
    }, onError: (_) {}); // the photo stays when the video can't load
  }

  @override
  void dispose() {
    _video.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final v = _video.value;
    return Stack(fit: StackFit.expand, children: [
      lookPhoto(widget.look),
      if (v.isInitialized) ...[
        FittedBox(fit: BoxFit.cover, clipBehavior: Clip.hardEdge, child: SizedBox.fromSize(size: v.size, child: VideoPlayer(_video))),
        Positioned(
          right: 8,
          bottom: 8,
          child: Row(children: [
            IconButton.filledTonal(
              tooltip: v.isPlaying ? 'Pause' : 'Play',
              icon: Icon(v.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
              onPressed: () => v.isPlaying ? _video.pause() : _video.play(),
            ),
            IconButton.filledTonal(
              tooltip: v.volume == 0 ? 'Sound on' : 'Sound off',
              icon: Icon(v.volume == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded),
              onPressed: () => _video.setVolume(v.volume == 0 ? 1 : 0),
            ),
          ]),
        ),
      ],
    ]);
  }
}
