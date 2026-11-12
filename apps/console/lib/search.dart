import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:vestra_core/vestra_core.dart';

// Search: what shoppers search for (in English, Hindi, Hinglish, Marathi and Tamil), what they find and what they
// don't, and the tags and synonyms that teach search their words.

/// Tag languages, in the order Console shows them.
const tagLanguages = {'en': 'English', 'hi': 'हिंदी', 'hinglish': 'Hinglish', 'mr': 'मराठी', 'ta': 'தமிழ்'};

List<String> _words(dynamic tags, String lang) => tags is Map ? [for (final t in (tags[lang] as List? ?? const [])) '$t'] : [];

Map<String, List<String>> _tagMap(dynamic tags) => {for (final l in tagLanguages.keys) l: _words(tags, l)};

String _percent(dynamic rate) => '${((rate as num? ?? 0) * 100).toStringAsFixed(1)}%';

Widget _period(int days, ValueChanged<int> onChanged) => SegmentedButton<int>(
  segments: const [
    ButtonSegment(value: 1, label: Text('1 day')),
    ButtonSegment(value: 7, label: Text('7 days')),
    ButtonSegment(value: 30, label: Text('30 days')),
  ],
  selected: {days},
  onSelectionChanged: (s) => onChanged(s.first),
);

Widget _pager(BuildContext context, int page, bool more, ValueChanged<int> go) => Padding(
  padding: const EdgeInsets.only(top: 12),
  child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
    IconButton(tooltip: 'Previous page', onPressed: page == 0 ? null : () => go(page - 1), icon: const Icon(Icons.chevron_left_rounded)),
    Text('Page ${page + 1}', style: context.text.bodySmall),
    IconButton(tooltip: 'Next page', onPressed: more ? () => go(page + 1) : null, icon: const Icon(Icons.chevron_right_rounded)),
  ]),
);

Widget _card(BuildContext context, List<Widget> children) => Container(
  margin: const EdgeInsets.only(bottom: 14),
  padding: const EdgeInsets.all(16),
  decoration: BoxDecoration(color: context.colors.surface, borderRadius: BorderRadius.circular(16)),
  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
);

// Dashboard ------------------------------------------------------------------

class SearchDashboardPage extends StatefulWidget {
  const SearchDashboardPage({super.key});

  @override
  State<SearchDashboardPage> createState() => _SearchDashboardPageState();
}

class _SearchDashboardPageState extends State<SearchDashboardPage> {
  int _days = 7;

  /// Where the dashboard looks: 'india', or one 'state', 'city' or 'store' ([_value] is its key; null: not picked yet).
  String _scope = 'india';
  String? _value;

  /// The level of the breakdown table.
  String _level = 'city';

  void _show(String scope, [String? value]) => setState(() {
    _scope = scope;
    _value = value;
  });

  Future<void> _retagAll(Future<void> Function() reload) async {
    final yes = await confirm(
      context,
      'Re-tag the whole catalogue?',
      'Every live product, except ones tagged by hand, goes back to Vestra AI for new tags. It takes about 45 seconds a '
          'product. New tags wait in "Review AI tags" before shoppers see them.',
      yes: 'Re-tag all',
    );
    if (!yes || !mounted) return;
    final r = await attempt(context, () async => asJson(await api('ops_retag')));
    if (r == null || !mounted) return;
    showNote(context, '${r['queued']} products sent to Vestra AI. ${r['pending']} waiting in all.');
    await reload();
  }

