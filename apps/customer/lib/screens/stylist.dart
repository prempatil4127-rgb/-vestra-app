import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';
import 'shop.dart';

/// One turn of the chat: what the shopper asked (words and maybe a photo), or the stylist's answer.
class _Turn {
  _Turn.ask(this.text, [this.photo]) : answer = null;
  _Turn.answer(Json this.answer)
      : text = answer['reply'] as String,
        photo = null;
  final String text;
  final Uint8List? photo;
  final Json? answer;
}

/// Ask Vestra: a stylist chat like a shop assistant. Words or a photo in; style ideas made of pieces in stock out, and
/// chips to narrow down. With [photo] it opens the camera-or-gallery sheet straight away.
class StylistScreen extends StatefulWidget {
  const StylistScreen({super.key, this.photo = false});
  final bool photo;

  @override
  State<StylistScreen> createState() => _StylistScreenState();
}

class _StylistScreenState extends State<StylistScreen> {
  static const _starters = [
    'An outfit for a friend\'s haldi',
    'Office wear under 1500',
    'Black party dress',
    'Cushions and a candle for a cosy room',
  ];
  final _turns = <_Turn>[];
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    if (widget.photo) WidgetsBinding.instance.addPostFrameCallback((_) => _photo());
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _photo() async {
    final picked = await attempt(context, () => pickPhoto(context, size: 1024));
    if (picked != null) await _ask(_input.text, photo: picked);
  }

  Future<void> _ask(String text, {(Uint8List, String)? photo}) async {
    final words = text.trim();
    if (_busy || (words.isEmpty && photo == null)) return;
    final history = [
      for (final t in _turns) {'role': t.answer == null ? 'user' : 'assistant', 'text': t.text},
    ];
    setState(() {
      _turns.add(_Turn.ask(words, photo?.$1));
      _busy = true;
    });
    _input.clear();
    _toEnd();
    final answer = await attempt(context, () => askStylist({
          'message': words,
          'history': history,
          'store_id': app.storeId,
          if (photo != null) 'image': {'media_type': 'image/${photo.$2}', 'data': base64Encode(photo.$1)},
        }));
    if (!mounted) return;
    setState(() {
      if (answer != null) _turns.add(_Turn.answer(answer));
      _busy = false;
    });
    _toEnd();
  }

  void _toEnd() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          _scroll.animateTo(_scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
        }
      });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Ask Vestra'),
          Text('Your stylist', style: context.text.bodySmall),
        ]),
      ),
      body: Column(children: [
        Expanded(
          child: _turns.isEmpty
              ? ListView(padding: const EdgeInsets.fromLTRB(16, 24, 16, 16), children: [
                  Icon(Icons.auto_awesome_rounded, color: c.accent, size: 34),
                  const SizedBox(height: 10),
                  Text('Hi, I\'m your Vestra stylist.', style: editorial(context, size: 28)),
                  const SizedBox(height: 6),
                  Text('Tell me the occasion, a colour or your budget, or send a photo of a look you like. '
                      'I\'ll find pieces in stock near you.', style: context.text.bodyMedium),
                  const SizedBox(height: 20),
                  for (final s in _starters)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(alignment: Alignment.centerLeft, padding: const EdgeInsets.all(14)),
                        onPressed: () => _ask(s),
                        child: Text(s),
                      ),
                    ),
                ])
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  itemCount: _turns.length + (_busy ? 1 : 0),
                  itemBuilder: (context, i) {
                    if (i == _turns.length) return const _Thinking();
                    final t = _turns[i];
                    return t.answer == null
                        ? _Asked(turn: t)
                        : _Answer(answer: t.answer!, last: i == _turns.length - 1 && !_busy, onChip: _ask);
                  },
                ),
        ),
        SafeArea(
          top: false,
          child: Container(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
            decoration: BoxDecoration(color: c.surface, border: Border(top: BorderSide(color: c.line))),
            child: Row(children: [
              IconButton(tooltip: 'Search by photo', onPressed: _busy ? null : _photo, icon: const Icon(Icons.photo_camera_outlined)),
              Expanded(
                child: TextField(
                  controller: _input,
                  minLines: 1,
                  maxLines: 3,
                  maxLength: 500,
                  textInputAction: TextInputAction.send,
                  onSubmitted: _ask,
                  decoration: const InputDecoration(hintText: 'e.g. a kurta for office under 1500', counterText: '', isDense: true),
                ),
              ),
              const SizedBox(width: 6),
              IconButton.filled(tooltip: 'Send', onPressed: _busy ? null : () => _ask(_input.text), icon: const Icon(Icons.arrow_upward_rounded)),
            ]),
          ),
        ),
      ]),
    );
  }
}

