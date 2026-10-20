import 'dart:typed_data';

import 'package:excel/excel.dart' as xl;
import 'package:file_picker/file_picker.dart';
import 'package:vestra_core/vestra_core.dart';

// A store's planogram as an Excel workbook, and reading one back. The editable sheets are Racks, Series and
// Placements; Bins and Categories are for looking things up. "How to use" explains it all on the first tab.

const _editable = ['Racks', 'Series', 'Placements'];
const _numbers = {'number', 'columns', 'levels', 'positions', 'capacity', 'col_from', 'col_to'};

final _head = xl.CellStyle(
  bold: true,
  fontColorHex: xl.ExcelColor.white,
  backgroundColorHex: xl.ExcelColor.fromHexString('#B4235A'),
  verticalAlign: xl.VerticalAlign.Center,
  bottomBorder: xl.Border(borderStyle: xl.BorderStyle.Thin, borderColorHex: xl.ExcelColor.fromHexString('#7A1238')),
);
final _readOnly = xl.CellStyle(fontColorHex: xl.ExcelColor.fromHexString('#6B6B6B'), italic: true);
final _title = xl.CellStyle(bold: true, fontSize: 16, fontColorHex: xl.ExcelColor.fromHexString('#B4235A'));
final _bold = xl.CellStyle(bold: true);

xl.CellValue _v(Object? v) => switch (v) {
      null => xl.TextCellValue(''),
      int n => xl.IntCellValue(n),
      double n => n == n.roundToDouble() ? xl.IntCellValue(n.toInt()) : xl.DoubleCellValue(n),
      _ => xl.TextCellValue('$v'),
    };

/// A sheet with a styled header row, set widths and the rows. Columns listed in [info] are greyed: shown for reading,
/// ignored on upload.
void _sheet(xl.Excel book, String name, List<(String, double)> columns, List<List<Object?>> rows, {Set<int> info = const {}}) {
  final s = book[name];
  for (final (i, (title, width)) in columns.indexed) {
    s.setColumnWidth(i, width);
    s.cell(xl.CellIndex.indexByColumnRow(columnIndex: i, rowIndex: 0))
      ..value = xl.TextCellValue(title)
      ..cellStyle = _head;
  }
  for (final (r, row) in rows.indexed) {
    for (final (i, v) in row.indexed) {
      final c = s.cell(xl.CellIndex.indexByColumnRow(columnIndex: i, rowIndex: r + 1))..value = _v(v);
      if (info.contains(i)) c.cellStyle = _readOnly;
    }
  }
}

String planogramFileName(String storeCode) =>
    'vestra-planogram-$storeCode-${DateTime.now().toIso8601String().substring(0, 10)}.xlsx';

/// The workbook for [plan] (from ops_planogram), as .xlsx bytes.
Uint8List planogramWorkbook(Json plan, String storeCode) {
  final book = xl.Excel.createExcel();
  final racks = [for (final r in asList(plan['racks'])) asJson(r)];
  final categories = [for (final c in asList(plan['categories'])) asJson(c)];
  final catalogs = [for (final c in asList(plan['catalogs'])) asJson(c)];
  final slug = {for (final c in [...categories, ...catalogs]) c['id']: c['slug']};
  final today = DateTime.now().toIso8601String().substring(0, 10);

  final help = book['How to use'];
  help.setColumnWidth(0, 110);
  final lines = <(String, xl.CellStyle?)>[
    ('Vestra planogram · $storeCode · exported $today', _title),
    ('', null),
    ('Change the sheets Racks, Series and Placements, save, and upload this file on Console → Planogram.', _bold),
    ('You see what will change before anything is saved. Nothing is saved while any row has a problem.', null),
    ('', null),
    ('Racks', _bold),
    ('One row per rack. Add a row to add a rack: Series is one letter, Number 1–99. Bins are named VS-<series><number>-<column>-<level><bin>,', null),
    ('for example VS-A1-01-1A, 1B, 1C, 1D, then VS-A1-02-1A. An existing rack can only change Pieces per bin here; to reshape or remove one, use the console.', null),
    ('', null),
    ('Series', _bold),
    ('Which series letter each catalog goes in at this store. Leave Series empty to use the default (clothing A, beauty B, footwear S, jewellery J, home H, accessories C).', null),
    ('', null),
    ('Placements', _bold),
    ('One row per category on a range of a rack\'s columns. Category code comes from the Categories sheet. One category per column; the category must be', null),
    ('in the rack\'s series. This sheet replaces every placement at the store: delete a row to take that category off, and leave the sheet empty to clear them all.', null),
    ('A category with no row uses the free columns of its series automatically.', null),
    ('', null),
    ('Grey columns are for reading only and are ignored on upload. Bins and Categories are reference sheets.', null),
  ];
  for (final (i, (text, style)) in lines.indexed) {
    final c = help.cell(xl.CellIndex.indexByColumnRow(columnIndex: 0, rowIndex: i))..value = xl.TextCellValue(text);
    if (style != null) c.cellStyle = style;
  }

  _sheet(book, 'Racks', [('Rack', 12), ('Series', 9), ('Number', 9), ('Columns', 10), ('Levels', 9), ('Bins per row', 13), ('Pieces per bin', 15), ('Bins', 8), ('Bins in use', 12)], [
    for (final r in racks)
      [r['code'], r['series'], r['number'], r['columns'], r['levels'], r['positions'], r['bin_capacity'],
       asList(r['bins']).length, asList(r['bins']).where((b) => (b['qty'] as num) > 0).length],
  ], info: {0, 7, 8});

  _sheet(book, 'Series', [('Catalog', 18), ('Catalog code', 16), ('Series', 9), ('Set for this store', 18)], [
    for (final k in catalogs) [k['name'], k['slug'], k['custom'] == true ? k['series'] : '', k['custom'] == true ? 'yes' : 'default ${k['series']}'],
  ], info: {0, 3});

  _sheet(book, 'Placements', [('Rack', 10), ('From column', 13), ('To column', 12), ('Category code', 28), ('Category', 26), ('Bins', 34), ('Placed by', 11)], [
    for (final r in racks)
      for (final s in asList(r['slots']))
        [r['code'], s['col_from'], s['col_to'], slug[s['category_id']], s['category'],
         '${r['code']}-${'${s['col_from']}'.padLeft(2, '0')}-1A … ${r['code']}-${'${s['col_to']}'.padLeft(2, '0')}-${r['levels']}${String.fromCharCode(64 + (r['positions'] as num).toInt())}',
         s['source'] == 'auto' ? 'auto-plan' : 'central'],
  ], info: {4, 5, 6});

  _sheet(book, 'Bins', [('Bin', 15), ('Rack', 9), ('Column', 9), ('Category', 24), ('Item', 44), ('Pieces', 9), ('Holds', 8), ('Free', 8)], [
    for (final r in racks)
      for (final b in asList(r['bins']))
        (() {
          final slot = asList(r['slots']).where((s) => (s['col_from'] as num) <= (b['col'] as num) && (b['col'] as num) <= (s['col_to'] as num)).firstOrNull;
          return [b['code'], r['code'], b['col'], slot?['category'] ?? 'free', b['item'] ?? '', b['qty'], b['capacity'],
                  (b['capacity'] as num) - (b['qty'] as num)];
        })(),
  ]);

  _sheet(book, 'Categories', [('Category code', 30), ('Category', 26), ('Under', 20), ('Catalog', 14), ('Series', 9), ('Live products', 14)], [
    for (final k in catalogs) [k['slug'], 'All of ${k['name']}', '', k['name'], k['series'], ''],
    for (final c in categories) [c['slug'], c['name'], c['parent'] ?? '', c['catalog'], c['series'], c['products']],
  ]);

  book.delete('Sheet1');
  book.setDefaultSheet('How to use');
  return Uint8List.fromList(book.encode()!);
}

