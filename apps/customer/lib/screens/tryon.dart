import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

/// AI try-on: the shopper takes or uploads a photo of themselves and sees the piece on them. Rendered on Vestra's
/// own GPU worker; this screen starts the job and checks on it every few seconds.
class TryOnScreen extends StatefulWidget {
  const TryOnScreen({super.key, required this.product});
  final Json product;

  @override
  State<TryOnScreen> createState() => _TryOnScreenState();
}

class _TryOnScreenState extends State<TryOnScreen> {
  Json? _info;
  Json? _job;
  Timer? _poll;
  bool _showBefore = false;

  @override
  void initState() {
    super.initState();
    _loadInfo();
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _loadInfo() async {
    final info = asJson(await api('tryon_info'));
    if (mounted) setState(() => _info = info);
  }

  Future<void> _start(String photo) async {
    final job = asJson(await api('tryon_start', {'p_product': widget.product['id'], 'p_photo': photo}));
    setState(() => _job = job);
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) async {
      try {
        final j = asJson(await api('tryon_job', {'p_job': job['id']}));
        if (!mounted) return;
        setState(() => _job = j);
        if (j['status'] == 'done' || j['status'] == 'failed') _poll?.cancel();
      } catch (_) {} // a missed check is retried on the next tick
    });
    unawaited(_loadInfo());
  }

  Future<void> _pick(bool camera) async {
    final photo = await pickPrivatePhoto(context, 'tryon', camera: camera);
    if (photo != null && mounted) await attempt(context, () => _start(photo));
  }

  @override
  Widget build(BuildContext context) {
    final job = _job;
    return Scaffold(
      appBar: AppBar(title: Row(children: [
        Flexible(child: Text('Try on ${widget.product['title']}', overflow: TextOverflow.ellipsis)),
        const SizedBox(width: 8),
        const BetaBadge(),
      ])),
      body: _info == null
          ? const Loader()
          : job == null
              ? _choose(context)
              : job['status'] == 'done'
                  ? _result(context, job)
                  : job['status'] == 'failed'
                      ? MessagePanel(
                          icon: Icons.image_not_supported_outlined,
                          title: 'That photo didn\'t work',
                          body: job['error'] as String? ?? 'Try a clear, front-facing photo in good light.',
                          action: 'Try another photo',
                          onAction: () => setState(() => _job = null),
                        )
                      : _working(context, job),
    );
  }

  Widget _choose(BuildContext context) {
    final c = context.colors;
    final info = _info!;
    final left = (info['left_today'] as num).toInt();
    final last = info['last_photo'] as String?;
    if (info['enabled'] != true) {
      return const MessagePanel(icon: Icons.hourglass_empty_rounded, title: 'Try-on isn\'t available right now', body: 'Please try again in a few minutes.');
    }
    if (left == 0) {
      return const MessagePanel(icon: Icons.hourglass_empty_rounded, title: 'That\'s all for today',
          body: 'You\'ve used today\'s try-ons. Come back tomorrow for more.');
    }
    return ListView(padding: const EdgeInsets.all(16), children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: AspectRatio(
          aspectRatio: 1.6,
          child: ProductSwatch(
              hex: null, image: widget.product['tryon_image'] as String?, category: widget.product['category_slug'] as String?,
              radius: 0, fit: BoxFit.contain),
        ),
      ),
      const SizedBox(height: 16),
      Row(children: [
        Text('See it on you', style: context.text.headlineSmall),
        const SizedBox(width: 10),
        const BetaBadge(),
      ]),
      const SizedBox(height: 4),
      Text('Our AI dresses your photo in this piece in about a minute. $left try-on${left == 1 ? '' : 's'} left today.',
          style: context.text.bodyMedium?.copyWith(color: c.muted)),
      const SizedBox(height: 16),
      for (final (icon, tip) in const [
        (Icons.accessibility_new_rounded, 'Stand straight, facing the camera, arms slightly away from your body.'),
        (Icons.crop_portrait_rounded, 'Show from head to knees (or full body for dresses and trousers).'),
        (Icons.wb_sunny_outlined, 'Good light and a plain background work best.'),
      ])
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, size: 20, color: c.accent),
            const SizedBox(width: 10),
            Expanded(child: Text(tip, style: context.text.bodyMedium)),
          ]),
        ),
      const SizedBox(height: 12),
      FilledButton.icon(
        onPressed: () => _pick(true),
        icon: const Icon(Icons.photo_camera_outlined),
        label: const Text('Take a photo'),
      ),
      const SizedBox(height: 10),
      OutlinedButton.icon(
        onPressed: () => _pick(false),
        icon: const Icon(Icons.photo_library_outlined),
        label: const Text('Upload a photo'),
      ),
      if (last != null) ...[
        const SizedBox(height: 18),
        const SectionLabel('Or use your last photo'),
        const SizedBox(height: 8),
        Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: SizedBox(width: 72, height: 96, child: PrivateImage(bucket: 'tryon', path: last)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: BusyButton(outlined: true, onPressed: () => _start(last), child: const Text('Use this photo')),
          ),
        ]),
      ],
      const SizedBox(height: 16),
      Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: c.accent.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(12)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(Icons.science_outlined, size: 20, color: c.accent),
          const SizedBox(width: 10),
          Expanded(
            child: Text('This is a beta. Our AI is still learning, so some results may look off. '
                'It gets better with every update.', style: context.text.bodySmall),
          ),
        ]),
      ),
      const SizedBox(height: 12),
      Text('Your photo stays private and is deleted after 30 days. You can delete it any time in Account.',
          style: context.text.bodySmall?.copyWith(color: c.muted)),
    ]);
  }

  Widget _working(BuildContext context, Json job) {
    final c = context.colors;
    final ahead = (job['ahead'] as num?)?.toInt() ?? 0;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            width: 220,
            height: 290,
            child: Stack(fit: StackFit.expand, children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(24),
                child: PrivateImage(bucket: 'tryon', path: job['photo'] as String),
              ),
              const _Scan(),
            ]),
          ),
          const SizedBox(height: 24),
          Text(job['status'] == 'queued' && ahead > 0 ? 'You\'re #${ahead + 1} in line' : 'Dressing you…',
              style: context.text.titleLarge),
          const SizedBox(height: 6),
          Text('This takes about a minute. You can leave: we\'ll tell you when it\'s ready.',
              textAlign: TextAlign.center, style: context.text.bodyMedium?.copyWith(color: c.muted)),
        ]),
      ),
    );
  }

  Widget _result(BuildContext context, Json job) {
    final c = context.colors;
    return ListView(padding: const EdgeInsets.all(16), children: [
      GestureDetector(
        onTapDown: (_) => setState(() => _showBefore = true),
        onTapUp: (_) => setState(() => _showBefore = false),
        onTapCancel: () => setState(() => _showBefore = false),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: AspectRatio(
            aspectRatio: 3 / 4,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: PrivateImage(
                key: ValueKey(_showBefore),
                bucket: 'tryon',
                path: (_showBefore ? job['photo'] : job['result']) as String,
                fit: BoxFit.cover,
              ),
            ),
          ),
        ),
      ),
      const SizedBox(height: 8),
      Text('Hold the picture to see your original photo.', textAlign: TextAlign.center,
          style: context.text.bodySmall?.copyWith(color: c.muted)),
      const SizedBox(height: 16),
      FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Love it: pick my size')),
      const SizedBox(height: 10),
      OutlinedButton(onPressed: () => setState(() => _job = null), child: const Text('Try with another photo')),
      const SizedBox(height: 12),
      Text('AI preview (beta): fit and colour can look a little different in person. Try it at the door to be sure.',
          textAlign: TextAlign.center, style: context.text.bodySmall?.copyWith(color: c.muted)),
    ]);
  }
}

