import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:razorpay_flutter/razorpay_flutter.dart';
import 'package:vestra_core/vestra_core.dart';

import 'state.dart';

/// Takes an online payment for a placed order: what the wallet didn't cover, or for a pay-at-door order the
/// try-at-door fee. Returns true when the customer
/// finished paying (or there was nothing left to pay).
///
/// The app never marks an order paid. Razorpay calls our `razorpay-webhook` Edge Function, which checks
/// the signature and confirms the order; the tracking screen then shows "Order confirmed".
Future<bool> payOnline(BuildContext context, Json order) => _checkout(
      context,
      amount: (order['pay_now'] as num?) ?? (order['total'] as num) - ((order['wallet_used'] as num?) ?? 0),
      description: 'Order ${order['order_no']}',
      body: {'order_id': order['order_id']},
      devPay: () => api('dev_pay', {'p_order': order['order_id']}),
    );

/// Pays for a gift card started with buy_gift_card. The card's code arrives once Razorpay confirms.
Future<bool> payGiftCard(BuildContext context, Json card) => _checkout(
      context,
      amount: card['amount'] as num,
      description: 'Vestra gift card',
      body: {'gift_card_id': card['gift_card_id']},
      devPay: () => api('dev_pay_gift_card', {'p_card': card['gift_card_id']}),
    );

/// Pays for a Vestra Pass started with pass_buy. The Pass turns on once Razorpay confirms.
Future<bool> payPass(BuildContext context, Json purchase) => _checkout(
      context,
      amount: purchase['amount'] as num,
      description: 'Vestra Pass',
      body: {'pass_purchase_id': purchase['pass_purchase_id']},
      devPay: () => api('dev_pay_pass', {'p_purchase': purchase['pass_purchase_id']}),
    );

Future<bool> _checkout(BuildContext context,
    {required num amount, required String description, required Json body, required Future<Object?> Function() devPay}) async {
  if (amount <= 0) return true;
  if (app.isDev) {
    final ok = await confirm(context, 'Test payment',
        'This is the test backend, so no money moves. Pay ${rupees(amount)} with a pretend UPI payment?',
        yes: 'Pay', no: 'Cancel');
    if (!ok) return false;
    await devPay();
    return true;
  }
  if (kIsWeb) {
    if (context.mounted) showNote(context, 'Online payment works in the Vestra Android and iOS apps.');
    return false;
  }

  final Object? data;
  try {
    data = (await Supabase.instance.client.functions.invoke('razorpay-order', body: body)).data;
  } on FunctionException catch (e) {
    // The function answers {message} (e.g. "This Pass offer has changed or timed out. Tap Buy again."): show it as is.
    final d = e.details;
    if (d is Map && d['message'] is String) throw ApiException('PAYMENT', d['message'] as String);
    rethrow;
  }
  final r = asJson(data);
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
    'name': 'Vestra',
    'description': description,
    'prefill': {'contact': app.me?['phone']},
    'theme': {'color': '#D6246E'},
  });
  final paid = await done.future;
  razorpay.clear();
  return paid;
}
