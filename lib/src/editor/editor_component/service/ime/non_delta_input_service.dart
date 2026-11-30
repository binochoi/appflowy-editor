import 'dart:async';
import 'dart:math';

import 'package:appflowy_editor/appflowy_editor.dart';
import 'package:appflowy_editor/src/editor/editor_component/service/ime/text_diff.dart';
import 'package:appflowy_editor/src/editor/editor_component/service/ime/text_input_service.dart';
import 'package:appflowy_editor/src/editor/util/platform_extension.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

// string from flutter callback
const String _deleteBackwardSelectorName = 'deleteBackward:';

class NonDeltaTextInputService extends TextInputService with TextInputClient {
  NonDeltaTextInputService({
    required super.onInsert,
    required super.onDelete,
    required super.onReplace,
    required super.onNonTextUpdate,
    required super.onPerformAction,
    super.contentInsertionConfiguration,
    super.onFloatingCursor,
    this.onEdge,
  });

  /// Safari on the iPhone moves the caret with the space bar inside the hidden
  /// text field, which only holds the current block. Empty lines are kept
  /// above and below the text there. This is called once for each line the
  /// caret walks up (`up`) or down into them.
  final void Function(bool up)? onEdge;

  bool get _edges => kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  static const int _lines = 50; // empty lines above and below the text

  // Safari moves the caret to wherever the finger points in the field, and
  // starts from where the caret was when the field last moved. So the field
  // is put once, where the caret is when the keyboard comes up, and never
  // moves after that. When the caret walks into an empty line, the text of
  // the new block is put on that line instead. [_shift] is how many lines the
  // text sits below (+) or above (-) the middle. It goes back to the middle
  // once the user types.
  int _shift = 0;
  int _sentShift = 0;
  bool _typed = false; // typed with the text off the middle, not composing
  bool _placed = false;

  String get _top => '\n' * (_lines + _shift);
  String get _bottom => '\n' * (_lines - _shift);

  TextEditingValue _wrap(TextEditingValue value) {
    if (!_edges) return value;
    final pad = _top.length;
    return TextEditingValue(
      text: '$_top${value.text}$_bottom',
      selection: value.selection >> pad,
      composing:
          value.composing.isValid ? value.composing >> pad : value.composing,
    );
  }

  void _send() {
    final value = currentTextEditingValue;
    if (value == null) return;
    _sentShift = _shift;
    _textInputConnection?.setEditingState(_wrap(value));
  }

  @override
  TextRange? composingTextRange;

  @override
  bool get attached => _textInputConnection?.attached ?? false;

  @override
  AutofillScope? get currentAutofillScope => throw UnimplementedError();

  @override
  TextEditingValue? get currentTextEditingValue => _currentTextEditingValue;

  TextEditingValue? _currentTextEditingValue;

  set currentTextEditingValue(TextEditingValue? newValue) {
    _currentTextEditingValue = newValue;
  }

  TextInputConnection? _textInputConnection;

  final String debounceKey = 'updateEditingValue';

  // Changes from the IME are applied one at a time, in the order they arrive.
  // Handlers are asynchronous, so running them side by side lets a later change
  // overtake an earlier one and breaks composing text (e.g. Korean).
  Future<void> _queue = Future.value();
  int _pending = 0;

  // A handler that never finishes must not block typing forever.
  static const Duration _maxWait = Duration(seconds: 1);

  // when using gesture to move cursor on mobile, the floating cursor will be visible
  bool _isFloatingCursorVisible = false;

  @override
  Future<bool> apply(List<TextEditingDelta> deltas) async {
    final formattedDeltas = deltas.map((e) => e.format()).toList();
    bool willApply = true;
    for (final delta in formattedDeltas) {
      _updateComposing(delta);
      if (delta is TextEditingDeltaInsertion) {
        if (!(await onInsert(delta))) willApply = false;
      } else if (delta is TextEditingDeltaDeletion) {
        if (!(await onDelete(delta))) willApply = false;
      } else if (delta is TextEditingDeltaReplacement) {
        if (!(await onReplace(delta))) willApply = false;
      } else if (delta is TextEditingDeltaNonTextUpdate) {
        if (!(await onNonTextUpdate(delta))) willApply = false;
      }
    }

    return willApply;
  }