  @override
  Widget build(BuildContext context) => Live<(Json, List<Json>, List<Json>, List<Json>)>(
    key: ValueKey('$_days|$_scope|$_value|$_level'),
    every: const Duration(seconds: 30),
    load: () async {
      final value = _scope == 'india' ? null : _value;
      final r = await Future.wait([
        api('ops_search_overview', {
          'p_days': _days,
          'p_state': _scope == 'state' ? value : null,
          'p_city': _scope == 'city' ? value : null,
          'p_store': _scope == 'store' ? value : null,
        }),
        api('ops_search_timeseries', {
          'p_days': _days,
          'p_bucket': _days == 1 ? 'hour' : 'day',
          'p_scope': value == null ? 'india' : _scope,
          'p_value': value,
        }),
        api('ops_search_breakdown', {'p_days': _days, 'p_level': _level}),
        if (_scope != 'india' && _scope != _level) api('ops_search_breakdown', {'p_days': _days, 'p_level': _scope}),
      ]);
      final table = asList(r[2]);
      // The picker's choices: the breakdown at the scope's level.
      return (asJson(r[0]), asList(r[1]), table, r.length > 3 ? asList(r[3]) : (_scope == _level ? table : <Json>[]));
    },
    builder: (context, data, reload) {
      final (d, series, table, options) = data;
      final c = context.colors;
      final s = asJson(d['searches']);
      final tags = asJson(d['tags']);
      final queue = asJson(d['queue']);
      final products = asJson(d['products']);
      final sources = asJson(d['sources']);
      final vectors = d['vectors'] is Map ? asJson(d['vectors']) : <String, dynamic>{};
      final zeroRate = (s['zero_rate'] as num? ?? 0).toDouble();
      return PageFrame(
        title: 'Search',
        subtitle: 'What shoppers search for in every language, what they find and what they don\'t. Refreshes every 30 seconds.',
        actions: [_period(_days, (v) => setState(() => _days = v))],
        children: [
          Wrap(spacing: 12, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'india', label: Text('All India')),
                ButtonSegment(value: 'state', label: Text('State')),
                ButtonSegment(value: 'city', label: Text('City')),
                ButtonSegment(value: 'store', label: Text('Store')),
              ],
              selected: {_scope},
              onSelectionChanged: (v) => _show(v.first),
            ),
            if (_scope != 'india')
              SizedBox(
                width: 260,
                child: DropdownButtonFormField<String>(
                  key: ValueKey('$_scope|$_value'),
                  initialValue: options.any((o) => o['key'] == _value) ? _value : null,
                  isExpanded: true,
                  decoration: InputDecoration(isDense: true, hintText: 'Pick a $_scope'),
                  items: [
                    for (final o in options)
                      if (_scope != 'store' || o['key'] != 'unknown') // searches with no store can't be picked
                        DropdownMenuItem(value: o['key'] as String, child: Text('${o['label']}', overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: (v) => _show(_scope, v),
                ),
              ),
            if (_scope != 'india' && _value == null) Text('All of India until you pick one.', style: context.text.bodySmall),
          ]),
          const SizedBox(height: 16),
          Wrap(spacing: 12, runSpacing: 12, children: [
            StatTile('Searches', '${s['total']}', onTap: () => openPage(context, 'Search log')),
            StatTile('Signed-in shoppers', '${s['signed_in_visitors'] ?? s['unique_visitors']}'),
            StatTile('Guest searches', '${s['guest_searches'] ?? 0}'),
            StatTile('Found nothing', '${s['zero_results']} · ${_percent(zeroRate)}', tone: zeroRate > 0.1 ? c.danger : null),
            StatTile('Opened a result', _percent(s['click_through_rate'])),
            StatTile('Added to bag from search', '${s['add_to_cart']}'),
            StatTile('From suggestions and chips', '${s['from_suggestions']}'),
            StatTile('Found only sold-out pieces', '${s['out_of_stock_only']}', tone: (s['out_of_stock_only'] as num) > 0 ? c.warn : null),
            StatTile('Time to answer, usual / slowest 5%', '${s['latency_p50_ms']} / ${s['latency_p95_ms']} ms'),
            StatTile('Tags learned', '${tags['learned']}'),
            StatTile(
              'Tags to review',
              '${tags['needs_review']}',
              tone: (tags['needs_review'] as num) > 0 ? c.warn : null,
              onTap: () => openPage(context, 'Review AI tags'),
            ),
          ]),
          const SizedBox(height: 28),
          _SearchCharts(series: series, hourly: _days == 1),
          const SizedBox(height: 28),
          Wrap(spacing: 16, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
            const SectionLabel('Where shoppers search'),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'state', label: Text('State')),
                ButtonSegment(value: 'city', label: Text('City')),
                ButtonSegment(value: 'store', label: Text('Store')),
              ],
              selected: {_level},
              onSelectionChanged: (v) => setState(() => _level = v.first),
            ),
          ]),
          const SizedBox(height: 8),
          TableCard(
            empty: 'No searches in this period.',
            columns: const ['Place', 'Searches', 'Shoppers', 'Found nothing', 'Opened a result', 'Usual time', 'Slowest 5%'],
            rows: [
              for (final r in table)
                DataRow(
                  // Tapping a row shows that place in the tiles and charts above.
                  onSelectChanged: _level == 'store' && r['key'] == 'unknown' ? null : (_) => _show(_level, r['key'] as String),
                  selected: _scope == _level && _value == r['key'],
                  cells: [
                    DataCell(Text('${r['label']}')),
                    monoCell(context, '${r['searches']}'),
                    monoCell(context, '${r['unique_visitors']}'),
                    monoCell(context, _percent(r['zero_rate']), color: (r['zero_rate'] as num? ?? 0) > 0.1 ? c.danger : null),
                    monoCell(context, _percent(r['ctr'])),
                    monoCell(context, '${r['p50_ms']} ms'),
                    monoCell(context, '${r['p95_ms']} ms'),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 28),
          const SectionLabel('Searches that found nothing'),
          const SizedBox(height: 4),
          Text('Each one is a shopper who didn\'t find what they came for. Add a synonym so the word finds the right products.',
              style: context.text.bodySmall),
          const SizedBox(height: 8),
          TableCard(
            empty: 'Every search found something.',
            columns: const ['Search', 'Times', 'Last searched', ''],
            rows: [
              for (final z in asList(d['zero_queries']))
                DataRow(cells: [
                  DataCell(Text('${z['query']}')),
                  monoCell(context, '${z['count']}', color: c.danger),
                  DataCell(Text(dayAndTime(z['last_at']))),
                  DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                    TextButton.icon(
                      icon: const Icon(Icons.add_link_rounded, size: 18),
                      label: const Text('Add a synonym'),
                      onPressed: () async {
                        if (await editSynonym(context, term: z['query'] as String)) await reload();
                      },
                    ),
                    TextButton(
                      onPressed: () => openPage(context, 'Test search', {'query': z['query']}),
                      child: const Text('Try it'),
                    ),
                  ])),
                ]),
            ],
          ),
          const SizedBox(height: 28),
          const SectionLabel('Top searches'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'No searches in this period.',
            columns: const ['Search', 'Times', 'Results last time'],
            rows: [
              for (final q in asList(d['top_queries']))
                DataRow(cells: [
                  DataCell(Text('${q['query']}')),
                  monoCell(context, '${q['count']}'),
                  monoCell(context, '${q['results']}', color: q['results'] == 0 ? c.danger : null),
                ]),
            ],
          ),
          const SizedBox(height: 28),
          const SectionLabel('Most opened from search'),
          const SizedBox(height: 8),
          TableCard(
            empty: 'No one has opened a search result yet.',
            columns: const ['Product', 'Opened', 'Added to bag'],
            rows: [
              for (final p in asList(d['top_clicked']))
                DataRow(cells: [
                  DataCell(Text('${p['title']}')),
                  monoCell(context, '${p['clicks']}'),
                  monoCell(context, '${p['add_to_cart']}'),
                ]),
            ],
          ),
          const SizedBox(height: 28),
          const SectionLabel('Meaning search'),
          const SizedBox(height: 8),
          _card(context, [
            Text('Finds products that mean the same as the search, even with no word in common. The worker learns each '
                'new phrase and product; until then search uses words only.', style: context.text.bodySmall),
            const SizedBox(height: 12),
            Wrap(spacing: 12, runSpacing: 12, children: [
              StatTile('Searches that used it', '${s['used_vector'] ?? 0}'),
              StatTile('Products learned', '${vectors['products_embedded'] ?? 0}', tone: c.ok),
              StatTile('Products not learned yet', '${vectors['products_missing'] ?? 0}',
                  tone: (vectors['products_missing'] as num? ?? 0) > 0 ? c.warn : null),
              StatTile('Phrases learned', '${vectors['queries_embedded'] ?? 0}'),
              StatTile('Phrases waiting', '${vectors['queries_pending'] ?? 0}'),
            ]),
          ]),
          const SizedBox(height: 28),
          const SectionLabel('Product tags'),
          const SizedBox(height: 8),
          _card(context, [
            Text('Search finds products by their tags in every language. Vestra AI writes them; the dictionary fills in '
                'the basics; tags set by hand stay until you change them.', style: context.text.bodySmall),
            const SizedBox(height: 12),
            Wrap(spacing: 12, runSpacing: 12, children: [
              StatTile('Live products', '${products['live']}'),
              StatTile('Tagged', '${products['tagged']}', tone: c.ok),
              StatTile('Not tagged yet', '${products['untagged']}', tone: (products['untagged'] as num) > 0 ? c.warn : null),
              StatTile('Tags by Vestra AI', '${sources['ai']}'),
              StatTile('Tags from the dictionary', '${sources['dictionary']}'),
              StatTile('Tags set by hand', '${sources['manual']}'),
            ]),
            const SizedBox(height: 14),
            Text('Vestra AI\'s queue', style: context.text.titleSmall),
            const SizedBox(height: 6),
            Wrap(spacing: 6, runSpacing: 6, children: [
              StatusPill('${queue['pending']} waiting', color: c.warn),
              StatusPill('${queue['working']} being tagged', color: c.accent),
              StatusPill('${queue['done']} done', color: c.ok),
              StatusPill('${queue['failed']} failed', color: c.danger),
              StatusPill('${queue['cancelled']} cancelled'),
            ]),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              icon: const Icon(Icons.auto_awesome_outlined),
              label: const Text('Re-tag whole catalogue'),
              onPressed: () => _retagAll(reload),
            ),
          ]),
        ],
      );
    },
  );
}

