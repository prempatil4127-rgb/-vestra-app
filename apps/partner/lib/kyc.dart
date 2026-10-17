import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vestra_core/vestra_core.dart';

/// The rider's Profile: what a new rider fills in until Vestra approves them (bike number, document photos and bio
/// data), and what an approved rider opens from the Profile button to see it all.
class KycScreen extends StatelessWidget {
  const KycScreen({super.key});

  @override
  Widget build(BuildContext context) => Live<Json>(
        load: () async => asJson(await api('rider_kyc')),
        builder: (context, k, reload) {
          final c = context.colors;
          final docs = asJson(k['documents']);
          final bio = asJson(k['bio'] ?? {});
          final required = [for (final t in k['required'] as List) t as String];
          final steps = required.length + 1; // every document, and the bio data
          final done = required.where((t) => docs[t] != null && docs[t]['status'] != 'rejected').length +
              (bio['done'] == true ? 1 : 0);
          final selfie = docs['selfie'] == null ? null : asJson(docs['selfie']);
          final (title, body, color) = switch (k['kyc_status']) {
            'approved' => ('You\'re approved', 'Your documents and details on file with Vestra.', c.ok),
            'rejected' => ('Some documents need fixing', 'See the notes below and upload those again.', c.danger),
            _ when done < steps => ('Finish your profile to start riding', '$done of $steps done.', c.accent),
            _ => ('Profile sent', 'We check it within a day and send you a notification.', c.ok),
          };
          return RefreshIndicator(
            onRefresh: reload,
            child: ListView(padding: const EdgeInsets.all(16), children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(18)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    ClipOval(
                      child: SizedBox.square(
                        dimension: 56,
                        child: selfie == null
                            ? ColoredBox(color: c.tint, child: Icon(Icons.person_rounded, color: c.accent, size: 30))
                            : PrivateImage(bucket: 'kyc', path: selfie['file_path'] as String),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(k['name'] as String? ?? 'Rider', style: context.text.titleMedium),
                        Text('+${k['phone'] ?? ''}${k['vehicle_no'] == null ? '' : ' · ${k['vehicle_no']}'}',
                            style: context.text.bodySmall),
                      ]),
                    ),
                  ]),
                  const SizedBox(height: 14),
                  Text(title, style: context.text.titleLarge),
                  const SizedBox(height: 4),
                  Text(body, style: context.text.bodyMedium),
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(value: done / steps, minHeight: 6, color: color),
                  ),
                ]),
              ),
              const SizedBox(height: 16),
              _Vehicle(number: k['vehicle_no'] as String?, onSaved: reload),
              const SizedBox(height: 8),
              for (final t in required) _DocTile(type: t, doc: docs[t] == null ? null : asJson(docs[t]), onSaved: reload),
              const SizedBox(height: 20),
              const SectionLabel('About you'),
              const SizedBox(height: 8),
              _Bio(bio: bio, onSaved: reload),
              const SizedBox(height: 12),
              Row(children: [
                Icon(Icons.lock_outline_rounded, size: 16, color: c.muted),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('Your documents and details are stored privately. Only the Vestra team can see them.',
                      style: context.text.bodySmall),
                ),
              ]),
            ]),
          );
        },
      );
}

/// Opened from the Profile button once the rider is approved.
class ProfileScreen extends StatelessWidget {
  const ProfileScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Profile'), actions: [
          IconButton(
            tooltip: 'Sign out',
            icon: const Icon(Icons.logout_rounded),
            onPressed: () async {
              if (!await confirm(context, 'Sign out?', 'You can sign back in with your mobile number.', yes: 'Sign out', no: 'Stay')) {
                return;
              }
              if (context.mounted) Navigator.of(context).popUntil((r) => r.isFirst);
              await signOut();
            },
          ),
        ]),
        body: const KycScreen(),
      );
}

/// Date of birth, home address, emergency contact and blood group, saved together.
class _Bio extends StatefulWidget {
  const _Bio({required this.bio, required this.onSaved});
  final Json bio;
  final Future<void> Function() onSaved;

  @override
  State<_Bio> createState() => _BioState();
}

class _BioState extends State<_Bio> {
  late DateTime? _dob = DateTime.tryParse('${widget.bio['date_of_birth']}');
  late final _address = TextEditingController(text: widget.bio['address'] as String?);
  late final _name = TextEditingController(text: widget.bio['emergency_name'] as String?);
  late final _phone = TextEditingController(text: widget.bio['emergency_phone'] as String?);
  late String? _blood = widget.bio['blood_group'] as String?;

  @override
  void dispose() {
    _address.dispose();
    _name.dispose();
    _phone.dispose();
    super.dispose();
  }

  String _ymd(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: c.line)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52), alignment: Alignment.centerLeft),
          icon: const Icon(Icons.cake_outlined),
          label: Text(_dob == null ? 'Date of birth' : 'Born ${_dob!.day}/${_dob!.month}/${_dob!.year}'),
          onPressed: () async {
            final now = DateTime.now();
            final picked = await showDatePicker(
              context: context,
              initialDate: _dob ?? DateTime(now.year - 25),
              firstDate: DateTime(now.year - 70),
              lastDate: DateTime(now.year - 18, now.month, now.day),
              helpText: 'Your date of birth',
            );
            if (picked != null) setState(() => _dob = picked);
          },
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _address,
          minLines: 2,
          maxLines: 4,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Home address', hintText: 'Flat, building, area, city, PIN'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _name,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(labelText: 'Emergency contact name', hintText: 'A family member or friend'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _phone,
          keyboardType: TextInputType.phone,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(10)],
          decoration: const InputDecoration(labelText: 'Their mobile number', prefixText: '+91 '),
        ),
        const SizedBox(height: 14),
        Text('Blood group', style: context.text.titleSmall),
        const SizedBox(height: 6),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final g in bloodGroups)
            ChoiceChip(label: Text(g), selected: _blood == g, onSelected: (_) => setState(() => _blood = g)),
        ]),
        const SizedBox(height: 16),
        BusyButton(
          onPressed: () async {
            await api('rider_save_bio', {
              'p': {
                'date_of_birth': _dob == null ? null : _ymd(_dob!),
                'address': _address.text,
                'emergency_name': _name.text,
                'emergency_phone': _phone.text,
                'blood_group': _blood,
              },
            });
            await widget.onSaved();
            if (context.mounted) showNote(context, 'Details saved.');
          },
          child: const Text('Save details'),
        ),
      ]),
    );
  }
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
