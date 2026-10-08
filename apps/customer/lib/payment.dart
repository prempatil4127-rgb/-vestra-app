import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:razorpay_flutter/razorpay_flutter.dart';
import 'package:vetsra_core/vetsra_core.dart';

import 'state.dart';

/// Takes an online payment for a placed order. Returns true when the customer finished paying.
///
/// The app never marks an order paid. Razorpay calls our `razorpay-webhook` Edge Function, which checks
/// the signature and confirms the order; the tracking screen then shows "Order confirmed".
Future<bool> payOnline(BuildContext context, Json order) async {
  if (app.isDev) {
    final ok = await confirm(context, 'Test payment',
        'This is the test backend, so no money moves. Pay ${rupees(order['total'] as num)} with a pretend UPI payment?',
        yes: 'Pay', no: 'Cancel');
    if (!ok) return false;
    await api('dev_pay', {'p_order': order['order_id']});
    return true;
  }
  if (kIsWeb) {
    if (context.mounted) showNote(context, 'Online payment works in the Vetsra Android and iOS apps.');
    return false;
  }

  final response = await Supabase.instance.client.functions
      .invoke('razorpay-order', body: {'order_id': order['order_id']});
  final r = asJson(response.data);
  final done = Completer<bool>();
  final razorpay = Razorpay()
    ..on(Razorpay.EVENT_PAYMENT_SUCCESS, (PaymentSuccessResponse _) => done.complete(true))
    ..on(Razorpay.EVENT_PAYMENT_ERROR, (PaymentFailureResponse e) {
      if (context.mounted && e.code != Razorpay.PAYMENT_CANCELLED) {
        showNote(context, e.message ?? 'The payment didn\'t go through. No money was taken.');
      }
      done.complete(false);
    })
    ..on(Razorpay.EVENT_EXTERNAL_WALLET, (ExternalWalletResponse _) => done.complete(false));
  razorpay.open({
    'key': r['key_id'],
    'amount': r['amount'],
    'currency': 'INR',
    'order_id': r['razorpay_order_id'],
    'name': 'Vetsra',
    'description': 'Order ${order['order_no']}',
    'prefill': {'contact': app.me?['phone']},
    'theme': {'color': '#D6246E'},
  });
  final paid = await done.future;
  razorpay.clear();
  return paid;
}