  @override
  void attach(
    TextEditingValue textEditingValue,
    TextInputConfiguration configuration,
  ) {
    final formattedValue = textEditingValue.format();

    // The document is behind the IME while changes are waiting. Sending it now
    // would overwrite newer text in the IME with older text.
    if (_pending > 1 && attached) {
      return;
    }

    // On Windows, the IME (e.g. Korean / other CJK) owns the editing state
    // while a composing region is active. Pushing `setEditingState` back to the
    // engine mid-composition cancels/forks the composition and corrupts the
    // text (jamo get scrambled / duplicated). The text input connection is
    // already attached at this point, so we simply skip re-attaching while a
    // composition is in progress and let the IME drive the state.
    final composing = composingTextRange;
    if (PlatformExtension.isWindows &&
        composing != null &&
        composing.isValid &&
        !composing.isCollapsed) {
      return;
    }

    if (!formattedValue.isValid() ||
        (currentTextEditingValue == formattedValue && _sentShift == _shift)) {
      return;
    }

    if (_textInputConnection == null ||
        _textInputConnection!.attached == false) {
      _textInputConnection = TextInput.attach(
        this,
        configuration,
      );
    }

    Debounce.cancel(debounceKey);

    _sentShift = _shift;
    _textInputConnection!
      ..setEditingState(_wrap(formattedValue))
      ..show();

    currentTextEditingValue = formattedValue;

    AppFlowyEditorLog.input.debug(
      'attach text editing value: $textEditingValue',
    );
  }

  @override
  void updateEditingValue(TextEditingValue value) {
    if (_edges) {
      final inner = _unwrap(value);
      if (inner == null) return;
      // Not while composing (e.g. Korean): setting the text breaks it. The
      // space bar also ends composing, so that must not count either.
      final composing = inner.composing;
      if (_shift != 0 &&
          inner.text != currentTextEditingValue?.text &&
          !(composing.isValid && !composing.isCollapsed)) {
        _typed = true;
      }
      value = inner;
    }

    // Compensate for a Flutter Windows behavior change: during IME composition
    // (e.g. Korean / other CJK), the engine reports the caret collapsed at the
    // START (left edge) of the composing region. The downstream insert/replace
    // logic assumes the caret sits at the END of the composing text, so without
    // this normalization each new jamo is inserted to the LEFT of the syllable
    // and the text ends up reversed/scrambled (e.g. "ㅕㄴㅇ와" instead of the
    // platform's "와ㅕㄴㅇ").
    value = _normalizeComposingSelection(value);

    if (currentTextEditingValue == value) {
      return;
    }

    if (PlatformExtension.isIOS && _isFloatingCursorVisible) {
      // on iOS, when using gesture to move cursor, this function will be called
      // which may cause the unneeded delta being applied
      // so we ignore the updateEditingValue event when the floating cursor is visible
      AppFlowyEditorLog.editor.debug(
        'ignore updateEditingValue event when the floating cursor is visible',
      );

      return;
    }

    final deltas = getTextEditingDeltas(currentTextEditingValue, value);
    // On mobile, the IME will send a lot of updateEditingValue events, so we
    // need to debounce it to combine them together.
    Debounce.debounce(
      debounceKey,
      PlatformExtension.isMobile
          ? const Duration(milliseconds: 10)
          : Duration.zero,
      () {
        final oldValue = _currentTextEditingValue?.copyWith();
        currentTextEditingValue = value;
        _enqueue(() async {
          final willApply = await apply(deltas);
          if (!willApply) {
            currentTextEditingValue = oldValue;
            _sentShift = _shift;
            _textInputConnection?.setEditingState(_wrap(oldValue!));
          }
        });
      },
    );
  }

  // Takes the empty lines off the value from Safari. Returns null when
  // the caret walked into them; the editor moves up or down then.
  TextEditingValue? _unwrap(TextEditingValue value) {
    final text = value.text;
    final top = _top;
    final bottom = _bottom;
    final pad = top.length;
    final end = text.length - bottom.length;
    if (end < pad || !text.startsWith(top) || !text.endsWith(bottom)) {
      // The lines were edited away; put them back.
      _send();
      return null;
    }
    final at = value.selection;
    final offset = at.baseOffset;
    if (at.isCollapsed && (offset < pad || offset > end)) {
      // How many lines the caret went above (-) or below (+) the text.
      final row = offset < pad ? offset - (_lines + _shift) : offset - end;
      // Safari also puts the caret on the line above when it goes right past
      // the end of the text. So the lines right next to the text do nothing,
      // and it takes two lines to move one.
      final move = row ~/ 2;
      for (var i = 0; i < move.abs(); i++) {
        _shift += move.sign * 2;
        onEdge?.call(move < 0);
      }
      // Put the caret back on the text.
      _send();
      return null;
    }
    // Before the space in front of the text (see format) is its start.
    var selection = at << pad;
    if (selection.isCollapsed && selection.baseOffset < _len) {
      selection = const TextSelection.collapsed(offset: _len);
    }
    return TextEditingValue(
      text: text.substring(pad, end),
      selection: selection,
      composing:
          value.composing.isValid ? value.composing << pad : value.composing,
    );
  }

