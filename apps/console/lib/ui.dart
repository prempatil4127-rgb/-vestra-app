import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';

/// Rupee amount typed by a person ("1299" or "1,299.50") to paise. Null if it isn't a number.
int? paiseFrom(String text) {
  final v = double.tryParse(text.replaceAll(',', '').replaceAll('₹', '').trim());
  return v == null ? null : (v * 100).round();
}

/// Picks a JPG, PNG or WebP (up to 5 MB) and uploads it into [folder]. Returns its storage path, or null
/// if the person cancels.
Future<String?> pickAndUploadImage(String folder) async {
  final file = (await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['jpg', 'jpeg', 'png', 'webp'])).firstOrNull;
  if (file == null) return null;
  final bytes = await file.readAsBytes();
  if (bytes.length > 5 * 1024 * 1024) throw ApiException('TOO_BIG', 'That photo is over 5 MB. Use a smaller one.');
  return uploadImage(folder, bytes, file.name.split('.').last);
}

/// A picture setting in a form: preview, upload, paste a link, or clear.
class ImageField extends StatefulWidget {
  const ImageField({super.key, required this.value, required this.onChanged, this.folder = 'vestra', this.hint});
  final String? value;
  final ValueChanged<String?> onChanged;
  final String folder;
  final String? hint;

  @override
  State<ImageField> createState() => _ImageFieldState();
}

class _ImageFieldState extends State<ImageField> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final v = widget.value;
    return Row(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Container(
            width: 88,
            height: 66,
            color: c.tint,
            child: _busy
                ? const Loader()
                : v == null
                    ? Icon(Icons.image_outlined, color: c.muted)
                    : Image.network(imageUrl(v), fit: BoxFit.cover, errorBuilder: (_, _, _) => Icon(Icons.broken_image_outlined, color: c.muted)),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Wrap(
            spacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton.icon(
                icon: const Icon(Icons.upload_rounded),
                label: const Text('Upload'),
                onPressed: _busy
                    ? null
                    : () async {
                        setState(() => _busy = true);
                        final path = await attempt(context, () => pickAndUploadImage(widget.folder));
                        if (mounted) setState(() => _busy = false);
                        if (path != null) widget.onChanged(path);
                      },
              ),
              TextButton.icon(
                icon: const Icon(Icons.link_rounded),
                label: const Text('Link'),
                onPressed: () async {
                  final link = await askText(context, 'Picture link', hint: 'https://…', initial: v ?? '');
                  if (link == null) return;
                  if (link.trim().isNotEmpty && !link.trim().startsWith('https://')) {
                    if (context.mounted) showNote(context, 'Links start with https://');
                    return;
                  }
                  widget.onChanged(link.trim().isEmpty ? null : link.trim());
                },
              ),
              if (v != null) TextButton(onPressed: () => widget.onChanged(null), child: const Text('Clear')),
              if (widget.hint != null) Text(widget.hint!, style: context.text.bodySmall),
            ],
          ),
        ),
      ],
    );
  }
}
