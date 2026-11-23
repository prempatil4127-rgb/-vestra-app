import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'format.dart';
import 'theme.dart';
import 'widgets.dart';

/// Phone number + OTP sign-in, shared by all three apps. When sign-in succeeds the auth stream
/// fires and the app's root moves on by itself.
class PhoneLogin extends StatefulWidget {
  const PhoneLogin({super.key, required this.title, required this.subtitle, this.badge});
  final String title;
  final String subtitle;
  final Widget? badge;

  @override
  State<PhoneLogin> createState() => _PhoneLoginState();
}

class _PhoneLoginState extends State<PhoneLogin> {
  final _phone = TextEditingController();
  final _code = TextEditingController();
  String? _sentTo;
  String? _error;
  int _wait = 0;
  Timer? _timer;

  bool get _local => supabaseUrl.contains('localhost') || supabaseUrl.contains('10.0.2.2');

  @override
  void dispose() {
    _timer?.cancel();
    _phone.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final phone = indianMobile(_phone.text);
    if (phone == null) {
      setState(() => _error = 'Enter a 10-digit mobile number.');
      return;
    }
    setState(() => _error = null);
    await sendOtp(phone);
    _code.clear();
    _timer?.cancel();
    setState(() {
      _sentTo = phone;
      _wait = 30;
    });
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (_wait <= 1) t.cancel();
      if (mounted) setState(() => _wait--);
    });
  }

  Future<void> _verify() async {
    if (_code.text.length != 6) {
      setState(() => _error = 'Enter the 6-digit code.');
      return;
    }
    setState(() => _error = null);
    try {
      await verifyOtp(_sentTo!, _code.text);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final sent = _sentTo != null;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: AutofillGroup(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  ?widget.badge,
                  const SizedBox(height: 20),
                  Text(widget.title, style: context.text.displaySmall),
                  const SizedBox(height: 8),
                  Text(widget.subtitle, style: context.text.bodyLarge?.copyWith(color: c.muted)),
                  const SizedBox(height: 32),
                  if (!sent) ...[
                    Text('Mobile number', style: context.text.titleSmall),
                    const SizedBox(height: 8),
                    TextField(
                      key: const Key('phone'),
                      controller: _phone,
                      autofocus: true,
                      keyboardType: TextInputType.phone,
                      autofillHints: const [AutofillHints.telephoneNumberNational],
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(10)],
                      style: mono(context, size: 18),
                      decoration: InputDecoration(
                        prefixIcon: Padding(
                          padding: const EdgeInsets.only(left: 16, right: 8),
                          child: Text('+91', style: mono(context, size: 18, color: c.muted)),
                        ),
                        prefixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
                        hintText: '98765 43210',
                        errorText: _error,
                      ),
                      onSubmitted: (_) => attempt(context, _send),
                    ),
                    // Local test builds only: live builds never show these logins.
                    if (_local) ...[
                      const SizedBox(height: 8),
                      Text('Test logins, code 123456: 9000000001 admin · 9000000002 store manager · 9000000003 picker · '
                          '9000000004 rider · 9000000006 brand · any other number shops.', style: context.text.bodySmall),
                    ],
                    const SizedBox(height: 16),
                    BusyButton(onPressed: _send, child: const Text('Send code')),
                  ] else ...[
                    Text('Code sent to ${_sentTo!.substring(0, 3)} ${_sentTo!.substring(3, 8)} ${_sentTo!.substring(8)}',
                        style: context.text.titleSmall),
                    const SizedBox(height: 8),
                    TextField(
                      key: const Key('otp'),
                      controller: _code,
                      autofocus: true,
                      keyboardType: TextInputType.number,
                      autofillHints: const [AutofillHints.oneTimeCode],
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                      textAlign: TextAlign.center,
                      style: mono(context, size: 26, weight: FontWeight.w700).copyWith(letterSpacing: 12),
                      decoration: InputDecoration(hintText: '••••••', errorText: _error),
                      onChanged: (v) {
                        if (v.length == 6) _verify();
                      },
                    ),
                    if (_local) ...[
                      const SizedBox(height: 8),
                      Text('Test backend: the code is 123456.', style: context.text.bodySmall),
                    ],
                    const SizedBox(height: 16),
                    BusyButton(onPressed: _verify, child: const Text('Verify and continue')),
                    const SizedBox(height: 8),
                    Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                      TextButton(onPressed: () => setState(() {
                          _sentTo = null;
                          _error = null;
                        }), child: const Text('Change number')),
                      TextButton(
                        onPressed: _wait > 0 ? null : () => attempt(context, _send),
                        child: Text(_wait > 0 ? 'Resend in $_wait s' : 'Resend code'),
                      ),
                    ]),
                  ],
                  const SizedBox(height: 24),
                  Text('By continuing you agree to Vestra\'s terms and privacy policy.',
                      textAlign: TextAlign.center, style: context.text.bodySmall),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
