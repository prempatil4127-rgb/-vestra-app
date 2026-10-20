import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:vestra_core/vestra_core.dart';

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
  int _try = 0; // a new key restarts the camera

  void _finish(String code) {
    if (_done || code.trim().isEmpty) return;
    _done = true;
    Navigator.pop(context, code.trim());
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: const Text('Point at the code'),
        ),
        body: MobileScanner(
          key: ValueKey(_try),
          onDetect: (capture) => _finish(capture.barcodes.firstOrNull?.rawValue ?? ''),
          // Drawn only while the camera runs, so it never covers the no-camera message.
          overlayBuilder: (context, constraints) => IgnorePointer(
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Container(
                width: 260,
                height: 260,
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.white, width: 3),
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
              const SizedBox(height: 16),
              const Text('Hold the barcode or QR code inside the frame', style: TextStyle(color: Colors.white70)),
            ]),
          ),
          errorBuilder: (context, error) => _NoCamera(
            error: error.errorCode,
            onRetry: () => setState(() => _try++),
            onCode: _finish,
          ),
        ),
      );
}

/// When the camera can't run: why, a field to type the code instead, and a way to try the camera again.
class _NoCamera extends StatefulWidget {
  const _NoCamera({required this.error, required this.onRetry, required this.onCode});
  final MobileScannerErrorCode error;
  final VoidCallback onRetry;
  final void Function(String code) onCode;

  @override
  State<_NoCamera> createState() => _NoCameraState();
}

class _NoCameraState extends State<_NoCamera> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (icon, title, body) = switch (widget.error) {
      MobileScannerErrorCode.permissionDenied => (
          Icons.no_photography_outlined,
          'Camera access is blocked',
          'Allow the camera for this site (the camera or lock icon next to the address), then try again. '
              'Or type the code below.',
        ),
      MobileScannerErrorCode.unsupported => (
          Icons.videocam_off_outlined,
          'No camera here',
          'This device or browser has no camera Vestra can use. Type the code below, or use a handheld scanner.',
        ),
      _ => (
          Icons.videocam_off_outlined,
          'The camera didn\'t start',
          'Another app may be using it. Try again, or type the code below.',
        ),
    };
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Icon(icon, size: 48, color: Colors.white54),
            const SizedBox(height: 16),
            Text(title, textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Text(body, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, height: 1.4)),
            const SizedBox(height: 24),
            TextField(
              controller: _text,
              autofocus: true,
              textInputAction: TextInputAction.done,
              onSubmitted: widget.onCode,
              style: const TextStyle(color: Colors.white, fontSize: 18, fontFamily: 'monospace', letterSpacing: 1),
              cursorColor: Colors.white,
              decoration: InputDecoration(
                hintText: 'Type the code',
                hintStyle: const TextStyle(color: Colors.white38),
                prefixIcon: const Icon(Icons.keyboard_outlined, color: Colors.white54),
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.08),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: const BorderSide(color: Colors.white24),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: const BorderSide(color: Colors.white, width: 1.5),
                ),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: () => widget.onCode(_text.text),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              child: const Text('Use this code'),
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: widget.onRetry,
              style: TextButton.styleFrom(foregroundColor: Colors.white, minimumSize: const Size.fromHeight(44)),
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Try the camera again'),
            ),
          ]),
        ),
      ),
    );
  }
}