/// Asks for a planogram workbook and reads it. Null when nothing was picked.
Future<(String, Json)?> readPlanogramFile() async {
  final file = (await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['xlsx'])).firstOrNull;
  if (file == null) return null;
  return (file.name, parsePlanogram(await file.readAsBytes()));
}

/// Reads a planogram workbook's three editable sheets into the shape ops_planogram_import takes, each row with its
/// Excel row number.
Json parsePlanogram(List<int> bytes) {
  final xl.Excel book;
  try {
    book = xl.Excel.decodeBytes(bytes);
  } catch (_) {
    throw ApiException('BAD_FILE', 'This isn\'t an Excel file (.xlsx). Export one from this page and edit that.');
  }
  String norm(Object? v) => '${v ?? ''}'.trim().toLowerCase();
  List<Json> read(String name, Map<String, String> columns) {
    final sheet = book.tables.entries.where((e) => norm(e.key) == norm(name)).firstOrNull?.value;
    if (sheet == null) throw ApiException('MISSING_SHEET', 'The file has no "$name" sheet. Export one from this page and edit that.');
    final rows = sheet.rows;
    if (rows.isEmpty) return [];
    final head = [for (final c in rows.first) norm(c?.value)];
    final at = {for (final e in columns.entries) e.value: head.indexOf(norm(e.key))};
    final missing = at.entries.where((e) => e.value < 0).map((e) => columns.entries.firstWhere((c) => c.value == e.key).key);
    if (missing.isNotEmpty) throw ApiException('MISSING_COLUMN', 'The "$name" sheet needs a "${missing.first}" column.');
    return [
      for (final (i, row) in rows.indexed.skip(1))
        if (row.any((c) => norm(c?.value).isNotEmpty))
          {
            'row': i + 1,
            for (final e in at.entries)
              e.key: (() {
                final v = e.value < row.length ? row[e.value]?.value : null;
                final s = '${v ?? ''}'.trim();
                // Number columns go as whole numbers or nothing, so the server reports a typo on its row.
                final n = switch (v) {
                  xl.IntCellValue(:final value) => value,
                  xl.DoubleCellValue(:final value) => value == value.roundToDouble() ? value.toInt() : null,
                  _ => int.tryParse(s),
                };
                return _numbers.contains(e.key) ? n : s;
              })(),
          },
    ];
  }

  for (final n in _editable) {
    if (!book.tables.keys.any((k) => norm(k) == norm(n))) {
      throw ApiException('MISSING_SHEET', 'The file has no "$n" sheet. Export one from this page and edit that.');
    }
  }
  return {
    'racks': read('Racks', {'Series': 'series', 'Number': 'number', 'Columns': 'columns', 'Levels': 'levels',
                            'Bins per row': 'positions', 'Pieces per bin': 'capacity'}),
    'series': read('Series', {'Catalog code': 'catalog', 'Series': 'series'}),
    'placements': read('Placements', {'Rack': 'rack', 'From column': 'col_from', 'To column': 'col_to', 'Category code': 'category'}),
  };
}
