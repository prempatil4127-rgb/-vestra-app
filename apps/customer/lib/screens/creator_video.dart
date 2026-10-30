import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:video_player/video_player.dart';

import '../state.dart';
import 'creator.dart';
import 'look.dart';
import 'share.dart';
import 'shop.dart';

/// Opens a creator's post: video posts in the full-screen player (swipe up for the next video), photo posts on the
/// look page.
Future<void> openCreatorLook(BuildContext context, List<Json> looks, Json look) async {
  final videos = [for (final l in looks) if (l['video'] is String) l];
  await Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => look['video'] is String
          ? CreatorVideoScreen(looks: videos, start: videos.indexOf(look))
          : LookScreen(look: look),
    ),
  );
}

/// Creators' videos, one per screen, then creators to follow. The pieces in each look run along the bottom, and the
/// one the video is showing is lit up.
class CreatorVideoScreen extends StatefulWidget {
  const CreatorVideoScreen({super.key, required this.looks, this.start = 0});
  final List<Json> looks;
  final int start;

  @override
  State<CreatorVideoScreen> createState() => _CreatorVideoScreenState();
}

class _CreatorVideoScreenState extends State<CreatorVideoScreen> {
  late final _pages = PageController(initialPage: widget.start);
  late int _current = widget.start;
  final _sound = ValueNotifier(false);

  @override
  void dispose() {
    _pages.dispose();
    _sound.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        body: PageView.builder(
          controller: _pages,
          scrollDirection: Axis.vertical,
          itemCount: widget.looks.length + 1,
          onPageChanged: (i) => setState(() => _current = i),
          itemBuilder: (context, i) => i == widget.looks.length
              ? const _CreatorsToFollow()
              : _VideoPage(look: widget.looks[i], active: i == _current, sound: _sound),
        ),
      );
}

class _VideoPage extends StatefulWidget {
  const _VideoPage({required this.look, required this.active, required this.sound});
  final Json look;
  final bool active;
  final ValueNotifier<bool> sound;

  @override
  State<_VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<_VideoPage> {
  static const _cardWidth = 128.0;
  late final _video = VideoPlayerController.networkUrl(Uri.parse(creatorPhotoUrl(widget.look['video'] as String)));
  late final List<String> _ids = [for (final i in widget.look['product_ids'] as List) i as String];
  late final Future<List<Json>> _pieces = api('browse', {'p_store': app.storeId, 'p_ids': _ids, 'p_limit': _ids.length})
      .then((r) => asList(r)..sort((a, b) => _ids.indexOf(a['id'] as String).compareTo(_ids.indexOf(b['id'] as String))));
  final _strip = ScrollController();
  int _lit = 0;
  late bool _liked = widget.look['liked'] == true;
  late num _likes = (widget.look['likes'] as num?) ?? 0;
  late bool _saved = widget.look['saved'] == true;

  @override
  void initState() {
    super.initState();
    lookOpened(widget.look);
    _video.addListener(_tick);
    widget.sound.addListener(_applySound);
    _video.setLooping(true);
    _applySound();
    _video.initialize().then((_) => _sync(), onError: (_) {}); // the photo stays when the video can't load
  }

  void _tick() => setState(() {});
  void _applySound() => _video.setVolume(widget.sound.value ? 1 : 0);

  // Plays only the page on screen, and never by itself when the phone asks for less motion.
  void _sync() {
    if (!mounted || !_video.value.isInitialized) return;
    widget.active && !MediaQuery.disableAnimationsOf(context) ? _video.play() : _video.pause();
  }

  @override
  void didUpdateWidget(_VideoPage old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active) _sync();
  }

  @override
  void dispose() {
    widget.sound.removeListener(_applySound);
    _video.dispose();
    _strip.dispose();
    super.dispose();
  }

  /// The piece on screen now: each shows from its second (set by the creator, or spread evenly) until the next.
  int _pieceAt(int count) {
    final v = _video.value;
    if (!v.isInitialized || count == 0) return 0;
    final times = [for (final t in (widget.look['piece_times'] as List?) ?? const []) t as num?];
    final secs = v.duration.inMilliseconds / 1000;
    var at = 0;
    for (var i = 0; i < count; i++) {
      final from = (i < times.length ? times[i] : null) ?? secs * i / count;
      if (v.position.inMilliseconds / 1000 >= from) at = i;
    }
    return at;
  }