// Charts ---------------------------------------------------------------------

/// The dashboard's charts over time: searches (with those that found nothing), search time, and what shoppers did
/// with results. Drawn by hand: Console has no chart package.
class _SearchCharts extends StatelessWidget {
  const _SearchCharts({required this.series, required this.hourly});
  final List<Json> series;
  final bool hourly;

  List<num> _of(String key) => [for (final b in series) b[key] as num? ?? 0];

  /// A per-search measure (like search time): no data in buckets without searches, rather than 0.
  List<num?> _perSearch(String key) => [for (final b in series) (b['searches'] as num? ?? 0) == 0 ? null : b[key] as num? ?? 0];

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final labels = [for (final b in series) _indiaLabel('${b['t']}', hourly)];
    final span = hourly ? 'by hour' : 'by day';
    num total(List<num> v) => v.fold<num>(0, (a, b) => a + b);
    num most(Iterable<num> v) => v.fold<num>(0, (a, b) => b > a ? b : a);
    final searches = _of('searches'), zero = _of('zero_results'), p50 = _perSearch('p50_ms'), p95 = _perSearch('p95_ms');
    final clicks = _of('clicks'), carts = _of('add_to_cart');
    return Wrap(spacing: 16, runSpacing: 16, children: [
      _ChartCard(
        title: 'Searches $span',
        summary: '${total(searches)} searches, ${total(zero)} found nothing. Busiest: ${most(searches)} searches.',
        labels: labels,
        series: [('Searches', c.accent, searches), ('Found nothing', c.danger, zero)],
        style: _ChartStyle.overlay,
      ),
      _ChartCard(
        title: 'Search time $span (ms)',
        summary: 'Usual search time up to ${most(p50.nonNulls)} ms. The slowest 5% up to ${most(p95.nonNulls)} ms. '
            'Times without searches are left blank.',
        labels: labels,
        series: [('Usual (P50)', c.ok, p50), ('Slowest 5% (P95)', c.drone, p95)],
        style: _ChartStyle.lines,
      ),
      _ChartCard(
        title: 'What shoppers did $span',
        summary: '${total(clicks)} results opened, ${total(carts)} added to bag.',
        labels: labels,
        series: [('Opened a result', c.accent, clicks), ('Added to bag', c.ok, carts)],
        style: _ChartStyle.grouped,
      ),
    ]);
  }
}

/// Buckets come in India time ("2026-11-12T15:00:00+05:30"): labelled by that clock ("3PM", "12 Nov"), whatever
/// the computer's time zone, by reading the date and time before the offset.
String _indiaLabel(String t, bool hourly) {
  final clock = DateTime.tryParse(t.length >= 19 ? t.substring(0, 19) : t);
  return clock == null ? '' : DateFormat(hourly ? 'ha' : 'd MMM').format(clock);
}

enum _ChartStyle { overlay, grouped, lines }

class _ChartCard extends StatelessWidget {
  const _ChartCard({required this.title, required this.summary, required this.labels, required this.series, required this.style});
  final String title, summary;
  final List<String> labels;
  /// Name, colour and one value per bucket; null is no data (drawn as a gap, not as 0).
  final List<(String, Color, List<num?>)> series;
  final _ChartStyle style;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: 420,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: context.text.titleSmall),
        const SizedBox(height: 6),
        Wrap(spacing: 14, runSpacing: 4, children: [
          for (final (name, color, _) in series)
            Row(mainAxisSize: MainAxisSize.min, children: [
              Container(width: 10, height: 10, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3))),
              const SizedBox(width: 6),
              Text(name, style: context.text.bodySmall),
            ]),
        ]),
        const SizedBox(height: 10),
        Semantics(
          label: '$title. $summary',
          child: ExcludeSemantics(
            child: SizedBox(
              height: 170,
              width: double.infinity,
              child: labels.isEmpty
                  ? Center(child: Text('No searches in this period.', style: context.text.bodySmall))
                  : CustomPaint(
                      painter: _ChartPainter(
                        labels: labels,
                        series: series,
                        style: style,
                        grid: c.line,
                        text: TextStyle(color: c.muted, fontSize: 10),
                      ),
                    ),
            ),
          ),
        ),
      ]),
    );
  }
}

class _ChartPainter extends CustomPainter {
  _ChartPainter({required this.labels, required this.series, required this.style, required this.grid, required this.text});
  final List<String> labels;
  final List<(String, Color, List<num?>)> series;
  final _ChartStyle style;
  final Color grid;
  final TextStyle text;

  /// A round top for the y axis (1, 2, 2.5 or 5 times a power of ten), at least 4 so the steps are whole numbers.
  static double niceMax(num v) {
    if (v <= 4) return 4;
    final mag = math.pow(10, (math.log(v) / math.ln10).floor()).toDouble();
    for (final m in [1, 2, 2.5, 5]) {
      if (m * mag >= v) return m * mag;
    }
    return 10 * mag;
  }