class _Asked extends StatelessWidget {
  const _Asked({required this.turn});
  final _Turn turn;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.fromLTRB(64, 0, 16, 12),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: context.colors.tint, borderRadius: BorderRadius.circular(16)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            if (turn.photo != null)
              ClipRRect(borderRadius: BorderRadius.circular(10), child: Image.memory(turn.photo!, width: 160, fit: BoxFit.cover)),
            if (turn.photo != null && turn.text.isNotEmpty) const SizedBox(height: 8),
            if (turn.text.isNotEmpty) Text(turn.text, style: context.text.bodyLarge),
          ]),
        ),
      );
}

class _Thinking extends StatelessWidget {
  const _Thinking();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Row(children: [
          const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 10),
          Text('Finding pieces for you…', style: context.text.bodyMedium?.copyWith(color: context.colors.muted)),
        ]),
      );
}

/// The stylist's reply, its style ideas side by side, and (on the latest answer) chips to narrow down.
class _Answer extends StatelessWidget {
  const _Answer({required this.answer, required this.last, required this.onChip});
  final Json answer;
  final bool last;
  final ValueChanged<String> onChip;

  @override
  Widget build(BuildContext context) {
    final ideas = asList(answer['ideas']);
    final chips = [for (final f in answer['follow_ups'] as List) f as String];
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 48, 10),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(Icons.auto_awesome_rounded, size: 18, color: context.colors.accent),
            const SizedBox(width: 8),
            Expanded(child: Text(answer['reply'] as String, style: context.text.bodyLarge)),
          ]),
        ),
        if (ideas.isNotEmpty)
          SizedBox(
            height: 330,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: ideas.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) => _IdeaCard(idea: ideas[i], wide: ideas.length == 1),
            ),
          ),
        if (last && chips.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Wrap(spacing: 8, runSpacing: 8, children: [
              for (final f in chips) ActionChip(label: Text(f), onPressed: () => onChip(f)),
            ]),
          ),
      ]),
    );
  }
}

/// One idea: a collage of its pieces, its name and line, and the way in to all of them.
class _IdeaCard extends StatelessWidget {
  const _IdeaCard({required this.idea, required this.wide});
  final Json idea;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final products = asList(idea['products']);
    final c = context.colors;
    Widget photo(int i) => i < products.length
        ? ProductSwatch(hex: products[i]['colour_hex'] as String?, image: products[i]['image'] as String?, radius: 0)
        : ColoredBox(color: c.tint);
    void open() => Navigator.push(context, MaterialPageRoute(builder: (_) => _IdeaScreen(idea: idea)));
    return SizedBox(
      width: wide ? MediaQuery.sizeOf(context).width - 32 : 290,
      child: Material(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: open,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(
              height: 200,
              width: double.infinity,
              // One big photo and two small ones; a single photo when there are fewer than three pieces.
              child: products.length < 3
                  ? photo(0)
                  : Row(children: [
                      Expanded(flex: 3, child: photo(0)),
                      const SizedBox(width: 2),
                      Expanded(
                        flex: 2,
                        child: Column(children: [
                          Expanded(child: photo(1)),
                          const SizedBox(height: 2),
                          Expanded(child: photo(2)),
                        ]),
                      ),
                    ]),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(idea['title'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: editorial(context, size: 22)),
                  const SizedBox(height: 2),
                  Text(idea['line'] as String, maxLines: 2, overflow: TextOverflow.ellipsis, style: context.text.bodySmall),
                  const Spacer(),
                  FilledButton.tonalIcon(
                    onPressed: open,
                    icon: const Icon(Icons.grid_view_rounded, size: 18),
                    label: Text('View ${products.length} piece${products.length == 1 ? '' : 's'}'),
                  ),
                ]),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _IdeaScreen extends StatelessWidget {
  const _IdeaScreen({required this.idea});
  final Json idea;

  @override
  Widget build(BuildContext context) {
    final products = asList(idea['products']);
    return Scaffold(
      appBar: AppBar(title: Text(idea['title'] as String)),
      bottomNavigationBar: const BagBar(),
      body: CustomScrollView(slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Text(idea['line'] as String, style: editorial(context, size: 22)),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          sliver: SliverGrid.builder(
            gridDelegate: productGridDelegate,
            itemCount: products.length,
            itemBuilder: (context, i) => ProductCard(product: products[i]),
          ),
        ),
      ]),
    );
  }
}
