import 'package:cellar/data/rpc/gen/cellar.pbgrpc.dart' as pb;
import 'package:cellar/presentation/workspace/sql_editing.dart';
import 'package:cellar/presentation/workspace/sql_editor.dart';
import 'package:cellar/presentation/workspace/sql_highlight.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// "|" is the caret; "[" and "]" would clash with SQL, so a selection is
/// between two "|".
TextEditingValue val(String s) {
  final a = s.indexOf('|'), b = s.lastIndexOf('|');
  return TextEditingValue(
    text: s.replaceAll('|', ''),
    selection: TextSelection(baseOffset: a, extentOffset: a == b ? a : b - 1),
  );
}

String show(TextEditingValue v) {
  final s = v.selection;
  final t = v.text;
  return s.isCollapsed ? t.replaceRange(s.start, s.start, '|') : '${t.substring(0, s.start)}|${s.textInside(t)}|${t.substring(s.end)}';
}

/// Types [keys] ("<" is Backspace) into [from].
String type(String from, String keys) {
  final f = SqlTypingFormatter();
  var v = val(from);
  for (final k in keys.split('')) {
    final s = v.selection;
    final start = k == '<' && s.isCollapsed ? s.start - 1 : s.start;
    final ins = k == '<' ? '' : k;
    v = f.formatEditUpdate(
      v,
      TextEditingValue(
        text: v.text.replaceRange(start, s.end, ins),
        selection: TextSelection.collapsed(offset: start + ins.length),
      ),
    );
  }
  return show(v);
}