  void _label(Canvas canvas, String s, Offset at, {bool right = false}) {
    final tp = TextPainter(text: TextSpan(text: s, style: text), textDirection: TextDirection.ltr)..layout();
    tp.paint(canvas, right ? at - Offset(tp.width, tp.height / 2) : at - Offset(tp.width / 2, 0));
  }

  @override
  void paint(Canvas canvas, Size size) {
    const left = 40.0, top = 6.0, bottom = 18.0;
    final h = size.height - top - bottom, w = size.width - left;
    final max = niceMax(series.expand((s) => s.$3).nonNulls.fold<num>(0, (a, b) => b > a ? b : a));
    double y(num v) => top + h - h * v / max;
    final gridPaint = Paint()
      ..color = grid
      ..strokeWidth = 1;
    for (var i = 0; i <= 4; i++) {
      final v = max * i / 4;
      canvas.drawLine(Offset(left, y(v)), Offset(size.width, y(v)), gridPaint);
      _label(canvas, v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1), Offset(left - 6, y(v)), right: true);
    }
    final n = labels.length, slot = w / n;
    final every = (n / 7).ceil(); // about 7 labels at most under the chart
    for (var i = 0; i < n; i += every) {
      _label(canvas, labels[i], Offset(left + slot * (i + 0.5), top + h + 4));
    }
    for (final (j, (_, color, values)) in series.indexed) {
      final paint = Paint()..color = color;
      if (style == _ChartStyle.lines) {
        // A gap (no data) breaks the line; a point with gaps on both sides still gets its dot.
        final path = Path();
        for (var i = 0; i < n; i++) {
          final v = values[i];
          if (v == null) continue;
          final p = Offset(left + slot * (i + 0.5), y(v));
          final joined = i > 0 && values[i - 1] != null;
          joined ? path.lineTo(p.dx, p.dy) : path.moveTo(p.dx, p.dy);
          if (n <= 31 || (!joined && (i == n - 1 || values[i + 1] == null))) canvas.drawCircle(p, 2.5, paint);
        }
        canvas.drawPath(
          path,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2,
        );
        continue;
      }
      // Overlay: every series on the same bar, later ones in front. Grouped: side by side.
      final grouped = style == _ChartStyle.grouped;
      final barW = grouped ? slot * 0.7 / series.length : slot * 0.6;
      for (var i = 0; i < n; i++) {
        final v = values[i];
        if (v == null) continue;
        final x = left + slot * i + (grouped ? slot * 0.15 + j * barW : slot * 0.2);
        canvas.drawRRect(
          RRect.fromRectAndCorners(Rect.fromLTRB(x, y(v), x + barW, y(0)), topLeft: const Radius.circular(2), topRight: const Radius.circular(2)),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_ChartPainter old) => true;
}

// Search log -----------------------------------------------------------------

class SearchLogPage extends StatefulWidget {
  const SearchLogPage({super.key});

  @override
  State<SearchLogPage> createState() => _SearchLogPageState();
}

class _SearchLogPageState extends State<SearchLogPage> {
  static const _size = 50;
  int _days = 7, _page = 0;
  String _q = '';
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey('$_days|$_q|$_page'),
    every: const Duration(seconds: 30),
    load: () async => asList(await api('ops_search_log', {
      'p_days': _days,
      'p_query_filter': _q.isEmpty ? null : _q,
      'p_limit': _size,
      'p_offset': _page * _size,
    })),
    builder: (context, rows, _) {
      final c = context.colors;
      return PageFrame(
        title: 'Search log',
        subtitle: 'Every search, newest first, and what came of it.',
        actions: [
          SizedBox(
            width: 260,
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(hintText: 'Find a search', prefixIcon: Icon(Icons.search_rounded)),
              onSubmitted: (v) => setState(() {
                _q = v.trim();
                _page = 0;
              }),
            ),
          ),
          _period(_days, (v) => setState(() {
            _days = v;
            _page = 0;
          })),
        ],
        children: [
          TableCard(
            empty: _q.isEmpty ? 'No searches in this period.' : 'No searches with "$_q".',
            columns: const ['When', 'Typed', 'Read as', 'Results', 'Opened', 'Added to bag', 'Time', 'City', 'How'],
            rows: [
              for (final r in rows)
                DataRow(cells: [
                  DataCell(Text(dayAndTime(r['created_at']))),
                  DataCell(Text('${r['query']}')),
                  DataCell(Text('${r['normalized']}', style: context.text.bodySmall)),
                  DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                    Text('${r['results']}', style: mono(context, color: r['results'] == 0 ? c.danger : null)),
                    if (r['out_of_stock_only'] == true) ...[const SizedBox(width: 6), StatusPill('Only sold out', color: c.warn)],
                  ])),
                  monoCell(context, '${r['clicks']}'),
                  monoCell(context, '${r['add_to_cart']}'),
                  monoCell(context, '${r['latency_ms']} ms'),
                  DataCell(Text('${r['city']}')),
                  DataCell(Text('${r['from_suggestion'] == true ? 'Suggestion' : 'Typed'}${r['signed_in'] == true ? '' : ' · guest'}')),
                ]),
            ],
          ),
          _pager(context, _page, rows.length == _size, (p) => setState(() => _page = p)),
        ],
      );
    },
  );
}

// Tag editing ----------------------------------------------------------------

/// One language's tags as chips: × removes one, typing and Enter adds (commas add several).
class _TagChips extends StatefulWidget {
  const _TagChips({required this.words, required this.onChanged});
  final List<String> words;
  final ValueChanged<List<String>> onChanged;

  @override
  State<_TagChips> createState() => _TagChipsState();
}

class _TagChipsState extends State<_TagChips> {
  final _add = TextEditingController();

  @override
  void dispose() {
    _add.dispose();
    super.dispose();
  }

