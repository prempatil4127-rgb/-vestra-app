import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'diwali_art.dart';

/// The store's look, set in Console > Settings (store_theme): 'diwali' or 'default'. Same layout, different skin, so a
/// festival can start or end without an app update.
bool get isDiwali => app.seasonMode.value == 'diwali';

const creatorsSection = '@creators';

/// The header's colour for a Home tab. All follows the season; the rest are the section's own colour.
Color sectionGlow(String? slug) {
  if (slug == null) return isDiwali ? const Color(0xFF9C1259) : const Color(0xFF6D1A4B);
  if (slug == creatorsSection) return const Color(0xFF5B1A63);
  const known = {'women': Color(0xFF9A1B52), 'men': Color(0xFF1F3F73), 'beauty': Color(0xFFA11D3B), 'home': Color(0xFF56642F)};
  const rest = [Color(0xFF7A4A12), Color(0xFF1F6B63), Color(0xFF4A2F7A)];
  for (final k in known.entries) {
    if (slug.startsWith(k.key)) return k.value;
  }
  return rest[slug.hashCode.abs() % rest.length];
}

Color _headerEnd(Color glow) => Color.lerp(glow, Colors.black, 0.38)!;

/// The glowing colour behind Home's header: it changes with the tab, and white words stay readable on every colour.
class GlowHeader extends StatelessWidget {
  const GlowHeader({super.key, required this.glow, required this.child});
  final Color glow;
  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<Color?>(
        tween: ColorTween(end: glow),
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 380),
        builder: (context, color, _) {
          final c = color ?? glow;
          return Stack(fit: StackFit.expand, children: [
            DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [c, _headerEnd(c)]))),
            // The glow itself: a soft light from the top.
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(0.2, -1.2),
                  radius: 1.15,
                  colors: [Color.lerp(c, Colors.white, 0.4)!.withValues(alpha: 0.6), Colors.transparent],
                ),
              ),
            ),
            // Below the phone's clock and icons, so the flowers never cover them.
            if (isDiwali) Positioned(top: MediaQuery.paddingOf(context).top, left: 0, right: 0, height: 62, child: const IgnorePointer(child: HeaderToran())),
            child,
          ]);
        },
      );
}

/// Carries the header's colour down behind the first banners, fading into the page.
class GlowTail extends StatelessWidget {
  const GlowTail({super.key, required this.glow, required this.child});
  final Color glow;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedContainer(
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 380),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            // The middle stop keeps the colour clean on a light page, where a straight fade turns grey.
            colors: [_headerEnd(glow), Color.lerp(glow, context.colors.bg, 0.75)!, context.colors.bg],
            stops: const [0, 0.5, 0.8],
          ),
        ),
        child: child,
      );
}

/// A section heading in gold, for festival shelves.
class FestiveHeading extends StatelessWidget {
  const FestiveHeading(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 24, 16, 14),
        child: Semantics(
          header: true,
          label: text,
          excludeSemantics: true,
          child: Column(children: [
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              const Rangoli(),
              const SizedBox(width: 12),
              Flexible(child: Text(text, textAlign: TextAlign.center, style: editorial(context, size: 32))),
              const SizedBox(width: 12),
              const Rangoli(),
            ]),
            const SizedBox(height: 4),
            const GarlandDivider(),
          ]),
        ),
      );
}

/// Five occasions as glowing tiles: one tall, four small. Tapping one filters the page, as the old row did.
class OccasionGrid extends StatelessWidget {
  const OccasionGrid({super.key, required this.occasions, required this.selected, required this.onPick, required this.glow});
  final List<Json> occasions; // exactly five
  final Object? selected;
  final ValueChanged<Json> onPick;
  final Color glow;

  @override
  Widget build(BuildContext context) {
    Widget tile(int i) => Expanded(child: _OccasionTile(occasion: occasions[i], selected: selected == occasions[i]['id'], onTap: () => onPick(occasions[i]), glow: glow));
    const gap = SizedBox(width: 10, height: 10);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: SizedBox(
        height: 360,
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          tile(0),
          gap,
          Expanded(child: Column(children: [tile(1), gap, tile(2)])),
          gap,
          Expanded(child: Column(children: [tile(3), gap, tile(4)])),
        ]),
      ),
    );
  }
}

class _OccasionTile extends StatelessWidget {
  const _OccasionTile({required this.occasion, required this.selected, required this.onTap, required this.glow});
  final Json occasion;
  final bool selected;
  final VoidCallback onTap;
  final Color glow;

  @override
  Widget build(BuildContext context) {
    final o = occasion;
    final colors = isDiwali ? const [Color(0xFF7A1650), Color(0xFF341350)] : [Color.lerp(glow, Colors.white, 0.12)!, _headerEnd(glow)];
    return Semantics(
      button: true,
      selected: selected,
      onTap: onTap,
      label: [o['title'], o['line']].whereType<String>().join('. '),
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: colors),
            border: Border.all(color: selected ? Colors.white : (isDiwali ? diwaliGold.withValues(alpha: 0.55) : Colors.white.withValues(alpha: 0.14)), width: selected ? 2 : 1),
          ),
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
              child: Text(o['title'] as String,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.titleMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w800, height: 1.12)),
            ),
            Expanded(
              child: isDiwali
                  // The photo looks out of a carved window.
                  ? Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 7),
                      child: Stack(fit: StackFit.expand, children: [
                        ClipPath(clipper: const ArchClipper(), child: ProductSwatch(hex: null, image: o['image'] as String?, radius: 0)),
                        const ArchFrame(),
                      ]),
                    )
                  : ClipRRect(
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
                      child: SizedBox(width: double.infinity, child: ProductSwatch(hex: null, image: o['image'] as String?, radius: 0)),
                    ),
            ),
          ]),
        ),
      ),
    );
  }
}
