import 'package:flutter/services.dart';

const _pairs = {'(': ')', '[': ']', '{': '}', "'": "'", '"': '"', '`': '`'};
const _quotes = {"'", '"', '`'};
final _wordChar = RegExp(r'[\p{L}\p{N}_$]', unicode: true);

/// Whether [offset] is inside a string, quoted identifier or comment.
bool insideLiteral(String s, int offset) {
  final dollar = RegExp(r'\$([A-Za-z_][A-Za-z0-9_]*)?\$');
  var i = 0;
  while (i < offset) {
    final c = s[i];
    String? close;
    var from = i + 1;
    if (c == "'" || c == '"') {
      close = c;
    } else if (s.startsWith('--', i)) {
      close = '\n';
    } else if (s.startsWith('/*', i)) {
      close = '*/';
      from = i + 2;
    } else if (c == r'$') {
      close = dollar.matchAsPrefix(s, i)?.group(0);
      from = i + (close?.length ?? 1);
    }
    if (close == null) {
      i++;
      continue;
    }
    final e = s.indexOf(close, from);
    // A line comment still goes on right before its line break.
    if (e < 0 || offset < e + close.length) return true;
    i = e + close.length;
  }
  return false;
}

/// Typing as in VS Code: a quote or bracket wraps the selection, opens
/// together with its closing one, steps over a closing one it added, and
/// Backspace removes an empty pair.
class SqlTypingFormatter extends TextInputFormatter {
  /// Passes edits through as they are (undo, redo, the editor's own edits).
  bool bypass = false;

  /// Offsets of the closing characters added here and not typed over yet.
  final _closers = <int>[];
  String _text = '';

  /// Marks the closing character at [offset] of [text] as added here.
  void addCloser(String text, int offset) {
    if (text != _text) _closers.clear();
    _text = text;
    _closers.add(offset);
  }

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    if (oldValue.text != _text) _closers.clear();
    final r = bypass || newValue.composing.isValid ? newValue : _type(oldValue, newValue);
    _track(oldValue.text, r);
    return r;
  }

  TextEditingValue _type(TextEditingValue old, TextEditingValue now) {
    final sel = old.selection;
    if (!sel.isValid || !now.selection.isValid || !now.selection.isCollapsed) return now;
    final t = old.text;
    final caret = now.selection.baseOffset;

    // Backspace in an empty pair.
    if (sel.isCollapsed && now.text.length == t.length - 1 && caret == sel.start - 1 && _closers.contains(sel.start) && _pairs[t[caret]] == t[sel.start] && now.text == t.replaceRange(caret, sel.start, '')) {
      return TextEditingValue(text: t.replaceRange(caret, sel.start + 1, ''), selection: TextSelection.collapsed(offset: caret));
    }

    // One character typed over the selection or at the caret.
    if (caret != sel.start + 1 || now.text.length != t.length - (sel.end - sel.start) + 1) return now;
    final c = now.text[sel.start];
    if (now.text != t.replaceRange(sel.start, sel.end, c)) return now;
    final close = _pairs[c];

    if (!sel.isCollapsed) {
      final inner = sel.textInside(t);
      // A selected quote is replaced, so one kind can be changed to another.
      if (close == null || _quotes.contains(c) && _quotes.contains(inner)) return now;
      return TextEditingValue(
        text: t.replaceRange(sel.start, sel.end, '$c$inner$close'),
        selection: TextSelection(baseOffset: sel.baseOffset + 1, extentOffset: sel.extentOffset + 1),
      );
    }
    final at = sel.start;
    if (at < t.length && t[at] == c && _closers.contains(at)) {
      _closers.remove(at);
      return old.copyWith(selection: TextSelection.collapsed(offset: at + 1), composing: TextRange.empty);
    }
    if (close == null) return now;
    final next = at < t.length ? t[at] : ' ';
    if (!' \t\r\n)]};,'.contains(next)) return now;
    if (_quotes.contains(c) && at > 0 && (_wordChar.hasMatch(t[at - 1]) && !_stringPrefix(t, at) || t[at - 1] == c)) return now;
    if (insideLiteral(t, at)) return now;
    _pending = at + 1;
    return TextEditingValue(text: t.replaceRange(at, at, '$c$close'), selection: TextSelection.collapsed(offset: at + 1));
  }

  int? _pending;

  /// E'...', B'...', X'...' and N'...' strings.
  bool _stringPrefix(String t, int at) => 'eEbBxXnN'.contains(t[at - 1]) && (at < 2 || !_wordChar.hasMatch(t[at - 2]));

  /// Moves the closers along with an edit; those the caret left are
  /// ordinary text from then on.
  void _track(String before, TextEditingValue now) {
    final after = now.text;
    if (before != after) {
      var head = 0;
      while (head < before.length && head < after.length && before[head] == after[head]) {
        head++;
      }
      var tail = 0;
      while (tail < before.length - head && tail < after.length - head && before[before.length - 1 - tail] == after[after.length - 1 - tail]) {
        tail++;
      }
      // Typing the same character in front of a closer: the edit is where
      // the caret is, not where the texts start to differ.
      final grown = after.length - before.length;
      if (grown > 0 && now.selection.isCollapsed) {
        final from = now.selection.baseOffset - grown;
        if (from >= 0 && from < head) {
          head = from;
          tail = before.length - from;
        }
      }
      for (var i = _closers.length - 1; i >= 0; i--) {
        if (_closers[i] >= before.length - tail) {
          _closers[i] += grown;
        } else if (_closers[i] >= head) {
          _closers.removeAt(i);
        }
      }
    }
    final p = _pending;
    _pending = null;
    if (p != null) {
      _closers
        ..remove(p)
        ..add(p);
    }
    final caret = now.selection.isValid ? now.selection.baseOffset : 0;
    final line = after.indexOf('\n', caret.clamp(0, after.length));
    _closers.removeWhere((x) => x < caret || x >= after.length || line >= 0 && x > line);
    _text = after;
  }
}

