import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../core/theme/colors.dart';
import '../../core/theme/typography.dart';
import '../../data/rpc/gen/cellar.pb.dart' as pb;
import '../common/hm.dart';
import 'grid_export.dart';

/// A column of the grid.
class GridColumn {
  const GridColumn(this.name, this.type, {this.oid = 0});

  final String name;
  final String type;
  final int oid;

  /// Numbers are right-aligned.
  bool get numeric => const {20, 21, 23, 26, 700, 701, 1700, 790}.contains(oid);
}

/// How a row stands in the data editor.
enum RowMark { normal, inserted, deleted }

/// What a context-menu entry does.
enum CellAction { copy, copyRow, copyJson, copyInsert, copyUpdate, view, setNull, deleteRow, filterBy, revertRow }

/// A rectangle of selected cells: from the [anchor] corner (where the
/// selection started) to the [end] corner (moved by Shift and drags).
class _Range {
  _Range(this.ar, this.ac, this.er, this.ec);

  int ar, ac, er, ec;

  int get top => math.min(ar, er);
  int get bottom => math.max(ar, er);
  int get left => math.min(ac, ec);
  int get right => math.max(ac, ec);

  bool contains(int r, int c) => r >= top && r <= bottom && c >= left && c <= right;
  bool get single => ar == er && ac == ec;
}

/// Splits tab-separated clipboard text into rows of values; a trailing line
/// break (as spreadsheets copy) is not an extra row.
List<List<String>> parseTsv(String text) {
  var t = text.replaceAll('\r\n', '\n');
  if (t.endsWith('\n')) t = t.substring(0, t.length - 1);
  return [for (final line in t.split('\n')) line.split('\t')];
}

/// The data grid of the data viewer and of query results (DataGrip's
/// result view): row numbers, resizable columns, sort by a header click,
/// a selection of cells (Shift and Ctrl clicks, drags, Shift+arrows),
/// editing in place, typing over a cell and pasting into cells.
class ResultGrid extends StatefulWidget {
  const ResultGrid({
    super.key,
    required this.columns,
    required this.rowCount,
    required this.cell,
    this.rowOffset = 0,
    this.editable = false,
    this.onEdit,
    this.changed,
    this.mark,
    this.sort = const [],
    this.onSort,
    this.onAction,
    this.table,
    this.keyColumns = const [],
    this.original,
  });

  final List<GridColumn> columns;
  final int rowCount;
  final pb.Cell Function(int row, int col) cell;
  final int rowOffset;
  final bool editable;

  /// A cell got a new value (editable grids).
  final void Function(int row, int col, pb.Cell value)? onEdit;

  /// The cell has an edit not submitted yet.
  final bool Function(int row, int col)? changed;
  final RowMark Function(int row)? mark;
  final List<pb.Sort> sort;
  final void Function(int col)? onSort;

  /// A context-menu action the grid does not do itself.
  final void Function(CellAction action, int row, int col)? onAction;

  /// The table the rows come from, quoted ("schema"."name"), for Copy as
  /// SQL; null: a placeholder name is used and there is no UPDATE.
  final String? table;

  /// The columns that tell the table's rows apart (by name), for Copy as
  /// SQL UPDATE.
  final List<String> keyColumns;

  /// A cell's value as loaded, before edits not submitted (WHERE of an
  /// UPDATE); null: [cell].
  final pb.Cell Function(int row, int col)? original;

  @override
  State<ResultGrid> createState() => _ResultGridState();
}

const _rowH = 26.0;
const _headH = 40.0; // a name and a type line
const _numW = 52.0;

class _ResultGridState extends State<ResultGrid> {
  final _h = ScrollController();
  final _v = ScrollController();
  final _focus = FocusNode();
  List<double> _widths = [];

  /// The active cell: arrows move it, Enter edits it.
  int? _row, _col;