  void _submit(String v) {
    final words = widget.words;
    final more = <String>[];
    for (final t in v.split(',').map((t) => t.trim())) {
      if (t.isNotEmpty && !words.contains(t) && !more.contains(t)) more.add(t);
    }
    _add.clear();
    if (more.isNotEmpty) widget.onChanged([...words, ...more].take(25).toList());
  }

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 6,
    runSpacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      for (final w in widget.words)
        InputChip(
          label: Text(w),
          visualDensity: VisualDensity.compact,
          onDeleted: () => widget.onChanged([...widget.words]..remove(w)),
          deleteButtonTooltipMessage: 'Remove $w',
        ),
      SizedBox(
        width: 170,
        child: TextField(
          controller: _add,
          inputFormatters: [LengthLimitingTextInputFormatter(40)],
          decoration: const InputDecoration(isDense: true, hintText: 'Add a tag'),
          onSubmitted: _submit,
        ),
      ),
    ],
  );
}

/// Tags in every language, editable. With [current], each language also shows what search uses now.
class _TagEditor extends StatelessWidget {
  const _TagEditor({required this.tags, required this.onChanged, this.current});
  final Map<String, List<String>> tags;
  final ValueChanged<Map<String, List<String>>> onChanged;
  final dynamic current;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    for (final l in tagLanguages.entries)
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 84, child: Padding(padding: const EdgeInsets.only(top: 6), child: Text(l.value, style: context.text.titleSmall))),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (current != null) ...[
                Text('Now: ${_words(current, l.key).isEmpty ? 'none' : _words(current, l.key).join(', ')}',
                    style: context.text.bodySmall?.copyWith(color: context.colors.muted)),
                const SizedBox(height: 4),
              ],
              _TagChips(words: tags[l.key] ?? [], onChanged: (w) => onChanged({...tags, l.key: w})),
            ]),
          ),
        ]),
      ),
  ]);
}

/// Adds the words in [more] (a {lang: [...]} map) that [tags] doesn't have yet.
Map<String, List<String>> _merge(Map<String, List<String>> tags, dynamic more) => {
  for (final l in tagLanguages.keys) l: {...tags[l] ?? [], ..._words(more, l)}.take(25).toList(),
};

/// Edits a product's tags by hand. "Quick tags" fills in the dictionary's words for its name. True if saved.
Future<bool> _editTags(BuildContext context, Json p) async {
  var tags = _tagMap(p['tags']);
  final saved = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, set) => AlertDialog(
        title: Text('Tags for ${p['title']}'),
        content: SizedBox(
          width: 640,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Search finds this product by these words. Up to 25 in each language. Tags you save here stay until '
                  'you change them.', style: context.text.bodySmall),
              const SizedBox(height: 14),
              _TagEditor(tags: tags, onChanged: (t) => set(() => tags = t)),
            ]),
          ),
        ),
        actions: [
          TextButton.icon(
            icon: const Icon(Icons.bolt_rounded),
            label: const Text('Quick tags'),
            onPressed: () async {
              final q = await attempt(context, () async => asJson(await api('ops_quick_tags', {'p_title': p['title']})));
              if (q != null) set(() => tags = _merge(tags, q['tags']));
            },
          ),
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              final ok = await attempt(context, () async => asJson(await api('ops_set_product_tags', {'p_product': p['id'], 'p_tags': tags})));
              if (ok != null && context.mounted) Navigator.pop(context, true);
            },
            child: const Text('Save tags'),
          ),
        ],
      ),
    ),
  );
  return saved == true;
}

// Review AI tags --------------------------------------------------------------

class TagReviewPage extends StatefulWidget {
  const TagReviewPage({super.key});

  @override
  State<TagReviewPage> createState() => _TagReviewPageState();
}

class _TagReviewPageState extends State<TagReviewPage> {
  static const _size = 20;
  int _page = 0;

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey(_page),
    load: () async => asList(await api('ops_tag_review_queue', {'p_limit': _size, 'p_offset': _page * _size})),
    builder: (context, products, reload) => PageFrame(
      title: 'Review AI tags',
      subtitle: 'AI makes mistakes: check tags before shoppers see them, Tamil most of all. Fix a tag, then approve.',
      actions: [IconButton(tooltip: 'Refresh', onPressed: reload, icon: const Icon(Icons.refresh_rounded))],
      children: [
        if (products.isEmpty)
          const MessagePanel(icon: Icons.task_alt_rounded, title: 'Nothing to review', body: 'New AI tags show up here.'),
        for (final p in products) _ReviewCard(key: ValueKey('${p['id']}|${p['updated_at']}'), product: p, onDone: reload),
        if (products.isNotEmpty || _page > 0) _pager(context, _page, products.length == _size, (p) => setState(() => _page = p)),
      ],
    ),
  );
}

class _ReviewCard extends StatefulWidget {
  const _ReviewCard({super.key, required this.product, required this.onDone});
  final Json product;
  final Future<void> Function() onDone;

  @override
  State<_ReviewCard> createState() => _ReviewCardState();
}

class _ReviewCardState extends State<_ReviewCard> {
  late var _tags = _tagMap(widget.product['suggested']);
  bool _edited = false, _busy = false;

  /// Approves or rejects, says so, and reloads the queue so the next product moves up.
  Future<void> _run(String fn, Json args, String done) async {
    setState(() => _busy = true);
    final ok = await attempt(context, () async => (await api<dynamic>(fn, args)) ?? true);
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok != null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(done), duration: const Duration(seconds: 3), persist: false));
    }
    await widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.product;
    return _card(context, [
      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: 96, height: 120, child: ProductSwatch(image: p['image'] as String?, radius: 12)),
        const SizedBox(width: 16),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${p['brand']} · ${p['category']}', style: context.text.bodySmall),
            Text('${p['title']}', style: context.text.titleLarge),
            const SizedBox(height: 4),
            Text('"Now" is what search uses today. The chips are Vestra AI\'s suggestion.', style: context.text.bodySmall),
            const SizedBox(height: 12),
            _TagEditor(
              tags: _tags,
              current: p['tags'],
              onChanged: (t) => setState(() {
                _tags = t;
                _edited = true;
              }),
            ),
            Wrap(spacing: 8, runSpacing: 8, children: [
              FilledButton(
                onPressed: _busy
                    ? null
                    : () => _run('ops_approve_tags', {'p_product': p['id'], if (_edited) 'p_tags': _tags},
                        _edited ? 'Approved your edited tags for ${p['title']}.' : 'Approved tags for ${p['title']}.'),
                child: Text(_edited ? 'Approve with edits' : 'Approve'),
              ),
              if (_edited)
                TextButton(
                  onPressed: () => setState(() {
                    _tags = _tagMap(p['suggested']);
                    _edited = false;
                  }),
                  child: const Text('Undo edits'),
                ),
              OutlinedButton(
                onPressed: _busy ? null : () => _run('ops_reject_tags', {'p_product': p['id']}, 'Rejected AI tags for ${p['title']}.'),
                child: const Text('Reject'),
              ),
            ]),
          ]),
        ),
      ]),
    ]);
  }
}