void main() {
  test('a quote or bracket wraps the selection', () {
    expect(type('select |word| from t', '"'), 'select "|word|" from t');
    expect(type('select |word| from t', "'"), "select '|word|' from t");
    expect(type('select |a + b| from t', '('), 'select (|a + b|) from t');
    expect(type('|x|', '"('), '"(|x|)"');
    expect(type('select |word| from t', 'x'), 'select x| from t');
    expect(type("select |'|a'", '"'), "select \"|a'");
  });

  test('pairs close, are stepped over and removed', () {
    expect(type('|', '('), '(|)');
    expect(type('|', '(a)'), '(a)|');
    expect(type('|', '(())'), '(())|');
    expect(type('|', "'a'"), "'a'|");
    expect(type('|', '(<'), '|');
    expect(type('|', '("<<'), '|');
    expect(type('(|)', ')'), '()|)'); // not added by the editor
    expect(type('|abc', '('), '(|abc');
    expect(type("it|", "'"), "it'|");
    expect(type("E|", "'"), "E'|'");
    expect(type("'it|'", '('), "'it(|'");
    expect(type('-- it |', "'"), "-- it '|");
  });

  test('Enter, Tab and comments', () {
    expect(show(sqlNewline(val('  a|'))), '  a\n  |');
    expect(show(sqlNewline(val('f(|)'))), 'f(\n  |\n)');
    expect(show(sqlIndent(val('a|b'))), 'a  |b');
    expect(show(sqlIndent(val('|a\nb|'))), '|  a\n  b|');
    expect(show(sqlIndent(val('  a|'), outdent: true)), 'a|');
    expect(show(sqlIndent(val('|  a\n  b\n|c'), outdent: true)), '|a\nb\n|c');
    expect(show(sqlToggleComment(val('  a|\nb'))), '  -- a|\nb');
    expect(show(sqlToggleComment(val('  -- a|\nb'))), '  a|\nb');
    expect(show(sqlToggleComment(val('|a\nb|'))), '|-- a\n-- b|');
  });

  group('editor', () {
    late SqlController c;
    late FocusNode focus;
    final asked = <String>[];

    Future<void> pump(WidgetTester t, String text) async {
      asked.clear();
      c = SqlController(text: text);
      focus = FocusNode();
      addTearDown(c.dispose);
      addTearDown(focus.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SqlEditor(
              controller: c,
              focusNode: focus,
              complete: (sql, at, explicit) async {
                asked.add(sql.substring(0, at));
                return pb.CompleteReply(
                  start: sql.lastIndexOf(' ', at - 1) + 1,
                  end: at,
                  items: [
                    pb.Completion(kind: pb.Completion_Kind.TABLE, label: 'orders', insert: 'orders'),
                    pb.Completion(kind: pb.Completion_Kind.FUNCTION, label: 'now', detail: '()', insert: 'now()', caretBack: 1),
                  ],
                );
              },
            ),
          ),
        ),
      );
      focus.requestFocus();
      await t.pump();
      c.selection = TextSelection.collapsed(offset: text.length);
      await t.pump(const Duration(seconds: 1));
    }

    Future<void> typeKey(WidgetTester t, String ch) async {
      final v = t.testTextInput.editingState!;
      final text = v['text'] as String, a = v['selectionBase'] as int, b = v['selectionExtent'] as int;
      t.testTextInput.updateEditingValue(
        TextEditingValue(
          text: text.replaceRange(a, b, ch),
          selection: TextSelection.collapsed(offset: a + ch.length),
        ),
      );
      await t.pump();
      await t.pump();
      await t.pump();
    }

    testWidgets('suggests while typing and accepts with Enter', (t) async {
      await pump(t, 'select * from ');
      await typeKey(t, 'o');
      expect(asked, ['select * from o']);
      expect(find.text('orders'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      expect(show(c.value), 'select * from orders|');
      expect(find.text('now'), findsNothing);
      // Closed: Enter is a new line again.
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(c.text, 'select * from orders\n');
    });

    testWidgets('a hyphen asks too: database names have them', (t) async {
      await pump(t, 'drop database "currency');
      await typeKey(t, '-');
      expect(asked, ['drop database "currency-']);
    });

    testWidgets('arrows choose, Tab accepts, the caret goes into the call', (t) async {
      await pump(t, 'select ');
      await typeKey(t, 'n');
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pump();
      expect(show(c.value), 'select now(|)');
      await typeKey(t, ')');
      expect(show(c.value), 'select now()|');
    });

    testWidgets('Escape closes, Ctrl+Space opens, a click accepts', (t) async {
      await pump(t, 'select ');
      await t.sendKeyDownEvent(LogicalKeyboardKey.control);
      await t.sendKeyEvent(LogicalKeyboardKey.space);
      await t.sendKeyUpEvent(LogicalKeyboardKey.control);
      await t.pump();
      await t.pump();
      expect(find.text('orders'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(find.text('orders'), findsNothing);
      await typeKey(t, 'o');
      await t.tap(find.text('orders'));
      await t.pump();
      expect(c.text, 'select orders');
      expect(focus.hasFocus, isTrue);
    });

    testWidgets('wraps the selection in the field; undo does not add quotes', (t) async {
      await pump(t, 'select word');
      c.selection = const TextSelection(baseOffset: 7, extentOffset: 11);
      await t.pump(const Duration(seconds: 1));
      await typeKey(t, '"');
      expect(show(c.value), 'select "|word|"');
      await t.pump(const Duration(seconds: 1));
      await t.sendKeyDownEvent(LogicalKeyboardKey.control);
      await t.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await t.sendKeyUpEvent(LogicalKeyboardKey.control);
      await t.pump(const Duration(seconds: 1));
      expect(c.text, 'select word');
    });

    testWidgets('fits a phone', (t) async {
      t.view.physicalSize = const Size(360, 640);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await pump(t, 'select * from a_rather_long_table_name where ');
      await typeKey(t, 'o');
      expect(find.text('orders'), findsOneWidget);
      expect(t.getRect(find.byType(ListView)).right, lessThanOrEqualTo(360));
      expect(t.takeException(), isNull);
    });
  });

  // The WHERE field of a table tab: a plain field with the same formatter.
  testWidgets('a plain field with the formatter pairs quotes and wraps the selection', (t) async {
    final c = TextEditingController(text: 'name = word');
    addTearDown(c.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TextField(controller: c, inputFormatters: [SqlTypingFormatter()]),
        ),
      ),
    );
    await t.tap(find.byType(TextField));
    await t.pump();
    Future<void> typeKey(String ch) async {
      final v = c.value;
      t.testTextInput.updateEditingValue(
        TextEditingValue(
          text: v.text.replaceRange(v.selection.start, v.selection.end, ch),
          selection: TextSelection.collapsed(offset: v.selection.start + ch.length),
        ),
      );
      await t.pump();
    }

    c.selection = const TextSelection(baseOffset: 7, extentOffset: 11);
    await t.pump();
    await typeKey("'");
    expect(show(c.value), "name = '|word|'");
    c.selection = TextSelection.collapsed(offset: c.text.length);
    await t.pump();
    await typeKey(' and x = ');
    await typeKey("'");
    expect(show(c.value), "name = 'word' and x = '|'");
  });
}
