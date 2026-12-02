import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/colors.dart';
import '../../core/theme/typography.dart';
import '../../data/rpc/gen/cellar.pbgrpc.dart' as pb;
import 'sql_editing.dart';
import 'sql_highlight.dart';

/// Asks for the completions of a text at the caret.
typedef SqlComplete = Future<pb.CompleteReply> Function(String sql, int cursor, bool explicit);

/// The console's text field: typing as in VS Code and a completion list.
class SqlEditor extends StatefulWidget {
  const SqlEditor({super.key, required this.controller, required this.focusNode, required this.complete, this.scrollController, this.hint = ''});

  final SqlController controller;
  final FocusNode focusNode;
  final ScrollController? scrollController;
  final SqlComplete complete;
  final String hint;

  @override
  State<SqlEditor> createState() => _SqlEditorState();
}

class _SqlEditorState extends State<SqlEditor> {
  static const _row = 26.0;
  static const _visibleRows = 10;

  final _typing = SqlTypingFormatter();
  final _undo = UndoHistoryController();
  final _portal = OverlayPortalController();
  final _listScroll = ScrollController();
  late TextEditingValue _last = widget.controller.value;
  bool _quiet = false; // an edit of the editor itself: suggest nothing
  int _request = 0;
  pb.CompleteReply? _reply;
  String _replyText = '';
  int _selected = 0;
  Rect _caret = Rect.zero; // in the overlay's coordinates

  SqlController get _c => widget.controller;
  bool get _open => _reply != null;

  @override
  void initState() {
    super.initState();
    _c.addListener(_changed);
    widget.focusNode.addListener(_focusChanged);
    widget.scrollController?.addListener(_place);
  }

