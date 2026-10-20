import 'package:excel/excel.dart' as xl;
import 'package:flutter_test/flutter_test.dart';
import 'package:vestra_console/planogram_excel.dart';

// The workbook the console exports reads back as the same planogram, and edits made in Excel come through with their
// row numbers.
void main() {
  final plan = {
    'catalogs': [
      {'id': 'k1', 'slug': 'women', 'name': 'Women', 'series': 'A', 'custom': false},
      {'id': 'k2', 'slug': 'footwear', 'name': 'Footwear', 'series': 'F', 'custom': true},
    ],
    'categories': [
      {'id': 'c1', 'slug': 'women-tops', 'name': 'Tops', 'parent': 'Women', 'catalog': 'Women', 'series': 'A', 'products': 2},
    ],
    'racks': [
      {
        'id': 'r1', 'series': 'A', 'number': 1, 'code': 'VS-A1', 'columns': 7, 'levels': 1, 'positions': 4, 'bin_capacity': 20,
        'slots': [{'id': 's1', 'category_id': 'c1', 'category': 'Tops', 'col_from': 1, 'col_to': 2, 'source': 'central'}],
        'bins': [{'code': 'VS-A1-01-1A', 'col': 1, 'capacity': 20, 'qty': 6, 'item': 'Sequin Party Top · M · Gold'}],
      },
    ],
    'unplaced': [],
  };

  test('export then read gives back the racks, series and placements', () {
    final sheet = parsePlanogram(planogramWorkbook(plan, 'PNQ-BAN-01'));
    expect(sheet['racks'], [
      {'row': 2, 'series': 'A', 'number': 1, 'columns': 7, 'levels': 1, 'positions': 4, 'capacity': 20},
    ]);
    expect(sheet['series'], [
      {'row': 2, 'catalog': 'women', 'series': ''},
      {'row': 3, 'catalog': 'footwear', 'series': 'F'},
    ]);
    expect(sheet['placements'], [
      {'row': 2, 'rack': 'VS-A1', 'col_from': 1, 'col_to': 2, 'category': 'women-tops'},
    ]);
  });

  test('rows added in Excel come with their row numbers; typos in number columns arrive empty', () {
    final book = xl.Excel.decodeBytes(planogramWorkbook(plan, 'PNQ-BAN-01'));
    book.appendRow('Placements', [xl.TextCellValue('VS-A1'), xl.TextCellValue('three'), xl.IntCellValue(4), xl.TextCellValue('men')]);
    // Excel row 4 left blank; row 5 filled in.
    for (final (i, v) in [xl.TextCellValue('VS-A1'), xl.IntCellValue(5), xl.IntCellValue(7), xl.TextCellValue('kids')].indexed) {
      book['Placements'].cell(xl.CellIndex.indexByColumnRow(columnIndex: i, rowIndex: 4)).value = v;
    }
    final rows = parsePlanogram(book.encode()!)['placements'] as List;
    expect(rows.length, 3, reason: 'the blank row is skipped');
    expect(rows[1], {'row': 3, 'rack': 'VS-A1', 'col_from': null, 'col_to': 4, 'category': 'men'});
    expect((rows[2] as Map)['row'], 5);
  });

  test('a file without the editable sheets is refused, not half-read', () {
    final book = xl.Excel.createExcel();
    book.appendRow('Sheet1', [xl.TextCellValue('hello')]);
    expect(() => parsePlanogram(book.encode()!), throwsA(isA<Exception>()));
    expect(() => parsePlanogram([1, 2, 3]), throwsA(isA<Exception>()));
  });
}