  void _enqueue(Future<void> Function() task) {
    _pending++;
    _queue = _queue.then((_) async {
      try {
        await task().timeout(_maxWait);
      } on TimeoutException catch (e) {
        AppFlowyEditorLog.input.debug('input handler timed out: $e');
      } catch (e, s) {
        Zone.current.handleUncaughtError(e, s);
      } finally {
        _pending--;
      }
    });
  }

  @override
  void close() {
    _shift = _sentShift = 0;
    _typed = _placed = false;
    keepEditorFocusNotifier.reset();
    currentTextEditingValue = null;
    composingTextRange = null;
    _textInputConnection?.close();
    _textInputConnection = null;
  }

  @override
  void updateCaretPosition(Size size, Matrix4 transform, Rect rect) {
    if (_edges) {
      if (_typed) {
        _typed = false;
        _shift = 0;
        _send();
      }
      if (_placed) return;
      _placed = true;
      // Make the field tall enough to show all the empty lines, so it
      // never scrolls under the finger. Two lines in it are about as tall as
      // a line in the editor, so the caret goes one line for each line the
      // finger goes. A fixed height keeps lines with other letters (e.g.
      // Korean) from being taller than the others.
      final height = rect.height > 0 ? rect.height : 20.0;
      final line = height * 0.75;
      final lift = line * _lines;
      _textInputConnection?.updateStyle(
        TextInputStyle(
          fontSize: height / 1.2,
          lineHeight: line,
          textDirection: TextDirection.ltr,
          textAlign: TextAlign.left,
        ),
      );
      size = Size(size.width, size.height + lift * 2);
      transform = transform.clone()..translateByDouble(0, -lift, 0, 1);
      rect = rect.translate(0, lift);
    }
    _textInputConnection
      ?..setEditableSizeAndTransform(size, transform)
      ..setCaretRect(rect)
      ..setComposingRect(rect.translate(0, rect.height));
  }

  @override
  void clearComposingTextRange() {
    composingTextRange = TextRange.empty;
  }

