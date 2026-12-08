import 'dart:convert';

import '../../data/rpc/gen/cellar.pb.dart' as pb;
import 'result_grid.dart';

/// One value to export: column [col] of the grid and its value; a null
/// [value] is a new row's column left to its DEFAULT.
typedef ExportCell = ({int col, pb.Cell? value});

/// Placeholder table name for results that do not come from one table.
const exportTablePlaceholder = 'table_name';

const _boolOid = 16;
const _jsonOids = {114, 3802};
final _number = RegExp(r'^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$');
final _plainIdent = RegExp(r'^[a-z_][a-z0-9_]*$');

// PostgreSQL's reserved key words: as identifiers they need quotes.
const _reserved = {
  'all', 'analyse', 'analyze', 'and', 'any', 'array', 'as', 'asc', 'asymmetric', 'authorization', 'binary', 'both', 'case', 'cast', 'check', //
  'collate', 'collation', 'column', 'concurrently', 'constraint', 'create', 'cross', 'current_catalog', 'current_date', 'current_role', //
  'current_schema', 'current_time', 'current_timestamp', 'current_user', 'default', 'deferrable', 'desc', 'distinct', 'do', 'else', 'end', //
  'except', 'false', 'fetch', 'for', 'foreign', 'freeze', 'from', 'full', 'grant', 'group', 'having', 'ilike', 'in', 'initially', 'inner', //
  'intersect', 'into', 'is', 'isnull', 'join', 'lateral', 'leading', 'left', 'like', 'limit', 'localtime', 'localtimestamp', 'natural', 'not', //
  'notnull', 'null', 'offset', 'on', 'only', 'or', 'order', 'outer', 'overlaps', 'placing', 'primary', 'references', 'returning', 'right', //
  'select', 'session_user', 'similar', 'some', 'symmetric', 'system_user', 'table', 'tablesample', 'then', 'to', 'trailing', 'true', 'union', //
  'unique', 'user', 'using', 'variadic', 'verbose', 'when', 'where', 'window', 'with',
};

/// [name] as an SQL identifier: bare when PostgreSQL keeps it as is,
/// otherwise in double quotes.
String quoteIdent(String name) => _plainIdent.hasMatch(name) && !_reserved.contains(name) ? name : '"${name.replaceAll('"', '""')}"';

/// A value as an SQL literal: NULL, DEFAULT, TRUE / FALSE, a bare number in
/// a numeric column, otherwise a quoted string.
String sqlLiteral(GridColumn col, pb.Cell? v) {
  if (v == null) return 'DEFAULT';
  if (v.null_2) return 'NULL';
  if (col.oid == _boolOid && (v.text == 't' || v.text == 'f' || v.text == 'true' || v.text == 'false')) return v.text.startsWith('t') ? 'TRUE' : 'FALSE';
  if (col.numeric && _number.hasMatch(v.text)) return v.text;
  return "'${v.text.replaceAll("'", "''")}'";
}

/// A value as JSON: null, true / false, a number in a numeric column (its
/// text kept, so no precision is lost), json / jsonb as they are, else a
/// string.
String jsonValue(GridColumn col, pb.Cell v) {
  if (v.null_2) return 'null';
  if (col.oid == _boolOid && (v.text == 't' || v.text == 'f' || v.text == 'true' || v.text == 'false')) return v.text.startsWith('t') ? 'true' : 'false';
  if (col.numeric && _number.hasMatch(v.text)) return v.text;
  if (_jsonOids.contains(col.oid)) {
    try {
      return jsonEncode(jsonDecode(v.text));
    } on FormatException {
      // Not JSON after all: a string.
    }
  }
  return jsonEncode(v.text);
}

/// Rows as a JSON array of objects, one object a line. Columns left to
/// DEFAULT are left out.
String exportJson(List<GridColumn> cols, List<List<ExportCell>> rows) {
  final lines = [
    for (final row in rows)
      '  {${[for (final e in row)
        if (e.value != null) '${jsonEncode(cols[e.col].name)}: ${jsonValue(cols[e.col], e.value!)}'].join(', ')}}',
  ];
  return '[\n${lines.join(',\n')}\n]';
}

/// Rows as INSERT statements into [table]: one statement with many VALUES
/// when the rows have the same columns, else one statement a row.
String exportInsert(String table, List<GridColumn> cols, List<List<ExportCell>> rows) {
  if (rows.isEmpty) return '';
  String names(List<ExportCell> row) => row.map((e) => quoteIdent(cols[e.col].name)).join(', ');
  String values(List<ExportCell> row) => '(${row.map((e) => sqlLiteral(cols[e.col], e.value)).join(', ')})';
  final same = rows.every((r) => r.length == rows.first.length && names(r) == names(rows.first));
  if (same) return 'INSERT INTO $table (${names(rows.first)})\nVALUES ${rows.map(values).join(',\n       ')};';
  return rows.map((r) => 'INSERT INTO $table (${names(r)}) VALUES ${values(r)};').join('\n');
}

/// Rows as UPDATE statements of [table]: the cells of [rows] (key columns
/// left out) as SET, the key values of [keys] (same order as [rows]) as
/// WHERE. A row with nothing to set is left out.
String exportUpdate(String table, List<GridColumn> cols, List<List<ExportCell>> rows, List<List<ExportCell>> keys) {
  final keyCols = {for (final k in keys.expand((k) => k)) k.col};
  final out = <String>[];
  for (var i = 0; i < rows.length; i++) {
    final set = [
      for (final e in rows[i])
        if (!keyCols.contains(e.col)) '${quoteIdent(cols[e.col].name)} = ${sqlLiteral(cols[e.col], e.value)}',
    ];
    if (set.isEmpty) continue;
    final where = [
      for (final k in keys[i])
        k.value == null || k.value!.null_2
            ? '${quoteIdent(cols[k.col].name)} IS NULL'
            : '${quoteIdent(cols[k.col].name)} = ${sqlLiteral(cols[k.col], k.value)}',
    ];
    out.add('UPDATE $table SET ${set.join(', ')} WHERE ${where.join(' AND ')};');
  }
  return out.join('\n');
}
