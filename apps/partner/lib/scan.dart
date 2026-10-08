import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:vetsra_core/vetsra_core.dart';

/// Barcode input. Handheld scanners type the code and press Enter, so a focused text field is all they
/// need; the camera button covers phones.
class ScanField extends StatefulWidget {
  const ScanField({super.key, required this.onScan, this.hint = 'Scan or type a code'});
  final void Function(String code) onScan;
  final String hint;

  @override
  State<ScanField> createState() => _ScanFieldState();
}

class _ScanFieldState extends State<ScanField> {
  final _text = TextEditingController();
  final _focus = FocusNode();

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit(String value) {
    final code = value.trim();
    _text.clear();
    _focus.requestFocus();
    if (code.isNotEmpty) widget.onScan(code);
  }

  @override
  Widget build(BuildContext context) => TextField(
        key: const Key('scan'),
        controller: _text,
        focusNode: _focus,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: _submit,
        style: mono(context, size: 16),
        decoration: InputDecoration(
          hintText: widget.hint,
          prefixIcon: const Icon(Icons.qr_code_scanner_rounded),
          suffixIcon: IconButton(
            tooltip: 'Scan with camera',
            icon: const Icon(Icons.photo_camera_outlined),
            onPressed: () async {
              final code = await scanWithCamera(context);
              if (code != null) _submit(code);
            },
          ),
        ),
      );
}

Future<String?> scanWithCamera(BuildContext context) =>
    Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const _CameraScan(), fullscreenDialog: true));

class _CameraScan extends StatefulWidget {
  const _CameraScan();

  @override
  State<_CameraScan> createState() => _CameraScanState();
}

class _CameraScanState extends State<_CameraScan> {
  bool _done = false;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: const Text('Point at the code'),
        ),
        body: Stack(fit: StackFit.expand, children: [
          MobileScanner(
            onDetect: (capture) {
              final code = capture.barcodes.firstOrNull?.rawValue;
              if (_done || code == null || code.isEmpty) return;
              _done = true;
              Navigator.pop(context, code);
            },
            errorBuilder: (context, error) => MessagePanel(
              icon: Icons.no_photography_outlined,
              title: 'Camera unavailable',
              body: 'Allow camera access, or go back and type the code.',
            ),
          ),
          IgnorePointer(
            child: Center(
              child: Container(
                width: 260,
                height: 260,
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.white, width: 3),
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
            ),
          ),
        ]),
      );
}