const _tab = '  ';

int _lineStart(String t, int offset) => offset == 0 ? 0 : t.lastIndexOf('\n', offset - 1) + 1;

/// Enter: the new line keeps the indentation; between brackets it opens an
/// indented line of its own.
TextEditingValue sqlNewline(TextEditingValue v) {
  final t = v.text, s = v.selection;
  final line = t.substring(_lineStart(t, s.start), s.start);
  final indent = RegExp(r'^[ \t]*').stringMatch(line)!;
  final open = line.trimRight();
  var add = '\n$indent', back = 0;
  if ((open.endsWith('(') || open.endsWith('[')) && !insideLiteral(t, s.start)) {
    add = '\n$indent$_tab';
    if (s.end < t.length && ')]'.contains(t[s.end])) {
      add += '\n$indent';
      back = indent.length + 1;
    }
  }
  return TextEditingValue(text: t.replaceRange(s.start, s.end, add), selection: TextSelection.collapsed(offset: s.start + add.length - back));
}

/// Tab and Shift+Tab: indents at the caret, or every selected line.
TextEditingValue sqlIndent(TextEditingValue v, {bool outdent = false}) {
  final s = v.selection;
  if (!outdent && !s.textInside(v.text).contains('\n')) {
    return TextEditingValue(text: v.text.replaceRange(s.start, s.end, _tab), selection: TextSelection.collapsed(offset: s.start + _tab.length));
  }
  return _editLines(v, (lines) => [
    for (final l in lines)
      if (!outdent) l.isEmpty ? l : _tab + l else l.replaceFirst(RegExp(r'^(\t| {1,2})'), ''),
  ]);
}

/// Ctrl+/: comments the selected lines out, or in when all of them are.
TextEditingValue sqlToggleComment(TextEditingValue v) => _editLines(v, (lines) {
  final full = lines.where((l) => l.trim().isNotEmpty);
  if (full.isEmpty) return [for (final l in lines) '$l-- '];
  if (full.every((l) => l.trimLeft().startsWith('--'))) {
    return [for (final l in lines) l.replaceFirst(RegExp(r'-- ?'), '')];
  }
  final at = full.map((l) => l.length - l.trimLeft().length).reduce((a, b) => a < b ? a : b);
  return [
    for (final l in lines)
      if (l.trim().isEmpty) l else '${l.substring(0, at)}-- ${l.substring(at)}',
  ];
});

TextEditingValue _editLines(TextEditingValue v, List<String> Function(List<String>) edit) {
  final t = v.text, s = v.selection;
  final from = _lineStart(t, s.start);
  // A selection that ends at a line's start does not include that line.
  final last = s.end > s.start && t[s.end - 1] == '\n' ? s.end - 1 : s.end;
  var to = t.indexOf('\n', last);
  if (to < 0) to = t.length;
  final before = t.substring(from, to).split('\n');
  final after = edit(before);
  // An offset keeps its distance to the end of its line.
  int move(int off) {
    var a = from, b = from;
    for (var i = 0; i < before.length; i++) {
      if (off <= a + before[i].length) {
        // The line's start stays in a selection.
        if (off == a && !s.isCollapsed) return b;
        final x = b + after[i].length - (a + before[i].length - off);
        return x < b ? b : x;
      }
      a += before[i].length + 1;
      b += after[i].length + 1;
    }
    return off + b - a;
  }

  return TextEditingValue(
    text: t.replaceRange(from, to, after.join('\n')),
    selection: TextSelection(baseOffset: move(s.baseOffset), extentOffset: move(s.extentOffset)),
  );
}
