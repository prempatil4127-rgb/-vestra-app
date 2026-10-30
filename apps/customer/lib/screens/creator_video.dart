import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:video_player/video_player.dart';

import '../state.dart';
import 'creator.dart';
import 'look.dart';
import 'shop.dart';

/// Opens a creator's post: video posts in the full-screen player (swipe up for the next video), photo posts on the
/// look page.
void openCreatorLook(BuildContext context, List<Json> looks, Json look) {
  final videos = [for (final l in looks) if (l['video'] is String) l];
  Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => look['video'] is String
          ? CreatorVideoScreen(looks: videos, start: videos.indexOf(look))
          : LookScreen(look: look),
    ),
  );
}

/// Creators' videos, one per screen. Each piece in the look pops up while the video shows it.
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
          itemCount: widget.looks.length,
          onPageChanged: (i) => setState(() => _current = i),
          itemBuilder: (context, i) => _VideoPage(look: widget.looks[i], active: i == _current, sound: _sound),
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
  late final _video = VideoPlayerController.networkUrl(Uri.parse(creatorPhotoUrl(widget.look['video'] as String)));
  late final List<String> _ids = [for (final i in widget.look['product_ids'] as List) i as String];
  late final Future<List<Json>> _pieces = api('browse', {'p_store': app.storeId, 'p_ids': _ids, 'p_limit': _ids.length})
      .then((r) => asList(r)..sort((a, b) => _ids.indexOf(a['id'] as String).compareTo(_ids.indexOf(b['id'] as String))));
  late bool _liked = widget.look['liked'] == true;
  late num _likes = (widget.look['likes'] as num?) ?? 0;

  @override
  void initState() {
    super.initState();
    api('creator_look_opened', {'p_look': widget.look['id']}).catchError((_) => null); // starts the creator's 7 days
    _video.addListener(_tick);
    widget.sound.addListener(_applySound);
    _video.setLooping(true);
    _applySound();
    _video.initialize().then((_) => _sync(), onError: (_) {});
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

  Future<void> _like() async {
    final r = await attempt(context, () => api('like_look', {'p_look': widget.look['id'], 'p_like': !_liked}));
    if (r == null || !mounted) return;
    setState(() {
      _liked = asJson(r)['liked'] == true;
      _likes = asJson(r)['likes'] as num;
    });
  }

  @override
  Widget build(BuildContext context) {
    final v = _video.value;
    final look = widget.look;
    final creator = asJson(look['creator']);
    const white = Colors.white;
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
              stops: [0, 0.18, 0.5, 1],
              colors: [Color(0x88000000), Color(0x00000000), Color(0x00000000), Color(0xCC000000)],
            ),
          ),
        ),
      ),
      if (v.isInitialized && !v.isPlaying)
        const IgnorePointer(child: Center(child: Icon(Icons.play_arrow_rounded, size: 72, color: Colors.white70))),
      SafeArea(
        child: Column(children: [
          Row(children: [
            const BackButton(color: white),
            const Spacer(),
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
          const Spacer(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
            child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Flexible(
                      child: TextButton(
                        style: TextButton.styleFrom(foregroundColor: white, padding: EdgeInsets.zero),
                        onPressed: () => openCreatorProfile(context, creator['id'] as String),
                        child: Text('@${creator['handle']}', overflow: TextOverflow.ellipsis,
                            style: context.text.titleMedium?.copyWith(color: white)),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Follow(
                      creator: creator,
                      builder: (context, following, _, toggle) => OutlinedButton(
                        style: OutlinedButton.styleFrom(foregroundColor: white, side: const BorderSide(color: Colors.white70),
                            visualDensity: VisualDensity.compact),
                        onPressed: toggle,
                        child: Text(following ? 'Following' : 'Follow'),
                      ),
                    ),
                  ]),
                  Text(look['title'] as String, style: editorial(context, size: 24, color: white)),
                  if (look['line'] case final String line) Text(line, style: context.text.bodyMedium?.copyWith(color: Colors.white70)),
                ]),
              ),
              Column(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                  tooltip: _liked ? 'Unlike' : 'Like',
                  iconSize: 30,
                  color: _liked ? context.colors.accent : white,
                  icon: Icon(_liked ? Icons.favorite_rounded : Icons.favorite_border_rounded),
                  onPressed: _like,
                ),
                Text('$_likes', style: context.text.labelMedium?.copyWith(color: white)),
                const SizedBox(height: 12),
                IconButton(
                  tooltip: 'All ${_ids.length} pieces',
                  iconSize: 28,
                  color: white,
                  icon: const Icon(Icons.shopping_bag_outlined),
                  onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => LookScreen(look: look))),
                ),
                Text('${_ids.length}', style: context.text.labelMedium?.copyWith(color: white)),
              ]),
            ]),
          ),
          const SizedBox(height: 12),
          FutureBuilder(
            future: _pieces,
            builder: (context, s) {
              final pieces = s.data ?? const <Json>[];
              if (pieces.isEmpty) return const SizedBox(height: 84);
              final i = _pieceAt(pieces.length);
              return SizedBox(
                height: 84,
                child: AnimatedSwitcher(
                  duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 320),
                  transitionBuilder: (child, a) => SlideTransition(
                    position: Tween(begin: const Offset(0, 0.6), end: Offset.zero).animate(CurvedAnimation(parent: a, curve: Curves.easeOutCubic)),
                    child: FadeTransition(opacity: a, child: child),
                  ),
                  child: _PiecePopUp(key: ValueKey(pieces[i]['id']), piece: pieces[i], index: i, count: pieces.length),
                ),
              );
            },
          ),
          if (v.isInitialized)
            VideoProgressIndicator(_video, allowScrubbing: true, padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
                colors: VideoProgressColors(playedColor: context.colors.accent, backgroundColor: Colors.white24)),
        ]),
      ),
    ]);
  }
}

/// The card that pops up for the piece the video is showing.
class _PiecePopUp extends StatelessWidget {
  const _PiecePopUp({super.key, required this.piece, required this.index, required this.count});
  final Json piece;
  final int index;
  final int count;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Material(
          color: context.colors.surface,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => openProduct(context, piece['id'] as String),
            child: Row(children: [
              SizedBox(width: 64, height: 84, child: ProductSwatch(hex: piece['colour_hex'] as String?, image: piece['image'] as String?, radius: 0)),
              const SizedBox(width: 12),
              Expanded(
                child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('In this video · ${index + 1} of $count', style: context.text.labelSmall?.copyWith(color: context.colors.muted)),
                  Text(piece['title'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
                  Text(piece['in_stock'] == true ? rupees(piece['price'] as num) : 'Out of stock', style: context.text.bodyMedium),
                ]),
              ),
              const Padding(padding: EdgeInsets.only(right: 12), child: Icon(Icons.chevron_right_rounded)),
            ]),
          ),
        ),
      );
}
