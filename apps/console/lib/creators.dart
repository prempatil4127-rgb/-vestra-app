import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

/// Influencer applications from the customer app. Approve to let them post looks; reject with a reason they see.
/// Rejecting an approved creator later hides their posts.
class CreatorsPage extends StatelessWidget {
  const CreatorsPage({super.key});

  static const _followers = {'under_10k': 'Under 10K', '10k_100k': '10K to 100K', 'over_100k': 'Over 100K'};

  @override
  Widget build(BuildContext context) => Live<List<Json>>(
    load: () async => asList(await api('ops_creators')),
    builder: (context, creators, reload) {
      Future<void> review(Json c, bool approve) async {
        String? note;
        if (!approve) {
          final ctl = TextEditingController();
          note = await showDialog<String>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text('Reject @${c['handle']}'),
              content: TextField(
                controller: ctl,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Why? They see this.'),
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                FilledButton(onPressed: () => Navigator.pop(context, ctl.text.trim()), child: const Text('Reject')),
              ],
            ),
          );
          ctl.dispose();
          if (note == null) return;
        }
        if (!context.mounted) return;
        await attempt(context, () => api('ops_review_creator', {'p_user': c['user_id'], 'p_approve': approve, 'p_note': note}));
        await reload();
      }

      return PageFrame(
        title: 'Influencers',
        subtitle: 'Shoppers who applied to post looks. Check their Instagram before you approve.',
        children: [
          TableCard(
            empty: 'No applications yet. They come from the You tab in the customer app.',
            columns: const ['Name', 'Instagram', 'Followers', 'Posts about', 'City', 'Posts', 'Status', ''],
            rows: [
              for (final c in creators)
                DataRow(
                  cells: [
                    DataCell(Text(c['name'] as String? ?? c['phone'] as String? ?? '')),
                    DataCell(Text('@${c['handle']}')),
                    DataCell(Text(_followers[c['followers']] ?? '')),
                    DataCell(Text((c['niches'] as List).map((n) => humanize(n as String)).join(', '))),
                    DataCell(Text(c['city'] as String? ?? '')),
                    DataCell(Text('${c['posts']}')),
                    DataCell(StatusPill(humanize(c['status'] as String), color: switch (c['status']) {
                      'approved' => context.colors.ok,
                      'rejected' => context.colors.danger,
                      _ => context.colors.warn,
                    })),
                    DataCell(Row(mainAxisSize: MainAxisSize.min, children: [
                      if (c['status'] != 'approved') TextButton(onPressed: () => review(c, true), child: const Text('Approve')),
                      if (c['status'] != 'rejected') TextButton(onPressed: () => review(c, false), child: const Text('Reject')),
                    ])),
                  ],
                ),
            ],
          ),
        ],
      );
    },
  );
}