// Products & tags ---------------------------------------------------------------

class ProductTagsPage extends StatefulWidget {
  const ProductTagsPage({super.key});

  @override
  State<ProductTagsPage> createState() => _ProductTagsPageState();
}

class _ProductTagsPageState extends State<ProductTagsPage> {
  static const _size = 50;
  int _page = 0, _version = 0;
  String _q = '';
  final _search = TextEditingController();

  /// Products Vestra AI is writing tags for: id → (title, when asked).
  final _writing = <String, (String, DateTime)>{};
  Timer? _poll;
  ScaffoldMessengerState? _messenger; // kept, to clear this page's notes when another page opens

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _messenger = ScaffoldMessenger.of(context);
  }

  @override
  void dispose() {
    _poll?.cancel();
    _messenger?.hideCurrentSnackBar();
    _search.dispose();
    super.dispose();
  }

  Future<void> _generate(Json p) async {
    final r = await attempt(context, () async => asJson(await api('ops_request_ai_tags', {'p_product': p['id']})));
    if (r == null || !mounted) return;
    setState(() => _writing[p['id'] as String] = (p['title'] as String, DateTime.now()));
    _poll ??= Timer(const Duration(seconds: 5), _check);
  }

  /// 5 seconds after the last check ended (never two at once): has the AI finished any product we asked for? Gives up waiting after 3 minutes.
  Future<void> _check() async {
    for (final MapEntry(key: id, value: (title, asked)) in [..._writing.entries]) {
      // shortcut: finds the product by the longest word of its title (ops_product_tags matches text, not ids).
      final word = title.split(RegExp(r'[^\p{L}\p{N}\p{M}-]+', unicode: true)).reduce((a, b) => b.length > a.length ? b : a);
      Json? row;
      try {
        row = asList(await api('ops_product_tags', {'p_query': word, 'p_limit': 100})).where((r) => r['id'] == id).firstOrNull;
      } catch (_) {
        continue; // try again on the next tick
      }
      if (!mounted) return;
      final job = row?['job'] is Map ? asJson(row!['job']) : null;
      final String? note = switch (job?['status']) {
        'done' when row?['review_status'] == 'needs_review' => 'Vestra AI wrote tags for $title. Check them before shoppers see them.',
        'done' => 'Vestra AI finished $title but had nothing new to add.',
        'failed' || 'cancelled' => 'Vestra AI couldn\'t tag $title${job?['last_error'] == null ? '' : ': ${job!['last_error']}'}',
        _ when DateTime.now().difference(asked) > const Duration(minutes: 3) =>
          'Vestra AI is still busy with $title. Its tags will show up in "Review AI tags" when ready.',
        _ => null,
      };
      if (note == null) continue;
      setState(() {
        _writing.remove(id);
        _version++;
      });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(note),
        // A note with an action stays until closed unless told otherwise.
        duration: const Duration(seconds: 6),
        persist: false,
        action: row?['review_status'] == 'needs_review'
            ? SnackBarAction(label: 'Review', onPressed: () => openPage(context, 'Review AI tags'))
            : null,
      ));
    }
    _poll = _writing.isEmpty ? null : Timer(const Duration(seconds: 5), _check);
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    key: ValueKey('$_q|$_page|$_version'),
    load: () async => asList(await api('ops_product_tags', {'p_query': _q.isEmpty ? null : _q, 'p_limit': _size, 'p_offset': _page * _size})),
    builder: (context, products, reload) {
      final c = context.colors;
      return PageFrame(
        title: 'Products & tags',
        subtitle: 'The words search finds each product by, in every language.',
        actions: [
          SizedBox(
            width: 280,
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(hintText: 'Name, brand or tag', prefixIcon: Icon(Icons.search_rounded)),
              onSubmitted: (v) => setState(() {
                _q = v.trim();
                _page = 0;
              }),
            ),
          ),
        ],
        children: [
          if (products.isEmpty) MessagePanel(icon: Icons.sell_outlined, title: _q.isEmpty ? 'No products yet' : 'Nothing matches "$_q"'),
          for (final p in products)
            Builder(builder: (context) {
              final job = p['job'] is Map ? asJson(p['job']) : null;
              final writing = _writing.containsKey(p['id']);
              return _card(context, [
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(width: 56, height: 70, child: ProductSwatch(image: p['image'] as String?, radius: 10)),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('${p['brand']} · ${p['category']}', style: context.text.bodySmall),
                      Text('${p['title']}', style: context.text.titleMedium),
                      const SizedBox(height: 6),
                      Wrap(spacing: 6, runSpacing: 6, children: [
                        if (p['status'] != 'live') StatusPill(humanize(p['status'] as String?)),
                        StatusPill(switch (p['source']) {
                          'ai' => 'Tags by Vestra AI',
                          'dictionary' => 'Tags from the dictionary',
                          'manual' => 'Tags set by hand',
                          _ => 'No tags yet',
                        }, color: p['source'] == null ? c.warn : c.ok),
                        if (p['review_status'] == 'needs_review') StatusPill('AI tags to review', color: c.warn),
                        if (p['review_status'] == 'rejected') StatusPill('Last AI tags rejected', color: c.danger),
                        if (job != null && job['status'] != 'done' && job['status'] != 'cancelled')
                          StatusPill(switch (job['status']) {
                            'pending' => 'Waiting for Vestra AI',
                            'working' => 'Vestra AI is tagging',
                            'failed' => 'Vestra AI failed${job['last_error'] == null ? '' : ': ${job['last_error']}'}',
                            _ => humanize(job['status'] as String?),
                          }, color: job['status'] == 'failed' ? c.danger : c.accent),
                      ]),
                      const SizedBox(height: 8),
                      for (final l in tagLanguages.entries)
                        if (_words(p['tags'], l.key).isNotEmpty)
                          Text.rich(TextSpan(children: [
                            TextSpan(text: '${l.value}: ', style: const TextStyle(fontWeight: FontWeight.w700)),
                            TextSpan(text: _words(p['tags'], l.key).join(', ')),
                          ]), style: context.text.bodySmall),
                      const SizedBox(height: 8),
                      Wrap(spacing: 4, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                        TextButton.icon(
                          icon: const Icon(Icons.edit_outlined, size: 18),
                          label: const Text('Edit tags'),
                          onPressed: () async {
                            if (await _editTags(context, p)) await reload();
                          },
                        ),
                        if (writing)
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            const SizedBox(width: 12),
                            SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: c.accent)),
                            const SizedBox(width: 8),
                            Text('Vestra AI is writing tags…', style: context.text.bodySmall),
                          ])
                        else
                          TextButton.icon(
                            icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                            label: const Text('Generate with AI'),
                            onPressed: () => _generate(p),
                          ),
                        if (p['review_status'] == 'needs_review')
                          TextButton(onPressed: () => openPage(context, 'Review AI tags'), child: const Text('Review')),
                        TextButton.icon(
                          icon: const Icon(Icons.refresh_rounded, size: 18),
                          label: const Text('Re-tag'),
                          onPressed: () async {
                            final r = await attempt(context, () async => asJson(await api('ops_retag', {'p_product': p['id']})));
                            if (r == null || !context.mounted) return;
                            showNote(context, r['queued'] == 1 ? 'Sent to Vestra AI. Its tags will wait for review.' : 'Already waiting for Vestra AI.');
                            await reload();
                          },
                        ),
                      ]),
                    ]),
                  ),
                ]),
              ]);
            }),
          if (products.isNotEmpty || _page > 0) _pager(context, _page, products.length == _size, (p) => setState(() => _page = p)),
        ],
      );
    },
  );
}