  @override
  void connectionClosed() {}

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  Future<void> performAction(TextInputAction action) async {
    AppFlowyEditorLog.editor.debug('performAction: $action');

    return onPerformAction(action);
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {
    AppFlowyEditorLog.editor.debug('performPrivateCommand: $action, $data');
  }

  @override
  void removeTextPlaceholder() {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void showToolbar() {}

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {
    switch (point.state) {
      case FloatingCursorDragState.Start:
        _isFloatingCursorVisible = true;
        break;

      case FloatingCursorDragState.Update:
        _isFloatingCursorVisible = true;
        break;

      case FloatingCursorDragState.End:
        _isFloatingCursorVisible = false;
        break;
    }

    onFloatingCursor?.call(point);
  }

  @override
  void didChangeInputControl(
    TextInputControl? oldControl,
    TextInputControl? newControl,
  ) {}

  @override
  void performSelector(String selectorName) {
    AppFlowyEditorLog.editor.debug('performSelector: $selectorName');

    final currentTextEditingValue = this.currentTextEditingValue?.unformat();
    if (currentTextEditingValue == null) {
      return;
    }

    if (selectorName == _deleteBackwardSelectorName) {
      final oldText = currentTextEditingValue.text;
      final selection = currentTextEditingValue.selection;
      final deleteRange = selection.isCollapsed
          ? TextRange(
              start: selection.start - 1,
              end: selection.end,
            )
          : selection;
      final deleteSelection = TextSelection(
        baseOffset: selection.baseOffset - 1,
        extentOffset: selection.extentOffset - 1,
      );

      if (!deleteRange.isValid) {
        return;
      }

      // valid the result
      _enqueue(() async {
        await onDelete(
          TextEditingDeltaDeletion(
            oldText: oldText,
            deletedRange: deleteRange,
            selection: deleteSelection,
            composing: TextRange.empty,
          ),
        );
      });
    }
  }

  @override
  void insertContent(KeyboardInsertedContent content) {
    assert(
      contentInsertionConfiguration?.allowedMimeTypes
              .contains(content.mimeType) ??
          false,
    );
    contentInsertionConfiguration?.onContentInserted.call(content);
  }

  // On Windows the IME reports the caret at the start of the composing region
  // during composition; move it to the end so the rest of the pipeline (which
  // assumes caret-at-end) inserts the composing text in the correct position.
  TextEditingValue _normalizeComposingSelection(TextEditingValue value) {
    if (!PlatformExtension.isWindows) {
      return value;
    }
    final composing = value.composing;
    final selection = value.selection;
    if (composing.isValid &&
        !composing.isCollapsed &&
        selection.isCollapsed &&
        selection.baseOffset == composing.start) {
      return value.copyWith(
        selection: TextSelection.collapsed(offset: composing.end),
      );
    }

    return value;
  }

  void _updateComposing(TextEditingDelta delta) {
    // Keep the composing range exactly as the IME reported it. Keeping the old
    // start made the range cover text that was already committed (e.g. when an
    // Android keyboard commits a Korean syllable and starts the next one in a
    // single update). Sending that wider range back makes Android restart the
    // input method, which breaks the syllable being composed.
    composingTextRange = delta.composing;

    // solve the issue where the Chinese IME doesn't continue deleting after the input content has been deleted.
    if (PlatformExtension.isMacOS &&
        (composingTextRange?.isCollapsed ?? false)) {
      composingTextRange = TextRange.empty;
    }
  }
}

const String _whitespace = ' ';
const int _len = _whitespace.length;

extension on TextEditingValue {
  bool isValid() {
    if (selection.baseOffset < 0 ||
        selection.extentOffset < 0 ||
        selection.baseOffset > text.length ||
        selection.extentOffset > text.length) {
      return false;
    }

    return true;
  }

  // The IME will not report the backspace button if the cursor is at the beginning of the text.
  // Therefore, we need to add a transparent symbol at the start to ensure that we can capture the backspace event.
  TextEditingValue format() {
    final text = _whitespace + this.text;
    final selection = this.selection >> _len;

    TextRange composing = this.composing >> _len;
    final textLength = text.length;

    // check invalid composing
    if (composing.start > textLength || composing.end > textLength) {
      composing = TextRange.empty;
    }

    return TextEditingValue(
      text: text,
      selection: selection,
      composing: composing,
    );
  }

  TextEditingValue unformat() {
    return TextEditingValue(
      text: text << _len,
      selection: selection << _len,
      composing: composing << _len,
    );
  }
}

extension on TextEditingDelta {
  TextEditingDelta format() {
    if (this is TextEditingDeltaInsertion) {
      return (this as TextEditingDeltaInsertion).format();
    } else if (this is TextEditingDeltaDeletion) {
      return (this as TextEditingDeltaDeletion).format();
    } else if (this is TextEditingDeltaReplacement) {
      return (this as TextEditingDeltaReplacement).format();
    } else if (this is TextEditingDeltaNonTextUpdate) {
      return (this as TextEditingDeltaNonTextUpdate).format();
    }
    throw UnimplementedError();
  }
}

extension TextEditingDeltaInsertionExtension on TextEditingDeltaInsertion {
  TextEditingDeltaInsertion format() {
    final startWithSpace = oldText.startsWith(_whitespace);

    return TextEditingDeltaInsertion(
      oldText: startWithSpace ? oldText << _len : oldText,
      textInserted: textInserted,
      insertionOffset:
          startWithSpace ? insertionOffset - _len : insertionOffset,
      selection: startWithSpace ? selection << _len : selection,
      composing: startWithSpace ? composing << _len : composing,
    );
  }
}

extension on TextEditingDeltaDeletion {
  TextEditingDeltaDeletion format() => TextEditingDeltaDeletion(
        oldText: oldText << _len,
        deletedRange: deletedRange << _len,
        selection: selection << _len,
        composing: composing << _len,
      );
}

extension on TextEditingDeltaReplacement {
  TextEditingDeltaReplacement format() => TextEditingDeltaReplacement(
        oldText: oldText << _len,
        replacementText: replacementText,
        replacedRange: replacedRange << _len,
        selection: selection << _len,
        composing: composing << _len,
      );
}

extension on TextEditingDeltaNonTextUpdate {
  TextEditingDeltaNonTextUpdate format() => TextEditingDeltaNonTextUpdate(
        oldText: oldText << _len,
        selection: selection << _len,
        composing: composing << _len,
      );
}

extension on TextSelection {
  TextSelection operator <<(int shiftAmount) => shift(-shiftAmount);

  TextSelection operator >>(int shiftAmount) => shift(shiftAmount);

  TextSelection shift(int shiftAmount) => TextSelection(
        baseOffset: max(0, baseOffset + shiftAmount),
        extentOffset: max(0, extentOffset + shiftAmount),
      );
}

extension on TextRange {
  TextRange operator <<(int shiftAmount) => shift(-shiftAmount);

  TextRange operator >>(int shiftAmount) => shift(shiftAmount);

  TextRange shift(int shiftAmount) => !isValid
      ? this
      : TextRange(
          start: max(0, start + shiftAmount),
          end: max(0, end + shiftAmount),
        );
}

extension on String {
  String operator <<(int shiftAmount) => shift(shiftAmount);

  String shift(int shiftAmount) {
    if (shiftAmount > length) {
      return '';
    }

    return substring(shiftAmount);
  }
}
