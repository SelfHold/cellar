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
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ResultGrid(columns: [GridColumn('id', 'integer')], rowCount: 1, cell: (_, _) => pb.Cell(text: '1')),
      ),
    ));
    expect(t.takeException(), isNull);
    expect(find.text('integer'), findsOneWidget);
    await t.pump(); // the font notification's frame
  });
}