  @override
  void dispose() {
    _c.removeListener(_changed);
    widget.focusNode.removeListener(_focusChanged);
    widget.scrollController?.removeListener(_place);
    _undo.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  EditableTextState? get _field => widget.focusNode.context?.findAncestorStateOfType<EditableTextState>();

  void _focusChanged() {
    if (!widget.focusNode.hasFocus) _close();
  }

  void _changed() {
    final was = _last, now = _c.value;
    _last = now;
    if (was.text == now.text) {
      if (was.selection != now.selection) _close();
      return;
    }
    final sel = now.selection;
    if (_quiet || !sel.isValid || !sel.isCollapsed || now.composing.isValid && !now.composing.isCollapsed || sel.start == 0) {
      _close();
      return;
    }
    final c = now.text[sel.start - 1];
    final grown = now.text.length - was.text.length;
    final word = RegExp(r'[\p{L}\p{N}_$]', unicode: true).hasMatch(c);
    final typed = grown == 1 && (word || c == '.' || c == '-') || grown > 0 && grown <= 2 && c == '"';
    if (typed || _open && word) {
      _ask(false);
    } else {
      _close();
    }
  }

  Future<void> _ask(bool explicit) async {
    final id = ++_request;
    final sel = _c.selection;
    if (!sel.isValid) return;
    final text = _c.text;
    pb.CompleteReply reply;
    try {
      reply = await widget.complete(text, sel.extentOffset, explicit);
    } catch (_) {
      // No suggestions then: typing goes on.
      if (mounted && id == _request) _close();
      return;
    }
    if (!mounted || id != _request || text != _c.text || !widget.focusNode.hasFocus) return;
    // Nothing to offer, or only what is there already.
    if (reply.items.isEmpty || reply.items.length == 1 && reply.items.first.insert == text.substring(reply.start, reply.end)) {
      _close();
      return;
    }
    setState(() {
      _reply = reply;
      _replyText = text;
      _selected = 0;
    });
    if (_listScroll.hasClients) _listScroll.jumpTo(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _open) {
        _place();
        _portal.show();
      }
    });
  }

  void _place() {
    if (!mounted || !_open) return;
    final field = _field?.renderEditable;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (field == null || overlay == null) return;
    final at = field.getLocalRectForCaret(TextPosition(offset: _reply!.start.clamp(0, _c.text.length)));
    final r = MatrixUtils.transformRect(field.getTransformTo(overlay), at);
    if (r != _caret) setState(() => _caret = r);
  }

  void _close() {
    _request++; // a reply on its way is late
    if (!_open) return;
    _portal.hide();
    setState(() => _reply = null);
  }

  /// Replaces the value as if it were typed: undo works, the caret shows.
  void _set(TextEditingValue v) {
    _quiet = _typing.bypass = true;
    final f = _field;
    if (f != null) {
      f.userUpdateTextEditingValue(v, SelectionChangedCause.keyboard);
    } else {
      _c.value = v;
    }
    _quiet = _typing.bypass = false;
  }

  void _history(void Function() step) {
    _quiet = _typing.bypass = true;
    step();
    _quiet = _typing.bypass = false;
    _close();
  }

  void _accept(int i) {
    final r = _reply!;
    final item = r.items[i];
    final t = _c.text;
    var insert = item.insert;
    var back = item.caretBack;
    // The call's parentheses are there already.
    if (item.kind == pb.Completion_Kind.FUNCTION && insert.endsWith('()') && r.end < t.length && t[r.end] == '(') {
      insert = insert.substring(0, insert.length - 2);
      back = -1;
    }
    _close();
    final caret = r.start + insert.length - back;
    final text = t.replaceRange(r.start, r.end, insert);
    _set(TextEditingValue(text: text, selection: TextSelection.collapsed(offset: caret)));
    if (item.kind == pb.Completion_Kind.FUNCTION && back == 1) _typing.addCloser(text, caret);
    widget.focusNode.requestFocus();
  }

  void _select(int i) {
    final n = _reply!.items.length;
    setState(() => _selected = i % n);
    if (!_listScroll.hasClients) return;
    final p = _listScroll.position;
    final top = _selected * _row;
    if (top < p.pixels) _listScroll.jumpTo(top);
    if (top + _row > p.pixels + p.viewportDimension) _listScroll.jumpTo(top + _row - p.viewportDimension);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent || !_c.selection.isValid) return KeyEventResult.ignored;
    final v = _c.value;
    if (v.composing.isValid && !v.composing.isCollapsed) return KeyEventResult.ignored;
    final hw = HardwareKeyboard.instance;
    final ctrl = hw.isControlPressed || hw.isMetaPressed, shift = hw.isShiftPressed, alt = hw.isAltPressed;
    final k = e.logicalKey;
    if (alt) return KeyEventResult.ignored;
    if (ctrl) {
      if (k == LogicalKeyboardKey.space || k == LogicalKeyboardKey.keyI) {
        _ask(true);
      } else if (e.physicalKey == PhysicalKeyboardKey.slash || k == LogicalKeyboardKey.slash) {
        _set(sqlToggleComment(v));
      } else if (k == LogicalKeyboardKey.keyZ) {
        _history(shift ? _undo.redo : _undo.undo);
      } else if (k == LogicalKeyboardKey.keyY) {
        _history(_undo.redo);
      } else {
        if (k == LogicalKeyboardKey.enter) _close();
        return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }
    final enter = k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter;
    if (_open && !shift) {
      final r = _reply!;
      if (k == LogicalKeyboardKey.arrowDown) {
        _select(_selected + 1);
      } else if (k == LogicalKeyboardKey.arrowUp) {
        _select(_selected - 1);
      } else if (k == LogicalKeyboardKey.pageDown) {
        _select(math.min(_selected + _visibleRows, r.items.length - 1));
      } else if (k == LogicalKeyboardKey.pageUp) {
        _select(math.max(_selected - _visibleRows, 0));
      } else if (k == LogicalKeyboardKey.escape) {
        _close();
      } else if ((enter || k == LogicalKeyboardKey.tab) && _replyText == v.text && r.items[_selected].insert != v.text.substring(r.start, r.end)) {
        _accept(_selected);
      } else if (enter || k == LogicalKeyboardKey.tab) {
        _close();
        _set(enter ? sqlNewline(v) : sqlIndent(v));
      } else {
        return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }
    if (enter) {
      _set(sqlNewline(v));
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.tab) {
      _set(sqlIndent(v, outdent: shift));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) => OverlayPortal(
    controller: _portal,
    overlayChildBuilder: _list,
    child: Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onKey,
      child: TextField(
        controller: _c,
        focusNode: widget.focusNode,
        scrollController: widget.scrollController,
        undoController: _undo,
        inputFormatters: [_typing],
        maxLines: null,
        expands: true,
        keyboardType: TextInputType.multiline,
        autocorrect: false,
        enableSuggestions: false,
        smartQuotesType: SmartQuotesType.disabled,
        smartDashesType: SmartDashesType.disabled,
        textAlignVertical: TextAlignVertical.top,
        style: HmText.jb(13, height: 1.5),
        decoration: InputDecoration(
          border: InputBorder.none,
          contentPadding: const EdgeInsets.all(12),
          hintText: widget.hint,
          hintStyle: HmText.jb(13, color: HmColors.muted),
        ),
      ),
    ),
  );

  Widget _list(BuildContext context) {
    final r = _reply;
    if (r == null) return const SizedBox.shrink();
    final overlay = Overlay.of(this.context).context.findRenderObject() as RenderBox;
    final size = overlay.size;
    final height = math.min(r.items.length, _visibleRows) * _row + 2;
    final width = math.min(480.0, size.width - 16);
    final below = _caret.bottom + 4 + height <= size.height || _caret.top < size.height / 2;
    return Positioned(
      left: _caret.left.clamp(8.0, math.max(8.0, size.width - width - 8)),
      top: below ? _caret.bottom + 4 : math.max(0.0, _caret.top - height - 4),
      width: width,
      height: below ? math.max(0.0, math.min(height, size.height - _caret.bottom - 4)) : height,
      // Part of the field: a click here does not take the focus away.
      child: TextFieldTapRegion(
        child: Container(
          decoration: BoxDecoration(color: HmColors.surface, border: Border.all(color: HmColors.border), borderRadius: BorderRadius.circular(6)),
          clipBehavior: Clip.antiAlias,
          child: ListView.builder(
            controller: _listScroll,
            padding: EdgeInsets.zero,
            itemExtent: _row,
            itemCount: r.items.length,
            itemBuilder: (_, i) => _CompletionRow(item: r.items[i], selected: i == _selected, onTap: () => _accept(i)),
          ),
        ),
      ),
    );
  }
}

