import 'package:cellar/data/rpc/gen/cellar.pb.dart' as pb;
import 'package:cellar/presentation/grid/grid_export.dart';
import 'package:cellar/presentation/grid/result_grid.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final cols = [
    GridColumn('id', 'integer', oid: 23),
    GridColumn('name', 'text', oid: 25),
    GridColumn('ok', 'boolean', oid: 16),
    GridColumn('meta', 'jsonb', oid: 3802),
    GridColumn('order', 'numeric', oid: 1700),
  ];
  pb.Cell t(String s) => pb.Cell(text: s);
  final nul = pb.Cell(null_2: true);
  List<ExportCell> row(List<pb.Cell?> v) => [for (var i = 0; i < v.length; i++) (col: i, value: v[i])];

  test('identifiers are quoted only when needed', () {
    expect(quoteIdent('name'), 'name');
    expect(quoteIdent('order'), '"order"');
    expect(quoteIdent('Name'), '"Name"');
    expect(quoteIdent('a"b'), '"a""b"');
  });

  test('JSON keeps types: numbers, booleans, json, null', () {
    final out = exportJson(cols, [
      row([t('1'), t("it's"), t('t'), t('{"a": [1]}'), t('12345678901234567890.5')]),
      row([t('2'), nul, t('f'), t('not json'), nul]),
    ]);
    expect(
      out,
      '[\n  {"id": 1, "name": "it\'s", "ok": true, "meta": {"a":[1]}, "order": 12345678901234567890.5},\n'
      '  {"id": 2, "name": null, "ok": false, "meta": "not json", "order": null}\n]',
    );
  });

  test('INSERT: one statement for rows with the same columns, DEFAULT for unset ones', () {
    expect(
      exportInsert('public.t', cols, [
        row([t('1'), t("it's"), t('t')]),
        row([null, nul, t('f')]),
      ]),
      "INSERT INTO public.t (id, name, ok)\nVALUES (1, 'it''s', TRUE),\n       (DEFAULT, NULL, FALSE);",
    );
    expect(
      exportInsert(exportTablePlaceholder, cols, [
        [(col: 0, value: t('1'))],
        [(col: 1, value: t('x'))],
      ]),
      "INSERT INTO table_name (id) VALUES (1);\nINSERT INTO table_name (name) VALUES ('x');",
    );
  });

  test('UPDATE sets the cells but the key and finds the row by the key', () {
    expect(
      exportUpdate(
        'public.t',
        cols,
        [
          row([t('1'), t('a'), t('t')]),
          [(col: 0, value: t('2'))], // only the key: nothing to set
          [(col: 4, value: t('NaN'))],
        ],
        [
          [(col: 0, value: t('1'))],
          [(col: 0, value: t('2'))],
          [(col: 0, value: nul)],
        ],
      ),
      "UPDATE public.t SET name = 'a', ok = TRUE WHERE id = 1;\nUPDATE public.t SET \"order\" = 'NaN' WHERE id IS NULL;",
    );
  });
}