// Test search -------------------------------------------------------------------

class SearchTestPage extends StatefulWidget {
  const SearchTestPage({super.key});

  @override
  State<SearchTestPage> createState() => _SearchTestPageState();
}

const _fieldNames = {'title': 'name', 'brand': 'brand', 'category': 'category', 'tag': 'tag', 'fuzzy': 'close spelling'};

class _SearchTestPageState extends State<SearchTestPage> {
  String? _store;
  String _q = '';
  final _search = TextEditingController();
  bool _argRead = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final q = pageArg(context)?['query'] as String?;
    if (!_argRead && q != null) {
      _search.text = _q = q;
    }
    _argRead = true;
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('list_stores')),
    builder: (context, stores, _) {
      final active = stores.where((s) => s['is_active'] == true).toList();
      final store = _store ?? active.firstOrNull?['id'] as String?;
      return PageFrame(
        title: 'Test search',
        subtitle: 'See what a search finds at a store and why. Test searches aren\'t counted in the dashboard.',
        children: [
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final s in active)
              ChoiceChip(
                label: Text('${s['code']} · ${s['name']}'),
                selected: store == s['id'],
                onSelected: (_) => setState(() => _store = s['id'] as String),
              ),
          ]),
          const SizedBox(height: 12),
          SizedBox(
            width: 420,
            child: TextField(
              controller: _search,
              textInputAction: TextInputAction.search,
              decoration: const InputDecoration(
                hintText: 'Try "laal saadi", "कुर्ता" or "புடவை"',
                prefixIcon: Icon(Icons.search_rounded),
              ),
              onSubmitted: (v) => setState(() => _q = v.trim()),
            ),
          ),
          const SizedBox(height: 20),
          if (store != null && _q.isNotEmpty)
            Live<Json>(
              key: ValueKey('$store|$_q'),
              loadingLabel: 'Searching for "$_q"…',
              load: () async => asJson(await api('ops_search_test', {'p_store': store, 'p_query': _q})),
              builder: (context, r, _) => _TestResult(result: r),
            ),
        ],
      );
    },
  );
}

class _TestResult extends StatelessWidget {
  const _TestResult({required this.result});
  final Json result;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final results = asList(result['results']);
    Color viaColor(String? via) => switch (via) { 'synonym' => c.accent, 'dictionary' => c.drone, _ => c.muted };
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('Read as "${result['normalized'] ?? ''}" · ${result['total']} product${result['total'] == 1 ? '' : 's'}',
          style: context.text.titleMedium),
      const SizedBox(height: 4),
      Text(
        result['vector_cached'] == true
            ? 'This phrase has been learned: results include products that match its meaning.'
            : 'New phrase: keyword results now, meaning results after the worker learns it.',
        style: context.text.bodySmall,
      ),
      const SizedBox(height: 10),
      const SectionLabel('What each word can mean'),
      const SizedBox(height: 8),
      Wrap(spacing: 6, runSpacing: 6, children: [
        StatusPill('as typed', color: c.muted),
        StatusPill('synonym', color: c.accent),
        StatusPill('dictionary', color: c.drone),
      ]),
      const SizedBox(height: 8),
      for (final g in asList(result['groups']))
        _card(context, [
          Text('${g['gram']}', style: context.text.titleSmall),
          const SizedBox(height: 6),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final (i, t) in (g['terms'] as List).indexed) StatusPill('$t', color: viaColor((g['via'] as List)[i] as String?)),
          ]),
        ]),
      const SizedBox(height: 12),
      const SectionLabel('Results, best first'),
      const SizedBox(height: 8),
      if (results.isEmpty)
        const MessagePanel(icon: Icons.search_off_rounded, title: 'Nothing found', body: 'Add a synonym or tags so this search finds the right products.'),
      for (final p in results)
        _card(context, [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(
              width: 56,
              height: 70,
              child: ProductSwatch(hex: p['colour_hex'] as String?, category: p['category'] as String?, image: p['image'] as String?, radius: 10),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${p['brand']}', style: context.text.bodySmall),
                Text('${p['title']}', style: context.text.titleMedium),
                const SizedBox(height: 4),
                Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  PriceTag(price: p['price'] as num, mrp: p['mrp'] as num?, size: 13),
                  if (p['in_stock'] != true) StatusPill('Sold out at this store', color: c.warn),
                  Text('Score ${p['score']} · ${p['matched']} word${p['matched'] == 1 ? '' : 's'} matched', style: mono(context, size: 12)),
                ]),
                const SizedBox(height: 6),
                Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final why in asList(p['reasons']))
                    if (why['field'] == 'vector')
                      StatusPill('Meaning match ${(why['similarity'] as num).toStringAsFixed(2)}', color: c.ok)
                    else
                      StatusPill(
                        '"${why['group']}" in ${_fieldNames[why['field']] ?? why['field']}'
                        '${why['lang'] == null ? '' : ' (${tagLanguages[why['lang']] ?? why['lang']})'}'
                        '${why['term'] == why['group'] ? '' : ' as "${why['term']}"'}',
                        color: viaColor(why['via'] as String?),
                      ),
                ]),
              ]),
            ),
          ]),
        ]),
    ]);
  }
}