class _CompletionRow extends StatelessWidget {
  const _CompletionRow({required this.item, required this.selected, required this.onTap});

  final pb.Completion item;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final (icon, color) = switch (item.kind) {
      pb.Completion_Kind.TEMPLATE => (Icons.short_text, HmColors.ok),
      pb.Completion_Kind.SCHEMA => (Icons.folder_outlined, HmColors.muted),
      pb.Completion_Kind.DATABASE => (Icons.storage_outlined, HmColors.accent),
      pb.Completion_Kind.TABLE => (Icons.table_chart_outlined, HmColors.accent),
      pb.Completion_Kind.VIEW => (Icons.visibility_outlined, HmColors.accent),
      pb.Completion_Kind.SEQUENCE => (Icons.tag, HmColors.muted),
      pb.Completion_Kind.COLUMN => (Icons.view_column_outlined, HmColors.active),
      pb.Completion_Kind.ALIAS => (Icons.alternate_email, HmColors.accent),
      pb.Completion_Kind.FUNCTION => (Icons.functions, HmColors.purpleLight),
      pb.Completion_Kind.TYPE => (Icons.category_outlined, HmColors.warning),
      _ => (Icons.code, HmColors.muted),
    };
    return Semantics(
      button: true,
      selected: selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            color: selected ? HmColors.tint(HmColors.accent, HmColors.badge) : null,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                Icon(icon, size: 14, color: color),
                const SizedBox(width: 8),
                Expanded(flex: 3, child: Text(item.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: HmText.jb(12))),
                if (item.detail.isNotEmpty) ...[
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: Text(item.detail, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.right, style: HmText.jb(11, color: HmColors.muted)),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