/// A glowing line sweeping down the photo while the AI works. Still when the phone asks for less motion.
class _Scan extends StatefulWidget {
  const _Scan();

  @override
  State<_Scan> createState() => _ScanState();
}

class _ScanState extends State<_Scan> with SingleTickerProviderStateMixin {
  late final _t = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800))..repeat(reverse: true);

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (MediaQuery.disableAnimationsOf(context)) return const SizedBox.shrink();
    return AnimatedBuilder(
      animation: _t,
      builder: (context, _) => LayoutBuilder(
        builder: (context, box) {
          final y = Curves.easeInOut.transform(_t.value) * (box.maxHeight - 4);
          return Stack(children: [
            Positioned(
              left: 0,
              right: 0,
              top: math.max(0, y - 60),
              height: math.min(60, y),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [c.accent.withValues(alpha: 0), c.accent.withValues(alpha: 0.35)],
                  ),
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              top: y,
              height: 4,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: c.accent,
                  boxShadow: [BoxShadow(color: c.accent, blurRadius: 12, spreadRadius: 1)],
                ),
              ),
            ),
          ]);
        },
      ),
    );
  }
}

/// A small "BETA" badge for AI try-on while it's still being tuned.
class BetaBadge extends StatelessWidget {
  const BetaBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: [c.accent, const Color(0xFF7C3AED)]),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text('BETA',
          style: context.text.labelSmall?.copyWith(color: Colors.white, fontWeight: FontWeight.w800, letterSpacing: 0.8, fontSize: 10)),
    );
  }
}
