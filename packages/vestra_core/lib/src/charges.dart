import 'package:flutter/material.dart';

import 'api.dart';
import 'format.dart';
import 'shell.dart';
import 'theme.dart';
import 'variance_view.dart';
import 'widgets.dart';

/// Damage cases against the signed-in picker or rider (from `my_charges`): under review (they can reply once),
/// deducted, not genuine or waived, each with its VAR ID and photos. [onChanged] runs after a reply.
class ChargesList extends StatelessWidget {
  const ChargesList({super.key, required this.charges, required this.onChanged});
  final List<Json> charges;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Future<void> reply(Json ch) async {
      final why = (await askText(context, 'Your side of ${ch['code']}', hint: 'Vestra reads this before deciding', multiline: true))?.trim();
      if (why == null || why.isEmpty || !context.mounted) return;
      await attempt(context, () => api('my_case_reply', {'p_case': ch['id'], 'p_note': why}));
      await onChanged();
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (charges.isNotEmpty && charges.first['staff_code'] != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text('Your code: ${charges.first['staff_code']}', style: mono(context, weight: FontWeight.w700)),
        ),
      if (charges.isEmpty) Text('No damage cases.', style: context.text.bodySmall),
      for (final ch in charges)
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(
              width: 40,
              height: 50,
              child: ProductSwatch(hex: asJson(ch['item'] ?? {})['colour_hex'] as String?, image: asJson(ch['item'] ?? {})['image'] as String?, radius: 6),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text('${ch['code']}', style: mono(context, weight: FontWeight.w800)),
                  StatusPill(caseStatusLabel(ch['status'] as String?), color: caseStatusColor(context, ch['status'] as String?)),
                ]),
                if (ch['item'] != null)
                  Text('${asJson(ch['item'])['title']} · ${asJson(ch['item'])['size']} · ${asJson(ch['item'])['pieces']} pc · '
                      '${ch['store']} · ${dayAndTime(ch['at'])}', style: context.text.bodySmall),
                if (ch['details'] != null) Text('${ch['details']}', style: context.text.bodyMedium),
                if ((ch['photos'] as List? ?? const []).isNotEmpty) ...[
                  const SizedBox(height: 6),
                  DamagePhotos(paths: [...?(ch['photos'] as List?)?.cast<String>()], size: 52),
                ],
                if (ch['reply_note'] != null) Text('Your side: ${ch['reply_note']}', style: context.text.bodySmall),
                if (ch['decision_note'] != null) Text('Vestra: ${ch['decision_note']}', style: context.text.bodySmall),
                if (ch['can_reply'] == true)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(onPressed: () => reply(ch), child: const Text('Reply with your side')),
                  ),
              ]),
            ),
            Text('${ch['status'] == 'charged' ? '−' : ''}${rupees(ch['amount'] as num)}',
                style: mono(context, weight: FontWeight.w800, color: caseStatusColor(context, ch['status'] as String?))),
          ]),
        ),
    ]);
  }
}