  /// Brings the lit piece into view when the video moves on to it.
  void _follow(int i) {
    if (i == _lit) return;
    _lit = i;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_strip.hasClients) return;
      final to = (i * (_cardWidth + 8) - 16).clamp(0.0, _strip.position.maxScrollExtent);
      MediaQuery.disableAnimationsOf(context)
          ? _strip.jumpTo(to)
          : _strip.animateTo(to, duration: const Duration(milliseconds: 360), curve: Curves.easeOutCubic);
    });
  }

  Future<void> _like() async {
    final r = await attempt(context, () => api('like_look', {'p_look': widget.look['id'], 'p_like': !_liked}));
    if (r == null || !mounted) return;
    setState(() {
      _liked = asJson(r)['liked'] == true;
      _likes = asJson(r)['likes'] as num;
    });
  }

  Future<void> _save() async {
    final r = await attempt(context, () => api('save_look', {'p_look': widget.look['id'], 'p_save': !_saved}));
    if (r == null || !mounted) return;
    setState(() => _saved = asJson(r)['saved'] == true);
    widget.look['saved'] = _saved; // the hub's tile shows it without a reload
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(_saved ? 'Saved. Find it in Creators, Saved.' : 'Removed from Saved.')));
  }

  @override
  Widget build(BuildContext context) {
    final v = _video.value;
    final look = widget.look;
    final creator = asJson(look['creator']);
    const white = Colors.white;
    Widget rail(IconData icon, String tip, String? count, VoidCallback onPressed, {Color color = white}) =>
        Column(mainAxisSize: MainAxisSize.min, children: [
          IconButton(tooltip: tip, iconSize: 28, color: color, icon: Icon(icon), onPressed: onPressed),
          if (count != null) Text(count, style: context.text.labelMedium?.copyWith(color: white)),
          const SizedBox(height: 8),
        ]);
    return Stack(fit: StackFit.expand, children: [
      lookPhoto(look),
      if (v.isInitialized)
        GestureDetector(
          onTap: () => v.isPlaying ? _video.pause() : _video.play(),
          child: FittedBox(fit: BoxFit.cover, clipBehavior: Clip.hardEdge, child: SizedBox.fromSize(size: v.size, child: VideoPlayer(_video))),
        ),
      const IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: [0, 0.2, 0.5, 1],
              colors: [Color(0x99000000), Color(0x00000000), Color(0x00000000), Color(0xDD000000)],
            ),
          ),
        ),
      ),
      if (v.isInitialized && !v.isPlaying)
        const IgnorePointer(child: Center(child: Icon(Icons.play_arrow_rounded, size: 72, color: Colors.white70))),
      SafeArea(
        child: Column(children: [
          if (v.isInitialized)
            VideoProgressIndicator(_video, allowScrubbing: true, padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                colors: VideoProgressColors(playedColor: white, backgroundColor: Colors.white24)),
          Follow(
            creator: creator,
            builder: (context, following, followers, toggle) => Row(children: [
              const BackButton(color: white),
              Expanded(
                child: InkWell(
                  onTap: () => openCreatorProfile(context, creator['id'] as String),
                  child: Row(children: [
                    CircleAvatar(
                      radius: 18,
                      backgroundColor: context.colors.accent,
                      child: Text((creator['handle'] as String).characters.first.toUpperCase(),
                          style: context.text.titleSmall?.copyWith(color: white)),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('@${creator['handle']}', overflow: TextOverflow.ellipsis, style: context.text.titleSmall?.copyWith(color: white)),
                        Text('$followers follower${followers == 1 ? '' : 's'}',
                            style: context.text.bodySmall?.copyWith(color: Colors.white70)),
                      ]),
                    ),
                  ]),
                ),
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(foregroundColor: white, side: const BorderSide(color: Colors.white70),
                    visualDensity: VisualDensity.compact),
                onPressed: toggle,
                icon: Icon(following ? Icons.check_rounded : Icons.add_rounded, size: 18),
                label: Text(following ? 'Following' : 'Follow'),
              ),
              ValueListenableBuilder(
                valueListenable: widget.sound,
                builder: (context, on, _) => IconButton(
                  tooltip: on ? 'Sound off' : 'Sound on',
                  color: white,
                  icon: Icon(on ? Icons.volume_up_rounded : Icons.volume_off_rounded),
                  onPressed: () => widget.sound.value = !on,
                ),
              ),
            ]),
          ),
          const Spacer(),
          FutureBuilder(
            future: _pieces,
            builder: (context, s) {
              final pieces = s.data ?? const <Json>[];
              final lit = _pieceAt(pieces.length);
              _follow(lit);
              return Column(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 4, 10),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(look['title'] as String, style: editorial(context, size: 24, color: white)),
                        if (look['line'] case final String line)
                          Text(line, style: context.text.bodyMedium?.copyWith(color: Colors.white70)),
                      ]),
                    ),
                    Column(mainAxisSize: MainAxisSize.min, children: [
                      rail(_liked ? Icons.favorite_rounded : Icons.favorite_border_rounded, _liked ? 'Unlike' : 'Like', '$_likes', _like,
                          color: _liked ? context.colors.accent : white),
                      rail(Icons.share_outlined, 'Share', null, () => attempt(context, () => shareLook(context, look, pieces))),
                      rail(_saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded, _saved ? 'Remove from Saved' : 'Save', null, _save),
                      rail(Icons.shopping_bag_outlined, 'All ${_ids.length} pieces', '${_ids.length}',
                          () => Navigator.push(context, MaterialPageRoute(builder: (_) => LookScreen(look: look)))),
                    ]),
                  ]),
                ),
                SizedBox(
                  height: 150,
                  child: ListView.separated(
                    controller: _strip,
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: pieces.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (context, i) => _PieceCard(piece: pieces[i], lit: i == lit, width: _cardWidth),
                  ),
                ),
                const SizedBox(height: 12),
              ]);
            },
          ),
        ]),
      ),
    ]);
  }
}

