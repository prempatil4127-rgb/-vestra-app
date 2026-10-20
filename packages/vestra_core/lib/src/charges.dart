import 'package:flutter/material.dart';

import 'api.dart';
import 'format.dart';
import 'shell.dart';
import 'theme.dart';
import 'widgets.dart';

/// Damage charges for the signed-in picker or rider (from `my_charges`), each with its VAR ID and a one-time
/// Dispute. [onChanged] runs after a dispute so the screen can reload.
class ChargesList extends StatelessWidget {
  const ChargesList({super.key, required this.charges, required this.onChanged});
  final List<Json> charges;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Future<void> dispute(Json ch) async {
      final why = (await askText(context, 'Why is ${ch['code']} wrong?', hint: 'Vestra\'s team reads this and decides', multiline: true))?.trim();
      if (why == null || why.isEmpty || !context.mounted) return;
      await attempt(context, () => api('my_charge_dispute', {'p_charge': ch['id'], 'p_note': why}));
      await onChanged();
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (charges.isEmpty) Text('No damage charges.', style: context.text.bodySmall),
      for (final ch in charges)
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(14)),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(
              width: 40,
              height: 50,
              child: ProductSwatch(hex: asJson(ch['item'])['colour_hex'] as String?, image: asJson(ch['item'])['image'] as String?, radius: 6),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text('${ch['code']}', style: mono(context, weight: FontWeight.w800)),
                  StatusPill(switch (ch['status']) {
                    'charged' => 'Charged',
                    'disputed' => 'Disputed, waiting',
                    'waived' => 'Waived',
                    _ => 'Kept after dispute',
                  }, color: switch (ch['status']) { 'waived' => c.ok, 'disputed' => c.warn, _ => c.danger }),
                ]),
                Text('${asJson(ch['item'])['title']} · ${asJson(ch['item'])['size']} · ${asJson(ch['item'])['pieces']} pc · '
                    '${ch['store']} · ${dayAndTime(ch['at'])}', style: context.text.bodySmall),
                if (ch['note'] != null) Text('${ch['note']}', style: context.text.bodySmall),
                if (ch['dispute_note'] != null) Text('Your dispute: ${ch['dispute_note']}', style: context.text.bodySmall),
                if (ch['can_dispute'] == true)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(onPressed: () => dispute(ch), child: const Text('Dispute')),
                  ),
              ]),
            ),
            Text('−${rupees(ch['amount'] as num)}',
                style: mono(context, weight: FontWeight.w800, color: ch['status'] == 'waived' ? c.muted : c.danger)),
          ]),
        ),
    ]);
  }
}
