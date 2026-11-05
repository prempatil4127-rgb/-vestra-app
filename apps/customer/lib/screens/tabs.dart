import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import 'account.dart';
import 'home.dart';
import 'shop.dart';
import 'wishlist.dart';

/// The four places a shopper comes back to. The bag bar sits above the tabs while the bag has something in it, and
/// folds away while scrolling down a page.
class MainTabs extends StatefulWidget {
  const MainTabs({super.key});

  @override
  State<MainTabs> createState() => _MainTabsState();
}

class _MainTabsState extends State<MainTabs> {
  static const _pages = [HomeScreen(), ExploreScreen(), WishlistScreen(), AccountScreen()];
  int _tab = 0;
  final _opened = {0}; // a tab is built the first time it's opened, then kept with its scroll position
  bool _barHidden = false;
  double _drift = 0; // how far the page has scrolled one way since it last turned

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    WidgetStateProperty<T> pick<T>(T on, T off) => WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? on : off);
    return Scaffold(
      body: NotificationListener<ScrollUpdateNotification>(
        // Only a page's own scrolling (sideways rows don't count), and only after it has gone a little way in one
        // direction: the end of a drag often twitches back a pixel or two, which must not flip the bar.
        onNotification: (n) {
          if (n.depth != 0 || n.metrics.axis != Axis.vertical) return false;
          final d = n.scrollDelta ?? 0;
          _drift = (d > 0) == (_drift > 0) ? _drift + d : d;
          final hide = n.metrics.pixels <= 0 ? false : _drift > 24 ? true : _drift < -24 ? false : _barHidden;
          if (hide != _barHidden) setState(() => _barHidden = hide);
          return false;
        },
        child: IndexedStack(index: _tab, children: [
          // Each tab keeps its own scroll position; without the key they would share one.
          // A hidden tab's animations pause (TickerMode); otherwise Home's festival art keeps drawing behind every other tab.
          for (var i = 0; i < _pages.length; i++)
            _opened.contains(i)
                ? TickerMode(enabled: i == _tab, child: KeyedSubtree(key: PageStorageKey(i), child: _pages[i]))
                : const SizedBox.shrink(),
        ]),
      ),
      bottomNavigationBar: Column(mainAxisSize: MainAxisSize.min, children: [
        ClipRect(
          child: AnimatedAlign(
            alignment: Alignment.topCenter,
            heightFactor: _barHidden ? 0 : 1,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            // The tabs below already keep clear of the phone's home bar.
            child: MediaQuery.removePadding(context: context, removeBottom: true, child: const BagBar()),
          ),
        ),
        NavigationBar(
          selectedIndex: _tab,
          height: 64,
          backgroundColor: c.surface,
          indicatorColor: c.tint,
          surfaceTintColor: Colors.transparent,
          labelTextStyle: pick(context.text.labelMedium?.copyWith(color: c.accent, fontWeight: FontWeight.w700),
              context.text.labelMedium?.copyWith(color: c.muted)),
          onDestinationSelected: (i) => setState(() {
            _tab = i;
            _opened.add(i);
            _barHidden = false;
          }),
          destinations: [
            for (final (icon, on, label) in const [
              (Icons.home_outlined, Icons.home_rounded, 'Home'),
              (Icons.explore_outlined, Icons.explore_rounded, 'Explore'),
              (Icons.favorite_border_rounded, Icons.favorite_rounded, 'Saved'),
              (Icons.person_outline_rounded, Icons.person_rounded, 'You'),
            ])
              NavigationDestination(icon: Icon(icon, color: c.muted), selectedIcon: Icon(on, color: c.accent), label: label),
          ],
        ),
      ]),
    );
  }
}