  /// Selected cells; the last range is the one Shift and drags change.
  final _ranges = <_Range>[];
  bool _dragging = false;
  (int, int)? _editing;
  final _editCtl = TextEditingController();
  final _editFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _measure();
    _editFocus.addListener(() {
      if (!_editFocus.hasFocus && _editing != null) _commit();
    });
  }

  @override
  void didUpdateWidget(ResultGrid old) {
    super.didUpdateWidget(old);
    if (old.columns.length != widget.columns.length || !_sameNames(old.columns, widget.columns)) {
      _measure();
      _row = _col = null;
      _ranges.clear();
      _editing = null;
    }
    // Rows went away (deleted new rows, a shorter result): keep what is left.
    final last = widget.rowCount - 1;
    _ranges.removeWhere((x) => x.top > last);
    for (final x in _ranges) {
      x.ar = math.min(x.ar, last);
      x.er = math.min(x.er, last);
    }
    if (_row != null && _row! > last) {
      _row = last < 0 ? null : last;
      if (_row != null && _ranges.isEmpty) _ranges.add(_Range(_row!, _col!, _row!, _col!));
    }
    if (_row == null) _ranges.clear();
  }

  bool _sameNames(List<GridColumn> a, List<GridColumn> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i].name != b[i].name) return false;
    }
    return true;
  }

  /// Widths from the header and the first rows (about 7.3 px a character).
  void _measure() {
    final n = math.min(widget.rowCount, 200);
    _widths = [
      for (var c = 0; c < widget.columns.length; c++)
        () {
          var chars = math.max(widget.columns[c].name.length + 2, widget.columns[c].type.length);
          for (var r = 0; r < n; r++) {
            final v = widget.cell(r, c);
            chars = math.max(chars, v.null_2 ? 6 : math.min(v.text.length, 60));
          }
          return (chars * 7.3 + 22).clamp(64.0, 420.0);
        }(),
    ];
  }

  @override
  void dispose() {
    _h.dispose();
    _v.dispose();
    _focus.dispose();
    _editCtl.dispose();
    _editFocus.dispose();
    super.dispose();
  }

  double get _total => _numW + _widths.fold(0.0, (a, b) => a + b);

  /// Makes (r, c) the only selected cell, or with [extend] stretches the
  /// last range to it, or with [add] starts another range there.
  void _select(int r, int c, {bool extend = false, bool add = false}) {
    setState(() {
      if (extend && _ranges.isNotEmpty) {
        _ranges.last
          ..er = r
          ..ec = c;
      } else {
        if (add) {
          // A Ctrl click on a lone selected cell takes it out again.
          final i = _ranges.indexWhere((x) => x.single && x.ar == r && x.ac == c);
          if (i >= 0 && _ranges.length > 1) {
            _ranges.removeAt(i);
            final l = _ranges.last;
            _row = l.ar;
            _col = l.ac;
            return;
          }
        } else {
          _ranges.clear();
        }
        _ranges.add(_Range(r, c, r, c));
        _row = r;
        _col = c;
      }
    });
    _focus.requestFocus();
    _reveal(r, c);
  }

  void _selectAll() {
    if (widget.rowCount == 0) return;
    setState(() {
      _ranges
        ..clear()
        ..add(_Range(0, 0, widget.rowCount - 1, widget.columns.length - 1));
      _row ??= 0;
      _col ??= 0;
    });
  }

  bool _selected(int r, int c) => _ranges.any((x) => x.contains(r, c));
  bool _rowSelected(int r) => _ranges.any((x) => r >= x.top && r <= x.bottom);
  int get _selectedCount => _cells().length;

  /// Every selected cell once, by row then column.
  List<(int, int)> _cells() {
    final out = <(int, int)>{};
    for (final x in _ranges) {
      for (var r = x.top; r <= x.bottom; r++) {
        for (var c = x.left; c <= x.right; c++) {
          out.add((r, c));
        }
      }
    }
    return out.toList()..sort((a, b) => a.$1 != b.$1 ? a.$1 - b.$1 : a.$2 - b.$2);
  }

  /// The selected rows, from the last one up (deleting keeps the indexes
  /// still to come valid).
  List<int> _rowsDesc() => {for (final (r, _) in _cells()) r}.toList()..sort((a, b) => b - a);

  /// The selection as tab-separated text: the rows and columns that hold a
  /// selected cell; cells between ranges that are not selected stay empty.
  String _selectionTsv() {
    final cells = _cells();
    if (cells.isEmpty) return '';
    final rows = {for (final (r, _) in cells) r}.toList()..sort();
    final cols = {for (final (_, c) in cells) c}.toList()..sort();
    final set = cells.toSet();
    return [
      for (final r in rows) [for (final c in cols) set.contains((r, c)) ? _plain(widget.cell(r, c)) : ''].join('\t'),
    ].join('\n');
  }

  void _copy() => Clipboard.setData(ClipboardData(text: _selectionTsv()));

  /// Pastes clipboard text: one value goes into every selected cell; a
  /// block of tab-separated rows goes in from the top-left selected cell,
  /// cut at the grid's edges. Deleted rows are skipped.
  Future<void> _paste() async {
    if (!widget.editable || widget.onEdit == null) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || !mounted || _ranges.isEmpty) return;
    final block = parseTsv(text);
    bool skip(int r) => widget.mark?.call(r) == RowMark.deleted;
    if (block.length == 1 && block[0].length == 1) {
      final v = block[0][0];
      for (final (r, c) in _cells()) {
        if (!skip(r)) widget.onEdit!(r, c, pb.Cell(text: v));
      }
      return;
    }
    final cells = _cells();
    final top = cells.map((e) => e.$1).reduce(math.min);
    final left = cells.map((e) => e.$2).reduce(math.min);
    var bottom = top, right = left;
    for (var i = 0; i < block.length; i++) {
      final r = top + i;
      if (r >= widget.rowCount) break;
      for (var j = 0; j < block[i].length; j++) {
        final c = left + j;
        if (c >= widget.columns.length) break;
        if (!skip(r)) widget.onEdit!(r, c, pb.Cell(text: block[i][j]));
        bottom = math.max(bottom, r);
        right = math.max(right, c);
      }
    }
    setState(() {
      _ranges
        ..clear()
        ..add(_Range(top, left, bottom, right));
      _row = top;
      _col = left;
    });
  }

  void _reveal(int r, int c) {
    if (!_v.hasClients || !_h.hasClients) return;
    final top = r * _rowH;
    final vp = _v.position.viewportDimension;
    if (top < _v.offset) _v.jumpTo(top);
    if (top + _rowH > _v.offset + vp) _v.jumpTo(top + _rowH - vp);
    var left = _numW;
    for (var i = 0; i < c; i++) {
      left += _widths[i];
    }
    final hp = _h.position.viewportDimension;
    if (left < _h.offset + _numW) _h.jumpTo(math.max(0, left - _numW));
    if (left + _widths[c] > _h.offset + hp) _h.jumpTo(math.min(_h.position.maxScrollExtent, left + _widths[c] - hp));
  }

  /// Edits (r, c) in place; [typed] replaces the value (typing over a
  /// selected cell), otherwise the whole value is selected.
  void _startEdit(int r, int c, {String? typed}) {
    if (!widget.editable || widget.mark?.call(r) == RowMark.deleted) return;
    final v = widget.cell(r, c);
    if (typed != null) {
      _editCtl.text = typed;
      _editCtl.selection = TextSelection.collapsed(offset: typed.length);
    } else {
      _editCtl.text = v.null_2 ? '' : v.text;
      _editCtl.selection = TextSelection(baseOffset: 0, extentOffset: _editCtl.text.length);
    }
    setState(() {
      _editing = (r, c);
      _row = r;
      _col = c;
      _ranges
        ..clear()
        ..add(_Range(r, c, r, c));
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _editFocus.requestFocus());
  }

  void _commit() {
    final e = _editing;
    if (e == null) return;
    final old = widget.cell(e.$1, e.$2);
    final text = _editCtl.text;
    setState(() => _editing = null);
    if (old.null_2 && text.isEmpty) return; // untouched NULL stays NULL
    if (!old.null_2 && old.text == text) return;
    widget.onEdit?.call(e.$1, e.$2, pb.Cell(text: text));
    _focus.requestFocus();
  }

  void _cancelEdit() {
    setState(() => _editing = null);
    _focus.requestFocus();
  }

  String _rowTsv(int r) => [for (var c = 0; c < widget.columns.length; c++) _plain(widget.cell(r, c))].join('\t');

  String _plain(pb.Cell v) => v.null_2 ? '' : v.text;

  KeyEventResult _key(FocusNode _, KeyEvent ev) {
    if (ev is! KeyDownEvent && ev is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (_editing != null) return KeyEventResult.ignored;
    final r = _row, c = _col;
    if (r == null || c == null || _ranges.isEmpty) return KeyEventResult.ignored;
    final kb = HardwareKeyboard.instance;
    final ctrl = kb.isControlPressed || kb.isMetaPressed;
    final shift = kb.isShiftPressed;
    final k = ev.logicalKey;
    // Shift moves the far corner of the selection, plain keys the active cell.
    final fr = shift ? _ranges.last.er : r, fc = shift ? _ranges.last.ec : c;
    void go(int nr, int nc) => _select(nr.clamp(0, widget.rowCount - 1), nc.clamp(0, widget.columns.length - 1), extend: shift);
    if (k == LogicalKeyboardKey.arrowDown) {
      go(fr + 1, fc);
    } else if (k == LogicalKeyboardKey.arrowUp) {
      go(fr - 1, fc);
    } else if (k == LogicalKeyboardKey.arrowRight) {
      go(fr, fc + 1);
    } else if (k == LogicalKeyboardKey.tab) {
      _select(r, math.min(c + 1, widget.columns.length - 1));
    } else if (k == LogicalKeyboardKey.arrowLeft) {
      go(fr, fc - 1);
    } else if (k == LogicalKeyboardKey.pageDown) {
      go(fr + 20, fc);
    } else if (k == LogicalKeyboardKey.pageUp) {
      go(fr - 20, fc);
    } else if (k == LogicalKeyboardKey.home && ctrl) {
      go(0, fc);
    } else if (k == LogicalKeyboardKey.end && ctrl) {
      go(widget.rowCount - 1, fc);
    } else if (ctrl && k == LogicalKeyboardKey.keyA) {
      _selectAll();
    } else if (ctrl && k == LogicalKeyboardKey.keyC) {
      Clipboard.setData(ClipboardData(text: shift ? _rowTsv(r) : _selectionTsv()));
    } else if (ctrl && k == LogicalKeyboardKey.keyV) {
      _paste();
    } else if (k == LogicalKeyboardKey.escape && (_ranges.length > 1 || !_ranges.first.single)) {
      _select(r, c);
    } else if (k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.f2) {
      if (widget.editable) {
        _startEdit(r, c);
      } else {
        _view(r, c);
      }
    } else if (k == LogicalKeyboardKey.delete && widget.editable) {
      for (final row in _rowsDesc()) {
        widget.onAction?.call(CellAction.deleteRow, row, c);
      }
    } else if (widget.editable && !ctrl && !kb.isAltPressed && _printable(ev.character)) {
      _startEdit(r, c, typed: ev.character);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  static bool _printable(String? ch) => ch != null && ch.isNotEmpty && ch.runes.every((u) => u >= 0x20 && u != 0x7f);

  // --- copy as JSON / SQL ---------------------------------------------------

  /// What Copy as exports: the selected cells by row, or the whole row when
  /// only one cell is selected.
  List<List<ExportCell>> _exportRows() {
    final cells = _cells();
    if (cells.length == 1) {
      final r = cells.first.$1;
      return [
        [for (var c = 0; c < widget.columns.length; c++) (col: c, value: _exportValue(r, c))],
      ];
    }
    final rows = <int, List<ExportCell>>{};
    for (final (r, c) in cells) {
      rows.putIfAbsent(r, () => []).add((col: c, value: _exportValue(r, c)));
    }
    return rows.values.toList();
  }

  /// null: a new row's column left to its DEFAULT.
  pb.Cell? _exportValue(int r, int c) {
    if (widget.mark?.call(r) == RowMark.inserted && !(widget.changed?.call(r, c) ?? false)) return null;
    return widget.cell(r, c);
  }

  /// The grid indexes of [ResultGrid.keyColumns]; null when there are none
  /// or one is not shown (a hidden ctid): no UPDATE then.
  List<int>? get _keyCols {
    if (widget.table == null || widget.keyColumns.isEmpty) return null;
    final out = <int>[];
    for (final k in widget.keyColumns) {
      final i = widget.columns.indexWhere((c) => c.name == k);
      if (i < 0) return null;
      out.add(i);
    }
    return out;
  }

  void _copyUpdate() {
    final keyCols = _keyCols;
    if (keyCols == null) return;
    final cells = _cells();
    // New rows are not in the table yet: nothing to update.
    final rowIdx = {for (final (r, _) in cells) r}.where((r) => widget.mark?.call(r) != RowMark.inserted).toList()..sort();
    final single = cells.length == 1;
    final rows = [
      for (final r in rowIdx)
        [
          for (var c = 0; c < widget.columns.length; c++)
            if (single || cells.contains((r, c))) (col: c, value: _exportValue(r, c)),
        ],
    ];
    final keys = [
      for (final r in rowIdx) [for (final c in keyCols) (col: c, value: (widget.original ?? widget.cell)(r, c))],
    ];
    Clipboard.setData(ClipboardData(text: exportUpdate(widget.table!, widget.columns, rows, keys)));
  }

  Future<void> _menu(int r, int c, Offset pos) async {
    // The menu acts on the selection when the click is inside it.
    if (!_selected(r, c)) _select(r, c);
    final many = _selectedCount > 1;
    final rows = _rowsDesc();
    final deleted = widget.mark?.call(r) == RowMark.deleted;
    final items = <HmMenuItem<CellAction>>[
      HmMenuItem(value: CellAction.copy, label: many ? tr('Copy selection', 'Копировать выделенное') : tr('Copy value', 'Копировать значение')),
      HmMenuItem(value: CellAction.copyRow, label: tr('Copy row (tab-separated)', 'Копировать строку (через табуляцию)')),
      HmMenuItem(value: CellAction.copyJson, label: tr('Copy as JSON', 'Копировать как JSON')),
      HmMenuItem(value: CellAction.copyInsert, label: tr('Copy as SQL INSERT', 'Копировать как SQL INSERT')),
      if (_keyCols != null) HmMenuItem(value: CellAction.copyUpdate, label: tr('Copy as SQL UPDATE', 'Копировать как SQL UPDATE')),
      HmMenuItem(value: CellAction.view, label: tr('View value…', 'Показать значение…')),
      if (widget.onAction != null) HmMenuItem(value: CellAction.filterBy, label: tr('Filter by this value', 'Фильтр по этому значению')),
      if (widget.editable && !deleted) HmMenuItem(value: CellAction.setNull, label: tr('Set NULL', 'Установить NULL')),
      if (widget.editable && !deleted)
        HmMenuItem(
          value: CellAction.deleteRow,
          label: rows.length > 1 ? tr('Delete ${rows.length} rows', 'Удалить строки: ${rows.length}') : tr('Delete row', 'Удалить строку'),
        ),
      if (widget.editable && (deleted || widget.changed != null))
        HmMenuItem(
          value: CellAction.revertRow,
          label: rows.length > 1 ? tr('Revert ${rows.length} rows', 'Отменить изменения строк: ${rows.length}') : tr('Revert row', 'Отменить изменения строки'),
        ),
    ];
    final a = await showContextMenu<CellAction>(context, title: widget.columns[c].name, items: items, position: pos);
    if (a == null || !mounted) return;
    switch (a) {
      case CellAction.copy:
        _copy();
      case CellAction.copyJson:
        Clipboard.setData(ClipboardData(text: exportJson(widget.columns, _exportRows())));
      case CellAction.copyInsert:
        Clipboard.setData(ClipboardData(text: exportInsert(widget.table ?? exportTablePlaceholder, widget.columns, _exportRows())));
      case CellAction.copyUpdate:
        _copyUpdate();
      case CellAction.copyRow:
        Clipboard.setData(ClipboardData(text: _rowTsv(r)));
      case CellAction.view:
        _view(r, c);
      case CellAction.setNull:
        for (final (cr, cc) in _cells()) {
          if (widget.mark?.call(cr) != RowMark.deleted) widget.onEdit?.call(cr, cc, pb.Cell(null_2: true));
        }
      case CellAction.deleteRow || CellAction.revertRow:
        for (final row in rows) {
          widget.onAction?.call(a, row, c);
        }
      default:
        widget.onAction?.call(a, r, c);
    }
  }

  void _view(int r, int c) {
    final v = widget.cell(r, c);
    showHmModal<void>(
      context,
      title: '${widget.columns[c].name} · ${widget.columns[c].type}',
      size: HmModalSize.lg,
      body: (_) => ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 480),
        child: SingleChildScrollView(
          child: SelectableText(v.null_2 ? 'NULL' : v.text, style: HmText.jb(12, color: v.null_2 ? HmColors.muted : HmColors.text, height: 1.5)),
        ),
      ),
      actions: (ctx) => [
        HmButton(
          tr('Copy', 'Копировать'),
          variant: HmVariant.neutral,
          onPressed: () => Clipboard.setData(ClipboardData(text: _plain(v))),
        ),
        HmButton(tr('Close', 'Закрыть'), variant: HmVariant.primary, onPressed: () => Navigator.pop(ctx)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.columns.isEmpty) return const SizedBox.shrink();
    if (_widths.length != widget.columns.length) _measure();
    return Focus(
      focusNode: _focus,
      onKeyEvent: _key,
      child: Listener(
        onPointerUp: (_) => _dragging = false,
        onPointerCancel: (_) => _dragging = false,
        child: LayoutBuilder(
          builder: (context, box) => Scrollbar(
            controller: _v,
            thumbVisibility: true,
            notificationPredicate: (n) => n.depth == 1 && n.metrics.axis == Axis.vertical,
            child: Scrollbar(
              controller: _h,
              thumbVisibility: true,
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                child: SingleChildScrollView(
                  controller: _h,
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: math.max(_total, box.maxWidth),
                    height: box.maxHeight,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _header(),
                        Expanded(
                          child: ListView.builder(controller: _v, itemExtent: _rowH, itemCount: widget.rowCount, itemBuilder: (_, r) => _rowView(r)),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header() => Container(
    height: _headH,
    decoration: const BoxDecoration(
      color: HmColors.surface,
      border: Border(bottom: BorderSide(color: HmColors.border)),
    ),
    child: Row(
      children: [
        Container(
          width: _numW,
          alignment: Alignment.center,
          decoration: const BoxDecoration(
            border: Border(right: BorderSide(color: HmColors.border)),
          ),
          child: Text('#', style: HmText.th),
        ),
        for (var c = 0; c < widget.columns.length; c++) _headCell(c),
      ],
    ),
  );

  Widget _headCell(int c) {
    final col = widget.columns[c];
    final si = widget.sort.indexWhere((s) => s.column == col.name);
    final s = si < 0 ? null : widget.sort[si];
    return SizedBox(
      width: _widths[c],
      child: Stack(
        children: [
          Positioned.fill(
            child: MouseRegion(
              cursor: widget.onSort != null ? SystemMouseCursors.click : MouseCursor.defer,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onSort == null ? null : () => widget.onSort!(c),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(8, 3, 10, 3),
                  decoration: const BoxDecoration(
                    border: Border(right: BorderSide(color: HmColors.border)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(col.name, style: HmText.jb(12, weight: 700), overflow: TextOverflow.ellipsis, maxLines: 1),
                          ),
                          if (s != null) ...[
                            const SizedBox(width: 4),
                            Icon(s.desc ? Icons.arrow_downward : Icons.arrow_upward, size: 12, color: HmColors.accent),
                            if (widget.sort.length > 1) Text('${si + 1}', style: HmText.jb(9, color: HmColors.accent)),
                          ],
                        ],
                      ),
                      if (col.type.isNotEmpty)
                        Text(
                          col.type,
                          style: HmText.jb(10, color: HmColors.muted),
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // Resize handle.
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: 6,
            child: MouseRegion(
              cursor: SystemMouseCursors.resizeColumn,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragUpdate: (d) => setState(() => _widths[c] = (_widths[c] + d.delta.dx).clamp(40.0, 1600.0)),
                onDoubleTap: () => setState(_measure),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _rowView(int r) {
    final mark = widget.mark?.call(r) ?? RowMark.normal;
    final selRow = _rowSelected(r);
    final bg = switch (mark) {
      RowMark.inserted => HmColors.tint(HmColors.ok, 0.10),
      RowMark.deleted => HmColors.tint(HmColors.error, 0.10),
      RowMark.normal => selRow ? HmColors.tint(HmColors.accent, 0.05) : (r.isOdd ? HmColors.tint(HmColors.text, 0.015) : Colors.transparent),
    };
    return Container(
      color: bg,
      child: Row(
        children: [
          Listener(
            onPointerDown: (e) => _down(e, r, null),
            child: Container(
              width: _numW,
              height: _rowH,
              alignment: Alignment.centerRight,
              padding: const EdgeInsets.only(right: 8),
              decoration: const BoxDecoration(
                border: Border(
                  right: BorderSide(color: HmColors.border),
                  bottom: BorderSide(color: HmColors.border, width: 0.5),
                ),
              ),
              child: Text(
                mark == RowMark.inserted ? '+' : '${widget.rowOffset + r + 1}',
                style: HmText.jb(11, color: selRow ? HmColors.accent : HmColors.muted),
              ),
            ),
          ),
          for (var c = 0; c < widget.columns.length; c++) _cellView(r, c, mark),
        ],
      ),
    );
  }

  Widget _cellView(int r, int c, RowMark mark) {
    final w = _widths[c];
    if (_editing == (r, c)) {
      return Container(
        width: w,
        height: _rowH,
        decoration: BoxDecoration(border: Border.all(color: HmColors.accent)),
        child: CallbackShortcuts(
          bindings: {const SingleActivator(LogicalKeyboardKey.escape): _cancelEdit},
          child: TextField(
            controller: _editCtl,
            focusNode: _editFocus,
            style: HmText.jb(12),
            cursorHeight: 14,
            decoration: const InputDecoration(isDense: true, border: InputBorder.none, contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
            onSubmitted: (_) => _commit(),
          ),
        ),
      );
    }
    final v = widget.cell(r, c);
    final active = r == _row && c == _col;
    final sel = _selected(r, c);
    final changed = widget.changed?.call(r, c) ?? false;
    final col = widget.columns[c];
    final text = v.null_2 ? '<null>' : v.text.replaceAll('\n', '⏎').replaceAll('\t', '  ');
    final bg = changed ? HmColors.tint(HmColors.warning, 0.14) : null;
    return Listener(
      onPointerDown: (e) => _down(e, r, c),
      child: MouseRegion(
        onEnter: (_) => _dragTo(r, c),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTap: () => widget.editable ? _startEdit(r, c) : _view(r, c),
          onSecondaryTapDown: (d) => _menu(r, c, d.globalPosition),
          onLongPressStart: (d) => _menu(r, c, d.globalPosition),
          child: Container(
            width: w,
            height: _rowH,
            padding: const EdgeInsets.symmetric(horizontal: 7),
            alignment: col.numeric && !v.null_2 ? Alignment.centerRight : Alignment.centerLeft,
            decoration: BoxDecoration(
              color: sel ? Color.alphaBlend(HmColors.tint(HmColors.accent, 0.14), bg ?? Colors.transparent) : bg,
              border: active
                  ? Border.all(color: HmColors.accent)
                  : const Border(
                      right: BorderSide(color: HmColors.border, width: 0.5),
                      bottom: BorderSide(color: HmColors.border, width: 0.5),
                    ),
            ),
            child: Text(
              text.length > 300 ? '${text.substring(0, 300)}…' : text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: HmText.jb(
                12,
                color: v.null_2 ? HmColors.muted : (mark == RowMark.deleted ? HmColors.muted : HmColors.text),
              ).copyWith(fontStyle: v.null_2 ? FontStyle.italic : null, decoration: mark == RowMark.deleted ? TextDecoration.lineThrough : null),
            ),
          ),
        ),
      ),
    );
  }

  /// A press on a cell, or on a row number when [c] is null (the whole row).
  /// Shift stretches the selection, Ctrl adds to it; the left mouse button
  /// starts a drag selection. The right button keeps a selection it hits.
  void _down(PointerDownEvent e, int r, int? c) {
    if (_editing != null) _commit();
    final last = widget.columns.length - 1;
    if (e.buttons == kSecondaryMouseButton) {
      if (c != null && !_selected(r, c)) _select(r, c);
      return;
    }
    final kb = HardwareKeyboard.instance;
    final shift = kb.isShiftPressed, add = kb.isControlPressed || kb.isMetaPressed;
    if (c == null) {
      if (shift && _ranges.isNotEmpty) {
        _select(r, last, extend: true);
      } else {
        _select(r, 0, add: add);
        _select(r, last, extend: true);
      }
    } else {
      _select(r, c, extend: shift && _ranges.isNotEmpty, add: add);
    }
    _dragging = e.kind == PointerDeviceKind.mouse && e.buttons == kPrimaryMouseButton;
    _dragRow = c == null;
  }

  bool _dragRow = false;

  void _dragTo(int r, int c) {
    if (!_dragging || _ranges.isEmpty) return;
    final l = _ranges.last;
    final nc = _dragRow ? widget.columns.length - 1 : c;
    if (l.er == r && l.ec == nc) return;
    setState(() {
      l
        ..er = r
        ..ec = nc;
    });
  }
}
