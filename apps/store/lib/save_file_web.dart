import 'dart:js_interop';

import 'package:web/web.dart' as web;

Future<bool> saveTextFile(String name, String text, String type) async {
  final url = web.URL.createObjectURL(web.Blob([text.toJS].toJS, web.BlobPropertyBag(type: '$type;charset=utf-8')));
  (web.HTMLAnchorElement()
        ..href = url
        ..download = name)
      .click();
  web.URL.revokeObjectURL(url);
  return true;
}