/// One piece along the bottom of the video. Lit while the video shows it.
class _PieceCard extends StatelessWidget {
  const _PieceCard({required this.piece, required this.lit, required this.width});
  final Json piece;
  final bool lit;
  final double width;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final price = piece['price'] as num;
    final mrp = piece['mrp'] as num?;
    return Semantics(
      selected: lit,
      child: AnimatedScale(
        scale: lit ? 1 : 0.92,
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 280),
        child: Material(
          color: c.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: lit ? BorderSide(color: c.accent, width: 2.5) : BorderSide.none,
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => openProduct(context, piece['id'] as String),
            child: SizedBox(
              width: width,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  child: Stack(fit: StackFit.expand, children: [
                    ProductSwatch(hex: piece['colour_hex'] as String?, image: piece['image'] as String?, radius: 0),
                    Positioned(top: 0, right: 0, child: WishHeart(product: piece['id'] as String, size: 16)),
                    if (lit)
                      Positioned(
                        left: 6,
                        bottom: 6,
                        child: DecoratedBox(
                          decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(6)),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            child: Text('In video', style: context.text.labelSmall?.copyWith(color: Colors.white)),
                          ),
                        ),
                      ),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(piece['title'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.labelMedium),
                    Text.rich(
                      TextSpan(children: [
                        TextSpan(text: piece['in_stock'] == true ? rupees(price) : 'Out of stock', style: context.text.labelLarge),
                        if (mrp != null && mrp > price && piece['in_stock'] == true)
                          TextSpan(
                            text: ' ${rupees(mrp)}',
                            style: context.text.labelSmall?.copyWith(color: c.muted, decoration: TextDecoration.lineThrough),
                          ),
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ]),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// After the last video: creators the shopper doesn't follow yet.
class _CreatorsToFollow extends StatelessWidget {
  const _CreatorsToFollow();

  @override
  Widget build(BuildContext context) {
    const white = Colors.white;
    return SafeArea(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const BackButton(color: white),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Text('Creators you might like', style: editorial(context, size: 28, color: white)),
        ),
        Expanded(
          child: Live<List<Json>>(
            load: () async => asList(await api('creators_to_follow')),
            builder: (context, creators, _) => creators.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text('You follow every creator on Vestra. New ones show up here.',
                        style: context.text.bodyLarge?.copyWith(color: Colors.white70)),
                  )
                : GridView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 2, childAspectRatio: 0.72,
                        mainAxisSpacing: 12, crossAxisSpacing: 12),
                    itemCount: creators.length,
                    itemBuilder: (context, i) {
                      final cr = creators[i];
                      return GestureDetector(
                        onTap: () => openCreatorProfile(context, cr['id'] as String),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(16),
                          child: Stack(fit: StackFit.expand, children: [
                            lookPhoto(cr),
                            const DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  stops: [0.4, 1],
                                  colors: [Color(0x00000000), Color(0xCC000000)],
                                ),
                              ),
                            ),
                            Positioned(
                              left: 10,
                              right: 10,
                              bottom: 10,
                              child: Follow(
                                creator: cr,
                                builder: (context, following, followers, toggle) => Column(children: [
                                  Text('@${cr['handle']}', maxLines: 1, overflow: TextOverflow.ellipsis,
                                      style: context.text.titleSmall?.copyWith(color: white)),
                                  Text('$followers follower${followers == 1 ? '' : 's'} · ${cr['posts']} post${cr['posts'] == 1 ? '' : 's'}',
                                      style: context.text.bodySmall?.copyWith(color: Colors.white70)),
                                  const SizedBox(height: 6),
                                  following
                                      ? OutlinedButton(
                                          style: OutlinedButton.styleFrom(foregroundColor: white, visualDensity: VisualDensity.compact),
                                          onPressed: toggle,
                                          child: const Text('Following'),
                                        )
                                      : FilledButton.icon(
                                          style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                                          onPressed: toggle,
                                          icon: const Icon(Icons.add_rounded, size: 18),
                                          label: const Text('Follow'),
                                        ),
                                ]),
                              ),
                            ),
                          ]),
                        ),
                      );
                    },
                  ),
          ),
        ),
      ]),
    );
  }
}