// Synonyms & chips --------------------------------------------------------------

/// Adds a synonym (prefilled with [term]) or edits [synonym]. True if saved.
Future<bool> editSynonym(BuildContext context, {Json? synonym, String? term}) async =>
    await showDialog<bool>(context: context, builder: (_) => _SynonymDialog(synonym: synonym, term: term)) ?? false;

class _SynonymDialog extends StatefulWidget {
  const _SynonymDialog({this.synonym, this.term});
  final Json? synonym;
  final String? term;

  @override
  State<_SynonymDialog> createState() => _SynonymDialogState();
}

class _SynonymDialogState extends State<_SynonymDialog> {
  late final _term = TextEditingController(text: widget.synonym?['term'] as String? ?? widget.term ?? '');
  late final _to = TextEditingController(text: (widget.synonym?['expands_to'] as List? ?? const []).join(', '));
  late final _label = TextEditingController(text: widget.synonym?['intent_label'] as String? ?? '');
  late final _sort = TextEditingController(text: '${widget.synonym?['sort'] ?? 0}');
  bool _busy = false;

  @override
  void dispose() {
    for (final c in [_term, _to, _label, _sort]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    final ok = await attempt(context, () async => asList(await api('ops_save_synonym', {
      'p_term': _term.text.trim(),
      'p_expands_to': [for (final w in _to.text.split(',')) if (w.trim().isNotEmpty) w.trim()],
      'p_intent_label': _label.text.trim().isEmpty ? null : _label.text.trim(),
      'p_sort': int.tryParse(_sort.text.trim()) ?? 0,
    })));
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok != null) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.synonym == null ? 'Add a synonym' : 'Change synonym'),
    content: SizedBox(
      width: 480,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        TextField(
          controller: _term,
          enabled: widget.synonym == null,
          autofocus: widget.synonym == null && widget.term == null,
          decoration: const InputDecoration(labelText: 'When shoppers search for', hintText: 'e.g. saadi'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _to,
          autofocus: widget.term != null,
          decoration: const InputDecoration(
            labelText: 'Also find',
            hintText: 'e.g. saree, sari',
            helperText: 'Words separated by commas, up to 20',
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _label,
          inputFormatters: [LengthLimitingTextInputFormatter(30)],
          decoration: const InputDecoration(
            labelText: 'Chip in the app (optional)',
            hintText: 'e.g. लाल साड़ी',
            helperText: 'Shown under the app\'s search box. Tapping it searches this word.',
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _sort,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: 'Chip order', helperText: 'Lower numbers come first'),
        ),
      ]),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
      FilledButton(onPressed: _busy ? null : _save, child: const Text('Save')),
    ],
  );
}

class SynonymsPage extends StatefulWidget {
  const SynonymsPage({super.key});

  @override
  State<SynonymsPage> createState() => _SynonymsPageState();
}

class _SynonymsPageState extends State<SynonymsPage> {
  int _version = 0;

  void _changed(bool saved) {
    if (saved && mounted) setState(() => _version++);
  }

  @override
  Widget build(BuildContext context) => Live<(List<Json>, List<Json>)>(
    key: ValueKey(_version),
    load: () async => (asList(await api('ops_synonyms')), asList(await api('search_intents'))),
    builder: (context, data, _) {
      final (synonyms, chips) = data;
      final c = context.colors;
      return PageFrame(
        title: 'Synonyms & chips',
        subtitle: 'A synonym makes one word find others: "saadi" finds sarees. Give it a chip and it also shows under the '
            'app\'s search box.',
        actions: [
          FilledButton.icon(
            icon: const Icon(Icons.add_rounded),
            label: const Text('Add a synonym'),
            onPressed: () async => _changed(await editSynonym(context)),
          ),
        ],
        children: [
          const SectionLabel('Chips shoppers see now'),
          const SizedBox(height: 8),
          _card(context, [
            if (chips.isEmpty)
              Text('No chips yet. Give a synonym a chip label to add one.', style: context.text.bodySmall)
            else
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final i in chips) Tooltip(message: 'Searches "${i['query']}"', child: Chip(label: Text('${i['label']}'))),
              ]),
            const SizedBox(height: 6),
            Text('The app shows the first 8, in order.', style: context.text.bodySmall?.copyWith(color: c.muted)),
          ]),
          const SizedBox(height: 12),
          TableCard(
            empty: 'No synonyms yet.',
            columns: const ['When shoppers search for', 'Also find', 'Chip', 'Order', ''],
            rows: [
              for (final s in synonyms)
                DataRow(cells: [
                  DataCell(Text('${s['term']}', style: context.text.titleSmall)),
                  DataCell(SizedBox(width: 280, child: Text((s['expands_to'] as List).join(', '), maxLines: 2, overflow: TextOverflow.ellipsis))),
                  DataCell(s['intent_label'] == null ? Text('—', style: TextStyle(color: c.muted)) : StatusPill('${s['intent_label']}', color: c.accent)),
                  monoCell(context, s['intent_label'] == null ? '' : '${s['sort']}'),
                  DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                      tooltip: 'Change',
                      icon: const Icon(Icons.edit_outlined, size: 18),
                      onPressed: () async => _changed(await editSynonym(context, synonym: s)),
                    ),
                    IconButton(
                      tooltip: 'Delete',
                      icon: Icon(Icons.delete_outline_rounded, size: 18, color: c.danger),
                      onPressed: () async {
                        if (!await confirm(context, 'Delete "${s['term']}"?', 'Searches for it will no longer find these words.', yes: 'Delete')) return;
                        if (!context.mounted) return;
                        _changed(await attempt(context, () => api('ops_delete_synonym', {'p_term': s['term']})) != null);
                      },
                    ),
                  ])),
                ]),
            ],
          ),
        ],
      );
    },
  );
}
