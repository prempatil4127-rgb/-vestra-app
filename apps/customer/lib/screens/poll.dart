import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:vestra_core/vestra_core.dart';

import 'product.dart';

/// An outfit poll: friends give each piece a fire or a no; the owner sees the tally and shares the code.
class PollScreen extends StatelessWidget {
  const PollScreen({super.key, required this.code});
  final String code;

  @override
  Widget build(BuildContext context) => Live<Json>(
        every: const Duration(seconds: 10),
        load: () async => asJson(await api('poll_view', {'p_code': code})),
        wrap: (w) => Scaffold(appBar: AppBar(title: const Text('Outfit poll')), body: w),
        builder: (context, poll, reload) => _Poll(poll: poll, reload: reload),
      );
}

class _Poll extends StatefulWidget {
  const _Poll({required this.poll, required this.reload});
  final Json poll;
  final Future<void> Function() reload;

  @override
  State<_Poll> createState() => _PollState();
}

class _PollState extends State<_Poll> {
  late Json _poll = widget.poll;

  @override
  void didUpdateWidget(_Poll old) {
    super.didUpdateWidget(old);
    _poll = widget.poll;
  }

  Future<void> _vote(String product, int vote) async {
    final p = asJson(await api('poll_vote', {'p_code': _poll['code'], 'p_product': product, 'p_vote': vote}));
    if (mounted) setState(() => _poll = p);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final mine = _poll['mine'] == true;
    final open = _poll['open'] == true;
    final voters = (_poll['voters'] as num).toInt();
    return Scaffold(
      appBar: AppBar(title: Text(_poll['title'] as String)),
      bottomNavigationBar: mine && open
          ? SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: FilledButton.icon(
                  onPressed: () => sharePoll(_poll),
                  icon: const Icon(Icons.ios_share_rounded),
                  label: const Text('Share the code with friends'),
                ),
              ),
            )
          : null,
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Text(mine ? 'Your poll' : '${_poll['owner']} wants your vote', style: context.text.headlineSmall),
        const SizedBox(height: 4),
        Text(
          !open
              ? 'This poll has closed. $voters friend${voters == 1 ? '' : 's'} voted.'
              : mine
                  ? 'Code ${_poll['code']} · $voters friend${voters == 1 ? '' : 's'} voted so far. Open for 48 hours.'
                  : 'Fire what they should get, no to what they should skip.',
          style: context.text.bodyMedium?.copyWith(color: c.muted),
        ),
        const SizedBox(height: 12),
        for (final i in asList(_poll['items']))
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(children: [
                InkWell(
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => ProductScreen(id: i['id'] as String))),
                  child: SizedBox(width: 64, height: 80, child: ProductSwatch(hex: null, image: i['image'] as String?, radius: 10)),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(i['title'] as String, style: context.text.titleSmall, maxLines: 2, overflow: TextOverflow.ellipsis),
                    Text('${i['brand']}${i['price'] == null ? '' : ' · ${rupees(i['price'] as num)}'}', style: context.text.bodySmall),
                  ]),
                ),
                _VoteButton(
                  emoji: '🔥',
                  label: 'Get it',
                  count: (i['up'] as num).toInt(),
                  picked: i['my_vote'] == 1,
                  onTap: mine || !open ? null : () => attempt(context, () => _vote(i['id'] as String, 1)),
                ),
                const SizedBox(width: 6),
                _VoteButton(
                  emoji: '👎',
                  label: 'Skip it',
                  count: (i['down'] as num).toInt(),
                  picked: i['my_vote'] == -1,
                  onTap: mine || !open ? null : () => attempt(context, () => _vote(i['id'] as String, -1)),
                ),
              ]),
            ),
          ),
      ]),
    );
  }
}

class _VoteButton extends StatelessWidget {
  const _VoteButton({required this.emoji, required this.label, required this.count, required this.picked, this.onTap});
  final String emoji, label;
  final int count;
  final bool picked;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: onTap != null,
      selected: picked,
      label: '$label, $count',
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: ExcludeSemantics(
          child: Container(
            width: 52,
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              color: picked ? c.accent.withValues(alpha: 0.14) : c.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: picked ? c.accent : c.line),
            ),
            child: Column(children: [
              Text(emoji, style: const TextStyle(fontSize: 18)),
              Text('$count', style: mono(context, size: 12, weight: FontWeight.w700)),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Shares the poll's code with a line that tells friends where to enter it.
Future<void> sharePoll(Json poll) => SharePlus.instance.share(ShareParams(
      text: 'Help me pick from my "${poll['title']}" looks on Vestra! Open Vestra, go to Account, '
          'tap "Vote on a friend\'s picks" and enter code ${poll['code']}.',
    ));

/// Account › "Vote on a friend's picks": enter the code a friend shared.
Future<void> openPollByCode(BuildContext context) async {
  final code = await showDialog<String>(context: context, builder: (_) => const _CodeDialog());
  if (code == null || code.trim().isEmpty || !context.mounted) return;
  final poll = await attempt(context, () => api('poll_view', {'p_code': code}));
  if (poll != null && context.mounted) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => PollScreen(code: asJson(poll)['code'] as String)));
  }
}

class _CodeDialog extends StatefulWidget {
  const _CodeDialog();

  @override
  State<_CodeDialog> createState() => _CodeDialogState();
}

class _CodeDialogState extends State<_CodeDialog> {
  final _field = TextEditingController();

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text("Vote on a friend's picks"),
        content: TextField(
          controller: _field,
          autofocus: true,
          maxLength: 6,
          textCapitalization: TextCapitalization.characters,
          decoration: const InputDecoration(hintText: 'Code from your friend, e.g. K7P2QX'),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, _field.text), child: const Text('Open')),
        ],
      );
}
