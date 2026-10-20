import 'dart:js_interop';

import 'package:csv/csv.dart';
import 'package:flutter/material.dart';
import 'package:vestra_core/vestra_core.dart';
import 'package:web/web.dart' as web;

// Shared by Counts & variances and Store tickets: narrowing every store's rows to all of India, a city, a cluster or
// one store, and downloading a CSV.

const storeScopes = {'india': 'All of India', 'city': 'City', 'cluster': 'Cluster', 'store': 'Store'};

String _key(String scope, Json s) => switch (scope) {
      'city' => '${s['city']}',
      'cluster' => '${s['cluster'] ?? 'No cluster'}',
      _ => '${s['id']}',
    };

/// The choices for the scope, the one picked (falling back to the first), and the stores in it by id.
(Map<String, String>, String?, Map<dynamic, Json>) narrowStores(List<Json> all, String scope, String? picked) {
  final options = {for (final s in all) _key(scope, s): scope == 'store' ? '${s['code']} · ${s['name']}' : _key(scope, s)};
  final pick = scope == 'india' ? 'india' : (options.containsKey(picked) ? picked : options.keys.firstOrNull);
  return (options, pick, {for (final s in all) if (scope == 'india' || _key(scope, s) == pick) s['id']: s});
}

/// The "Show" dropdown and, below All of India, the city, cluster or store dropdown.
List<Widget> scopePickers(String scope, String? pick, Map<String, String> options, void Function(String scope, String? pick) onChanged) => [
      SizedBox(
        width: 190,
        child: DropdownButtonFormField<String>(
          initialValue: scope,
          decoration: const InputDecoration(labelText: 'Show'),
          items: [for (final e in storeScopes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
          onChanged: (v) => onChanged(v ?? 'india', null),
        ),
      ),
      if (scope != 'india')
        SizedBox(
          width: 300,
          child: DropdownButtonFormField<String>(
            key: ValueKey('$scope-$pick'),
            initialValue: pick,
            isExpanded: true,
            decoration: InputDecoration(labelText: storeScopes[scope]),
            items: [for (final e in options.entries) DropdownMenuItem(value: e.key, child: Text(e.value, overflow: TextOverflow.ellipsis))],
            onChanged: (v) => onChanged(scope, v),
          ),
        ),
    ];

void saveCsv(String name, List<List<Object?>> rows) {
  final url = web.URL.createObjectURL(
      web.Blob([Csv().encode(rows).toJS].toJS, web.BlobPropertyBag(type: 'text/csv;charset=utf-8')));
  (web.HTMLAnchorElement()
        ..href = url
        ..download = name)
      .click();
  web.URL.revokeObjectURL(url);
}

String csvMoney(dynamic paise) => paise == null ? '' : ((paise as num) / 100).toStringAsFixed(2);
