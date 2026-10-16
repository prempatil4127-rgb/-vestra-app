import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

/// What a new rider sees until Vestra approves them: their vehicle number and five document photos.
class KycScreen extends StatelessWidget {
  const KycScreen({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
        load: () async => asJson(await api('rider_kyc')),
        builder: (context, k, reload) {
          final c = context.colors;
          final docs = asJson(k['documents']);
          final required = [for (final t in k['required'] as List) t as String];
          final done = required.where((t) => docs[t] != null && docs[t]['status'] != 'rejected').length;
          final rejected = k['kyc_status'] == 'rejected';
          final (title, body, color) = rejected
              ? ('Some documents need fixing', 'See the notes below and upload those again.', c.danger)
              : done < required.length
                  ? ('Finish your documents to start riding', '$done of ${required.length} done.', c.accent)
                  : ('Documents sent', 'We check them within a day and send you a notification.', c.ok);
          return RefreshIndicator(
            onRefresh: reload,
            child: ListView(padding: const EdgeInsets.all(16), children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(18)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: context.text.titleLarge),
                  const SizedBox(height: 4),
                  Text(body, style: context.text.bodyMedium),
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(value: done / required.length, minHeight: 6, color: color),
                  ),
                ]),
              ),
              const SizedBox(height: 16),
              _Vehicle(number: k['vehicle_no'] as String?, onSaved: reload),
              const SizedBox(height: 8),
              for (final t in required) _DocTile(type: t, doc: docs[t] == null ? null : asJson(docs[t]), onSaved: reload),
              const SizedBox(height: 12),
              Row(children: [
                Icon(Icons.lock_outline_rounded, size: 16, color: c.muted),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('Your documents are stored privately. Only the Vestra team can see them.',
                      style: context.text.bodySmall),
                ),
              ]),
            ]),
          );
        },
      );
}

class _Vehicle extends StatefulWidget {
  const _Vehicle({required this.number, required this.onSaved});
  final String? number;
  final Future<void> Function() onSaved;

  @override
  State<_Vehicle> createState() => _VehicleState();
}

class _VehicleState extends State<_Vehicle> {
  late final _text = TextEditingController(text: widget.number);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
          child: TextField(
            controller: _text,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(labelText: 'Bike number', hintText: 'MH12AB1234'),
          ),
        ),
        const SizedBox(width: 10),
        SizedBox(
          width: 96,
          child: BusyButton(
            outlined: true,
            onPressed: () async {
              final k = asJson(await api('rider_set_vehicle', {'p_vehicle_no': _text.text}));
              _text.text = k['vehicle_no'] as String;
              await widget.onSaved();
              if (context.mounted) showNote(context, 'Bike number saved.');
            },
            child: const Text('Save'),
          ),
        ),
      ]);
}

class _DocTile extends StatefulWidget {
  const _DocTile({required this.type, required this.doc, required this.onSaved});
  final String type;
  final Json? doc;
  final Future<void> Function() onSaved;

  @override
  State<_DocTile> createState() => _DocTileState();
}

class _DocTileState extends State<_DocTile> {
  bool _busy = false;

  Future<void> _upload() async {
    setState(() => _busy = true);
    try {
      final path = await pickPrivatePhoto(context, 'kyc', selfie: widget.type == 'selfie');
      if (path == null) return;
      await api('rider_save_kyc_doc', {'p_type': widget.type, 'p_path': path});
      await widget.onSaved();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (label, hint, icon) = kycDocs[widget.type]!;
    final doc = widget.doc;
    final status = doc?['status'] as String?;
    final (pill, pillColor) = switch (status) {
      'approved' => ('Approved', c.ok),
      'rejected' => ('Fix needed', c.danger),
      'pending' => ('Sent', c.warn),
      _ => ('To do', c.muted),
    };
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: status == 'rejected' ? c.danger : c.line),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: SizedBox.square(
            dimension: 64,
            child: doc == null
                ? ColoredBox(color: c.tint, child: Icon(icon, color: c.accent))
                : InkWell(
                    onTap: () => showPhoto(
                        context, PrivateImage(bucket: 'kyc', path: doc['file_path'] as String, fit: BoxFit.contain)),
                    child: PrivateImage(bucket: 'kyc', path: doc['file_path'] as String),
                  ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(label, style: context.text.titleSmall)),
              StatusPill(pill, color: pillColor),
            ]),
            const SizedBox(height: 2),
            Text(
              status == 'rejected' ? 'Vestra: ${doc!['note']}' : hint,
              style: context.text.bodySmall?.copyWith(color: status == 'rejected' ? c.danger : null),
            ),
            if (status != 'approved')
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  style: TextButton.styleFrom(padding: EdgeInsets.zero),
                  icon: _busy
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : Icon(doc == null ? Icons.upload_rounded : Icons.refresh_rounded, size: 18),
                  label: Text(doc == null ? 'Upload' : 'Upload again'),
                  onPressed: _busy ? null : () => attempt(context, _upload),
                ),
              ),
          ]),
        ),
      ]),
    );
  }
}
