// Runs only in a browser: flutter test --platform chrome <this file>
@TestOn('browser')
library;

import 'package:appflowy_editor/appflowy_editor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../new/infra/testable_editor.dart';

// Acts like Safari on the iPhone moving the caret with the space bar.
void main() {
  final iphone = TargetPlatformVariant.only(TargetPlatform.iOS);

  // What the editor last put in the hidden text field.
  String field(WidgetTester tester) =>
      tester.testTextInput.editingState!['text'] as String;

  // Empty lines above the text in the field.
  int above(WidgetTester tester) =>
      field(tester).length -
      field(tester).replaceFirst(RegExp('^\n+'), '').length;

  // Where the text ends in the field.
  int end(WidgetTester tester) =>
      field(tester).replaceFirst(RegExp('\n+\$'), '').length;

  // Safari moved the caret to [offset] in the field.
  Future<void> caret(TestableEditor editor, int offset) async {
    final input = editor.ime.imeInput as TextInputClient;
    input.updateEditingValue(
      TextEditingValue(
        text: field(editor.tester),
        selection: TextSelection.collapsed(offset: offset),
      ),
    );
    await editor.tester.pumpAndSettle();
  }

  // Safari moved the caret [rows] empty lines below (+) or above (-) the text.
  Future<void> rows(TestableEditor editor, int rows) => caret(
        editor,
        rows < 0 ? above(editor.tester) + rows : end(editor.tester) + rows,
      );

  // Safari typed [text] where the caret is.
  Future<void> type(
    TestableEditor editor,
    String text, {
    bool compose = false,
  }) async {
    final input = editor.ime.imeInput as TextInputClient;
    final old = field(editor.tester);
    final at = above(editor.tester) + 1 + editor.selection!.start.offset;
    input.updateEditingValue(
      TextEditingValue(
        text: old.substring(0, at) + text + old.substring(at),
        selection: TextSelection.collapsed(offset: at + text.length),
        composing: compose
            ? TextRange(start: at, end: at + text.length)
            : TextRange.empty,
      ),
    );
    await editor.tester.pumpAndSettle();
  }

  Future<TestableEditor> start(WidgetTester tester, int path, int at) async {
    final editor = tester.editor
      ..addParagraph(initialText: 'first line')
      ..addParagraph(initialText: 'second line')
      ..addParagraph(initialText: 'third line')
      ..addParagraph(initialText: 'fourth line');
    await editor.startTesting();
    await editor.updateSelection(
      Selection.collapsed(Position(path: [path], offset: at)),
    );
    return editor;
  }

  Selection at(int path, [int offset = 0]) =>
      Selection.collapsed(Position(path: [path], offset: offset));

  testWidgets(
    'two lines down goes to the next block',
    (tester) async {
      final editor = await start(tester, 1, 3);
      await rows(editor, 2);
      expect(editor.selection!.start.path, [2]);
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'two lines up goes to the previous block',
    (tester) async {
      final editor = await start(tester, 1, 3);
      await rows(editor, -2);
      expect(editor.selection!.start.path, [0]);
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'one line does nothing and puts the caret back on the text',
    (tester) async {
      final editor = await start(tester, 1, 3);
      final before = field(tester);
      for (final r in [1, -1]) {
        await rows(editor, r);
        expect(editor.selection, at(1, 3));
        expect(field(tester), before);
        expect(
          tester.testTextInput.editingState!['selectionBase'],
          above(tester) + 4,
        );
      }
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'going right past the end stays on the line',
    (tester) async {
      final editor = await start(tester, 1, 'second line'.length);
      // Safari puts the caret on the line above then.
      await caret(editor, above(tester) - 1);
      expect(editor.selection, at(1, 'second line'.length));
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'one drag goes across several blocks',
    (tester) async {
      final editor = await start(tester, 0, 2);
      await rows(editor, 4);
      expect(editor.selection!.start.path, [2]);
      // The new block is put where the finger is, so the drag goes on from
      // there.
      await rows(editor, 2);
      expect(editor.selection!.start.path, [3]);
      await rows(editor, -6);
      expect(editor.selection!.start.path, [0]);
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'the new block is put on the line the caret walked to',
    (tester) async {
      final editor = await start(tester, 1, 3);
      final middle = above(tester);
      await rows(editor, 2);
      expect(above(tester), middle + 2);
      expect(field(tester).trim(), 'third line');
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'typing puts the text back in the middle',
    (tester) async {
      final editor = await start(tester, 1, 3);
      final middle = above(tester);
      await rows(editor, 2);
      final offset = editor.selection!.start.offset;
      await type(editor, 'X');
      final text = 'third line'.replaceRange(offset, offset, 'X');
      expect(editor.document.nodeAtPath([2])!.delta!.toPlainText(), text);
      expect(above(tester), middle);
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'composing (e.g. Korean) does not move the text',
    (tester) async {
      final editor = await start(tester, 1, 3);
      final middle = above(tester);
      await rows(editor, 2);
      await type(editor, '가', compose: true);
      expect(above(tester), middle + 2);
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'up from the first block goes to its start, like the arrow key',
    (tester) async {
      final editor = await start(tester, 0, 3);
      await rows(editor, -2);
      expect(editor.selection, at(0));
      await editor.dispose();
    },
    variant: iphone,
  );

  testWidgets(
    'moving inside the text stays in the same block',
    (tester) async {
      final editor = await start(tester, 1, 0);
      await caret(editor, above(tester) + 1 + 5);
      expect(editor.selection, at(1, 5));
      // Before the space in front of the text is the start.
      await caret(editor, above(tester));
      expect(editor.selection, at(1));
      await editor.dispose();
    },
    variant: iphone,
  );
}
