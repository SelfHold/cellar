import 'dart:io';

import 'package:cellar/data/rpc/gen/cellar.pbgrpc.dart' as pb;
import 'package:cellar/presentation/grid/result_grid.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() async {
    // The real font: the test font has other line heights.
    final font = File('assets/fonts/JetBrainsMono-Variable.ttf').readAsBytesSync();
    await (FontLoader('JetBrains Mono')..addFont(Future.value(ByteData.sublistView(font)))).load();
  });

  testWidgets('a column name and its type fit the header', (t) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ResultGrid(
            columns: [GridColumn('id', 'integer')],
            rowCount: 1,
            cell: (_, _) => pb.Cell(text: '1'),
          ),
        ),
      ),
    );
    expect(t.takeException(), isNull);
    expect(find.text('integer'), findsOneWidget);
    await t.pump(); // the font notification's frame
  });

  group('selection and paste', () {
    late List<List<String>> data;
    late Map<(int, int), pb.Cell> edits;
    String? clip;

    setUp(() {
      data = [
        ['a', 'b', 'c'],
        ['d', 'e', 'f'],
        ['g', 'h', 'i'],
      ];
      edits = {};
      clip = null;
    });

    Future<void> pumpGrid(WidgetTester t) async {
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clip = (call.arguments as Map)['text'] as String;
        if (call.method == 'Clipboard.getData') return {'text': clip};
        return null;
      });
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ResultGrid(
              columns: [GridColumn('x', 'text'), GridColumn('y', 'text'), GridColumn('z', 'text')],
              rowCount: 3,
              editable: true,
              cell: (r, c) => edits[(r, c)] ?? pb.Cell(text: data[r][c]),
              onEdit: (r, c, v) => edits[(r, c)] = v,
            ),
          ),
        ),
      );
    }

    Future<void> click(WidgetTester t, String text, {LogicalKeyboardKey? hold}) async {
      if (hold != null) await t.sendKeyDownEvent(hold);
      await t.tap(find.text(text));
      if (hold != null) await t.sendKeyUpEvent(hold);
      await t.pump(const Duration(milliseconds: 400)); // past the double-tap window
    }

    Future<void> ctrl(WidgetTester t, LogicalKeyboardKey key) async {
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(key);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pump();
    }

    test('tab-separated text splits into rows and values', () {
      expect(parseTsv('1\t2\r\n3\t4\n'), [
        ['1', '2'],
        ['3', '4'],
      ]);
      expect(parseTsv('x'), [
        ['x'],
      ]);
    });

    testWidgets('Ctrl adds cells in other rows and columns; copy keeps their places', (t) async {
      await pumpGrid(t);
      await click(t, 'a');
      await click(t, 'i', hold: LogicalKeyboardKey.controlLeft);
      await ctrl(t, LogicalKeyboardKey.keyC);
      expect(clip, 'a\t\n\ti');
    });

    testWidgets('Shift selects a block; one pasted value fills every cell', (t) async {
      await pumpGrid(t);
      await click(t, 'b');
      await click(t, 'f', hold: LogicalKeyboardKey.shiftLeft);
      clip = 'z';
      await ctrl(t, LogicalKeyboardKey.keyV);
      expect(edits.keys.toSet(), {(0, 1), (0, 2), (1, 1), (1, 2)});
      expect(edits.values.every((v) => v.text == 'z'), isTrue);
    });

    testWidgets('a pasted block goes in from the selected cell, cut at the edge', (t) async {
      await pumpGrid(t);
      await click(t, 'e');
      clip = '1\t2\t3\n4\t5\t6\n7\t8\t9\n';
      await ctrl(t, LogicalKeyboardKey.keyV);
      expect({for (final e in edits.entries) e.key: e.value.text}, {(1, 1): '1', (1, 2): '2', (2, 1): '4', (2, 2): '5'});
    });

    testWidgets('typing over a selected cell edits it without a double click', (t) async {
      await pumpGrid(t);
      await click(t, 'a');
      await t.sendKeyEvent(LogicalKeyboardKey.keyQ);
      await t.pump();
      await t.enterText(find.byType(TextField), 'qw');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(edits[(0, 0)]?.text, 'qw');
    });
  });
}
