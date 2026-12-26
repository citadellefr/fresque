import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
// material_ui has its own Theme, blind to the one of an app that still
// imports material.dart: move to it along with the apps.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'board.dart';
import 'clipboard.dart';
import 'controller.dart';
import 'element.dart';
import 'geometry.dart';
import 'render.dart';
import 'session.dart';
import 'shapes.dart';

/// The board of [controller]'s session, drawn and edited with its tool.
///
/// Mouse, touch and stylus: one finger or the pen uses the tool, two fingers
/// pan and zoom, the wheel pans (zooms with Ctrl), the middle button or Space
/// pans, Ctrl with `+`, `-` or `0` zooms. Once a stylus has been seen, fingers
/// only pan, and its eraser end erases. Drawing with Ctrl held turns the
/// stroke into the simple shape it stands for, and the corners of the
/// selection resize it, as a whole when it is several elements. Ctrl with
/// `C`, `X` and `V` copies, cuts and pastes the selection; in a browser,
/// `V` also pastes the picture the clipboard holds.
class BoardView extends StatefulWidget {
  const BoardView({
    required this.controller,
    this.accentColor,
    this.gridColor,
    this.onImageError,
    super.key,
  });

  final BoardController controller;

  /// Selection and cursors of the others; the theme's primary colour if null.
  final Color? accentColor;

  /// Dots every 24 units; the theme's outline colour if null.
  final Color? gridColor;

  /// Told why a pasted picture could not be put on the board.
  final void Function(FormatException error)? onImageError;

  @override
  State<BoardView> createState() => _BoardViewState();
}

class _Interaction extends ChangeNotifier {
  BoardElement? draft;
  Set<String> lifted = const {};
  Offset shift = Offset.zero;
  Set<String> erasing = const {};
  Rect? marquee;
  String? editing;
  List<BoardElement> resized = const [];

  final hidden = ValueNotifier<Set<String>>(const {});

  void changed() {
    final next = {...lifted, ...erasing, ?editing, for (final e in resized) e.id};
    if (!_sameSet(next, hidden.value)) hidden.value = next;
    notifyListeners();
  }

  @override
  void dispose() {
    hidden.dispose();
    super.dispose();
  }
}

bool _sameSet(Set<String> a, Set<String> b) => a.length == b.length && a.containsAll(b);

bool get _commandPressed {
  final keyboard = HardwareKeyboard.instance;
  return keyboard.isControlPressed || keyboard.isMetaPressed;
}

/// The selection when its corners can be dragged: nothing on a board that is
/// only read, and nothing when all it spans is a dot.
List<BoardElement> _resizable(BoardController controller) {
  if (controller.session.readOnly) return const [];
  final selected = controller.selected;
  return selected.isEmpty || _span(selected).longestSide == 0 ? const [] : selected;
}

/// What the boxes of [elements] span together.
Rect _span(Iterable<BoardElement> elements) =>
    elements.map((e) => e.box).reduce((a, b) => a.expandToInclude(b));

/// The frame drawn around selected elements.
Rect _frame(Iterable<BoardElement> elements, double scale) =>
    elements.map((e) => e.bounds).reduce((a, b) => a.expandToInclude(b)).inflate(4 / scale);

/// Top left, top right, bottom right, bottom left.
List<Offset> _corners(Rect r) => [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft];

class _TextEditing {
  _TextEditing(this.element, {required this.isNew})
    : text = TextEditingController(text: element.text);

  final BoardElement element;
  final bool isNew;
  final TextEditingController text;
  final focus = FocusNode();

  void dispose() {
    text.dispose();
    focus.dispose();
  }
}

class _BoardViewState extends State<BoardView> {
  final _scene = Scene();
  final _interaction = _Interaction();
  final _focus = FocusNode();
  final _touches = <int, Offset>{};
  final _labels = <String, TextPainter>{};
  final _hoveredCorner = ValueNotifier<int?>(null);
  _Gesture? _gesture;
  int? _gesturePointer;
  var _pinching = false;
  var _stylus = false;
  var _space = false;
  var _panZoomScale = 1.0;
  var _fitted = false;
  var _size = Size.zero;
  _TextEditing? _editing;
  StreamSubscription<BoardPeer>? _edits;
  void Function()? _unwatchClipboard;
  String? _followed;
  String? _lastTapId;
  DateTime _lastTapAt = DateTime(0);

  /// Where the mouse is over the board, if it is.
  Offset? _pointer;

  BoardController get controller => widget.controller;

  BoardSession get session => controller.session;

  Board get board => session.board;

  double get tolerance => 6 / controller.scale;

  @override
  void initState() {
    super.initState();
    session.addListener(_fitOnce);
    board.addListener(_boardChanged);
    controller.addListener(_followChanged);
    _edits = session.edits.listen(_edited);
    _unwatchClipboard = watchClipboard(onCopy: _copied, onPaste: _pasted);
  }

  @override
  void didUpdateWidget(BoardView old) {
    super.didUpdateWidget(old);
    if (old.controller != controller) {
      old.controller.removeListener(_followChanged);
      controller.addListener(_followChanged);
    }
    if (old.controller.session != session) {
      old.controller.session.removeListener(_fitOnce);
      old.controller.session.board.removeListener(_boardChanged);
      unawaited(_edits?.cancel());
      session.addListener(_fitOnce);
      board.addListener(_boardChanged);
      _edits = session.edits.listen(_edited);
      _fitted = false;
    }
  }

  @override
  void dispose() {
    session.removeListener(_fitOnce);
    board.removeListener(_boardChanged);
    controller.removeListener(_followChanged);
    unawaited(_edits?.cancel());
    _unwatchClipboard?.call();
    _editing?.dispose();
    _scene.dispose();
    _interaction.dispose();
    _focus.dispose();
    _hoveredCorner.dispose();
    for (final label in _labels.values) {
      label.dispose();
    }
    super.dispose();
  }

  /// Frames the board once, when it first arrives.
  void _fitOnce() {
    if (_fitted || session.status != BoardStatus.online || _size.isEmpty) return;
    _fitted = true;
    controller.fit(_size);
  }

  void _edited(BoardPeer peer) {
    final area = peer.lastEdit;
    if (area != null && peer.id == controller.following) controller.reveal(area, _size);
  }

  /// Brings the peer just followed into view: where they last edited, or else
  /// their pointer.
  void _followChanged() {
    final id = controller.following;
    if (id == _followed) return;
    _followed = id;
    for (final peer in session.peers.where((peer) => peer.id == id)) {
      final cursor = peer.cursor;
      final area = peer.lastEdit ?? (cursor == null ? null : cursor & Size.zero);
      if (area != null) {
        controller.reveal(area, _size);
        return;
      }
    }
  }

  void _boardChanged() {
    final selection = controller.selection;
    if (selection.isNotEmpty && selection.any((id) => board[id] == null)) {
      controller.select(selection.where((id) => board[id] != null));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = widget.accentColor ?? theme.colorScheme.primary;
    return LayoutBuilder(
      builder: (context, constraints) {
        _size = constraints.biggest;
        if (!_fitted) {
          // not while laying out: fitting notifies the controller's listeners
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _fitOnce();
          });
        }
        return Focus(
          focusNode: _focus,
          autofocus: true,
          onKeyEvent: _key,
          child: ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ListenableBuilder(
                  listenable: Listenable.merge([controller, _hoveredCorner]),
                  builder: (context, child) => MouseRegion(
                    cursor: _cursor(),
                    onExit: (_) {
                      _pointer = null;
                      session.moveCursor(null);
                    },
                    child: child,
                  ),
                  child: Listener(
                    onPointerDown: _down,
                    onPointerMove: _move,
                    onPointerHover: _hover,
                    onPointerUp: _up,
                    onPointerCancel: (e) => _up(e, cancelled: true),
                    onPointerSignal: _signal,
                    onPointerPanZoomStart: (_) => _panZoomScale = 1,
                    onPointerPanZoomUpdate: _panZoom,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        RepaintBoundary(
                          child: CustomPaint(
                            painter: _ScenePainter(
                              scene: _scene,
                              board: board,
                              controller: controller,
                              hidden: _interaction.hidden,
                              grid: widget.gridColor ?? theme.colorScheme.outlineVariant,
                            ),
                          ),
                        ),
                        RepaintBoundary(
                          child: CustomPaint(
                            painter: _OverlayPainter(
                              scene: _scene,
                              session: session,
                              controller: controller,
                              interaction: _interaction,
                              accent: accent,
                              labels: _labels,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (_editing case final editing?)
                  ListenableBuilder(
                    listenable: controller,
                    builder: (context, _) => _textField(editing),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  MouseCursor _cursor() {
    if (_space) return SystemMouseCursors.grab;
    if (controller.tool == BoardTool.select && _resizable(controller).isNotEmpty) {
      switch (_hoveredCorner.value) {
        case 0 || 2:
          return SystemMouseCursors.resizeUpLeftDownRight;
        case 1 || 3:
          return SystemMouseCursors.resizeUpRightDownLeft;
      }
    }
    return switch (controller.tool) {
      BoardTool.select => SystemMouseCursors.basic,
      BoardTool.hand => SystemMouseCursors.grab,
      BoardTool.text => SystemMouseCursors.text,
      _ => session.readOnly ? SystemMouseCursors.basic : SystemMouseCursors.precise,
    };
  }

  Widget _textField(_TextEditing editing) {
    final e = editing.element;
    final position = controller.toScreen(Offset(e.x, e.y));
    return Positioned(
      left: position.dx,
      top: position.dy,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: 24,
          maxWidth: math.max(24, _size.width - position.dx),
        ),
        child: IntrinsicWidth(
          child: MediaQuery.withNoTextScaling(
            child: TextField(
              controller: editing.text,
              focusNode: editing.focus,
              maxLines: null,
              style: textStyle(e.color, e.fontSize * controller.scale),
              cursorColor: Color(e.color),
              decoration: const InputDecoration.collapsed(hintText: ''),
              onTapOutside: (_) => _commitText(),
            ),
          ),
        ),
      ),
    );
  }

  void _openText(BoardElement element, {required bool isNew}) {
    _commitText();
    final editing = _TextEditing(element, isNew: isNew);
    setState(() => _editing = editing);
    // autofocus would not take the focus from the board
    editing.focus.requestFocus();
    _interaction
      ..editing = element.id
      ..changed();
  }

  void _commitText() {
    final editing = _editing;
    if (editing == null) return;
    setState(() => _editing = null);
    _interaction
      ..editing = null
      ..changed();
    final e = editing.element;
    final text = editing.text.text.trimRight();
    editing.dispose();
    if (text.isEmpty) {
      if (!editing.isNew) session.apply(delete: [e.id]);
    } else if (text != e.text) {
      final measured = e.copyWith(text: text);
      final painter = textPainter(measured);
      session.apply(
        put: [
          measured.copyWith(
            width: painter.width,
            height: painter.height,
            z: editing.isNew ? board.topZ + 1 : e.z,
          ),
        ],
      );
      painter.dispose();
    }
    _focus.requestFocus();
  }

  void _down(PointerDownEvent e) {
    if (_editing != null) {
      _commitText();
      return;
    }
    _focus.requestFocus();
    if (e.kind == PointerDeviceKind.stylus || e.kind == PointerDeviceKind.invertedStylus) {
      _stylus = true;
    }
    if (e.kind == PointerDeviceKind.touch) {
      _touches[e.pointer] = e.localPosition;
      if (_touches.length == 2 && !_pinching) {
        _gesture?.cancel();
        _gesture = null;
        _gesturePointer = null;
        _pinching = true;
      }
      if (_pinching) return;
    }
    if (_gesture != null) return;
    _gesturePointer = e.pointer;
    _gesture = _begin(e);
  }

  _Gesture _begin(PointerDownEvent e) {
    final world = controller.toWorld(e.localPosition);
    final panning =
        _space ||
        controller.tool == BoardTool.hand ||
        e.kind == PointerDeviceKind.mouse &&
            e.buttons & (kMiddleMouseButton | kSecondaryMouseButton) != 0 ||
        e.kind == PointerDeviceKind.touch && _stylus;
    if (panning) return _Pan(controller);
    if (controller.tool == BoardTool.select) return _select(world, e.kind);
    if (session.readOnly) return _Pan(controller);
    if (e.kind == PointerDeviceKind.invertedStylus) return _Eraser(this, world);
    return switch (controller.tool) {
      BoardTool.pen => _Stroke(this, world, highlighter: false),
      BoardTool.highlighter => _Stroke(this, world, highlighter: true),
      BoardTool.line => _Shape(this, world, ElementKind.line),
      BoardTool.arrow => _Shape(this, world, ElementKind.arrow),
      BoardTool.rectangle => _Shape(this, world, ElementKind.rectangle),
      BoardTool.ellipse => _Shape(this, world, ElementKind.ellipse),
      BoardTool.eraser => _Eraser(this, world),
      BoardTool.text => _Tap(() => _textAt(world)),
      BoardTool.select || BoardTool.hand => _Pan(controller),
    };
  }

  _Gesture _select(Offset world, PointerDeviceKind kind) {
    final corner = _cornerAt(world, kind);
    if (corner != null) return _Resize(this, _resizable(controller), corner, world);
    final hit = hitTop(board.elements, world, tolerance);
    final additive = HardwareKeyboard.instance.isShiftPressed;
    if (hit == null) {
      if (!additive) controller.select(const []);
      return _Marquee(this, world, additive: additive);
    }
    final now = DateTime.now();
    final again =
        hit.id == _lastTapId && now.difference(_lastTapAt) < const Duration(milliseconds: 400);
    _lastTapId = hit.id;
    _lastTapAt = now;
    if (again && hit.kind == ElementKind.text && !session.readOnly) {
      return _Tap(() => _openText(hit, isNew: false));
    }
    final selection = controller.selection;
    if (!selection.contains(hit.id)) {
      controller.select(additive ? {...selection, hit.id} : {hit.id});
    } else if (additive) {
      controller.select(selection.where((id) => id != hit.id));
      return _Tap(() {});
    }
    return session.readOnly ? _Tap(() {}) : _Move(this, world);
  }

  /// The corner of the resizable selection under [world], if any.
  int? _cornerAt(Offset world, PointerDeviceKind kind) {
    final elements = _resizable(controller);
    if (elements.isEmpty) return null;
    final reach = (kind == PointerDeviceKind.touch ? 16 : 8) / controller.scale;
    final corners = _corners(_frame(elements, controller.scale));
    for (var i = 0; i < corners.length; i++) {
      if ((corners[i] - world).distance <= reach) return i;
    }
    return null;
  }

  void _hover(PointerHoverEvent e) {
    _pointer = e.localPosition;
    final world = controller.toWorld(e.localPosition);
    session.moveCursor(world);
    _hoveredCorner.value = controller.tool == BoardTool.select ? _cornerAt(world, e.kind) : null;
  }

  void _textAt(Offset world) {
    final hit = hitTop(board.elements, world, tolerance);
    if (hit != null && hit.kind == ElementKind.text) {
      _openText(hit, isNew: false);
      return;
    }
    final fontSize = 12 + controller.strokeWidth * 4;
    _openText(
      BoardElement(
        id: randomId(),
        kind: ElementKind.text,
        z: board.topZ + 1,
        x: world.dx,
        y: world.dy - fontSize * 0.625,
        color: controller.color,
        fontSize: fontSize,
      ),
      isNew: true,
    );
  }

  void _move(PointerMoveEvent e) {
    if (e.kind == PointerDeviceKind.touch && _touches.containsKey(e.pointer)) {
      if (_pinching) {
        _pinch(e);
        return;
      }
      _touches[e.pointer] = e.localPosition;
    }
    if (e.pointer != _gesturePointer) return;
    _pointer = e.localPosition;
    final world = controller.toWorld(e.localPosition);
    session.moveCursor(world);
    _gesture?.move(world, e);
  }

  void _pinch(PointerMoveEvent e) {
    final before = _touches.values.take(2).toList();
    _touches[e.pointer] = e.localPosition;
    final after = _touches.values.take(2).toList();
    if (before.length < 2 || after.length < 2) return;
    final focus = (after[0] + after[1]) / 2;
    controller.panBy(focus - (before[0] + before[1]) / 2);
    final distance = (before[0] - before[1]).distance;
    if (distance > 0) controller.zoomAt(focus, (after[0] - after[1]).distance / distance);
  }

  void _up(PointerEvent e, {bool cancelled = false}) {
    _touches.remove(e.pointer);
    if (_pinching) {
      if (_touches.isEmpty) _pinching = false;
      return;
    }
    if (e.pointer != _gesturePointer) return;
    final gesture = _gesture;
    _gesture = null;
    _gesturePointer = null;
    if (cancelled) {
      gesture?.cancel();
    } else {
      gesture?.end();
    }
  }

  void _signal(PointerSignalEvent e) {
    // Ctrl and the wheel, on the web
    if (e is PointerScaleEvent) {
      controller.zoomAt(e.localPosition, e.scale);
      return;
    }
    if (e is! PointerScrollEvent) return;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed || keyboard.isMetaPressed) {
      controller.zoomAt(e.localPosition, math.exp(-e.scrollDelta.dy / 300));
    } else if (keyboard.isShiftPressed && e.scrollDelta.dx == 0) {
      controller.panBy(Offset(-e.scrollDelta.dy, 0));
    } else {
      controller.panBy(-e.scrollDelta);
    }
  }

  void _panZoom(PointerPanZoomUpdateEvent e) {
    controller.panBy(e.localPanDelta);
    if (e.scale != _panZoomScale && _panZoomScale > 0) {
      controller.zoomAt(e.localPosition, e.scale / _panZoomScale);
      _panZoomScale = e.scale;
    }
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    if (_editing != null) {
      if (event is KeyDownEvent && key == LogicalKeyboardKey.escape) {
        _commitText();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (_gesture case final _Stroke stroke when _commandKeys.contains(key)) stroke.show();
    if (key == LogicalKeyboardKey.space) {
      final held = event is! KeyUpEvent;
      if (held != _space) setState(() => _space = held);
      return KeyEventResult.handled;
    }
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    if (_commandPressed) {
      // left to the browser, which then tells the page to copy, cut or paste
      if (_unwatchClipboard != null && _clipboardKeys.contains(key)) return KeyEventResult.ignored;
      if (key == LogicalKeyboardKey.keyZ) {
        keyboard.isShiftPressed ? session.redo() : session.undo();
      } else if (key == LogicalKeyboardKey.keyY) {
        session.redo();
      } else if (key == LogicalKeyboardKey.keyA) {
        controller.selectAll();
      } else if (key == LogicalKeyboardKey.keyC) {
        controller.copySelection();
      } else if (key == LogicalKeyboardKey.keyX && !session.readOnly) {
        controller.cutSelection();
      } else if (key == LogicalKeyboardKey.keyV) {
        controller.paste(_pasteTarget);
      } else if (_zoomIn.contains(key)) {
        controller.zoomBy(1.25, _size);
      } else if (_zoomOut.contains(key)) {
        controller.zoomBy(0.8, _size);
      } else if (key == LogicalKeyboardKey.digit0 || key == LogicalKeyboardKey.numpad0) {
        controller.zoomBy(1 / controller.scale, _size);
      } else {
        return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete || key == LogicalKeyboardKey.backspace) {
      controller.deleteSelection();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      _gesture?.cancel();
      _gesture = null;
      _gesturePointer = null;
      controller.select(const []);
      return KeyEventResult.handled;
    }
    final tool = _shortcuts[key];
    if (tool == null || event is KeyRepeatEvent) return KeyEventResult.ignored;
    controller.tool = tool;
    return KeyEventResult.handled;
  }

  Offset get _pasteTarget => controller.toWorld(_pointer ?? _size.center(Offset.zero));

  bool _copied({required bool cut}) {
    if (!_focus.hasPrimaryFocus || controller.selection.isEmpty) return false;
    if (cut && session.readOnly) return false;
    cut ? controller.cutSelection() : controller.copySelection();
    return true;
  }

  void _pasted(Future<Uint8List>? image) {
    if (!_focus.hasPrimaryFocus || session.readOnly) return;
    if (image == null) {
      controller.paste(_pasteTarget);
    } else {
      unawaited(_pasteImage(image, _pasteTarget));
    }
  }

  Future<void> _pasteImage(Future<Uint8List> image, Offset at) async {
    try {
      await controller.insertImage(await image, _size, at: at);
    } on FormatException catch (error) {
      widget.onImageError?.call(error);
    }
  }

  static final _clipboardKeys = {
    LogicalKeyboardKey.keyC,
    LogicalKeyboardKey.keyX,
    LogicalKeyboardKey.keyV,
  };

  static final _commandKeys = {
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
  };

  static final _zoomIn = {
    LogicalKeyboardKey.equal,
    LogicalKeyboardKey.add,
    LogicalKeyboardKey.numpadAdd,
  };

  static final _zoomOut = {LogicalKeyboardKey.minus, LogicalKeyboardKey.numpadSubtract};

  static final _shortcuts = {
    LogicalKeyboardKey.keyV: BoardTool.select,
    LogicalKeyboardKey.keyH: BoardTool.hand,
    LogicalKeyboardKey.keyP: BoardTool.pen,
    LogicalKeyboardKey.keyM: BoardTool.highlighter,
    LogicalKeyboardKey.keyL: BoardTool.line,
    LogicalKeyboardKey.keyA: BoardTool.arrow,
    LogicalKeyboardKey.keyR: BoardTool.rectangle,
    LogicalKeyboardKey.keyO: BoardTool.ellipse,
    LogicalKeyboardKey.keyT: BoardTool.text,
    LogicalKeyboardKey.keyE: BoardTool.eraser,
  };
}

abstract class _Gesture {
  void move(Offset world, PointerMoveEvent event);
  void end();
  void cancel();
}

class _Pan implements _Gesture {
  _Pan(this.controller);

  final BoardController controller;

  @override
  void move(Offset world, PointerMoveEvent event) => controller.panBy(event.localDelta);

  @override
  void end() {}

  @override
  void cancel() {}
}

class _Tap implements _Gesture {
  _Tap(this.onTap);

  final VoidCallback onTap;
  var _travel = 0.0;

  @override
  void move(Offset world, PointerMoveEvent event) => _travel += event.localDelta.distance;

  @override
  void end() {
    if (_travel < 8) onTap();
  }

  @override
  void cancel() {}
}

class _Stroke implements _Gesture {
  _Stroke(this.view, this.origin, {required this.highlighter}) {
    _points[0] = 0;
    _points[1] = 0;
    _last = origin;
    show();
  }

  final _BoardViewState view;
  final Offset origin;
  final bool highlighter;
  final id = randomId();
  var _points = Float32List(512);
  var _length = 2;
  late Offset _last;

  @override
  void move(Offset world, PointerMoveEvent event) {
    if ((world - _last).distance * view.controller.scale < 1.5) return;
    _last = world;
    if (_length + 2 > _points.length) {
      _points = Float32List(_points.length * 2)..setAll(0, _points);
    }
    _points[_length++] = world.dx - origin.dx;
    _points[_length++] = world.dy - origin.dy;
    show();
  }

  BoardElement _element(Float32List points, int z) {
    final controller = view.controller;
    return BoardElement(
      id: id,
      kind: ElementKind.stroke,
      z: z,
      x: origin.dx,
      y: origin.dy,
      points: points,
      color: highlighter ? controller.color & 0x00FFFFFF | 0x66000000 : controller.color,
      strokeWidth: highlighter ? controller.strokeWidth * 4 : controller.strokeWidth,
      dash: controller.dash,
    );
  }

  /// The shape the stroke stands for, while Ctrl is held.
  BoardElement? _shape(BoardElement stroke) {
    if (!_commandPressed) return null;
    final shape = recognizeShape(stroke);
    return shape != null && shape.canFill ? shape.copyWith(filled: view.controller.filled) : shape;
  }

  void show() {
    final stroke = _element(Float32List.sublistView(_points, 0, _length), 0);
    final draft = _shape(stroke) ?? stroke;
    view._interaction
      ..draft = draft
      ..changed();
    view.session.showDraft(draft);
  }

  @override
  void end() {
    final z = view.board.topZ + 1;
    final drawn = Float32List.sublistView(_points, 0, _length);
    final shape = _shape(_element(drawn, z));
    view.session.apply(
      put: [shape ?? _element(simplify(drawn, 0.4 / view.controller.scale), z)],
    );
    cancel();
  }

  @override
  void cancel() {
    view._interaction
      ..draft = null
      ..changed();
    view.session.showDraft(null);
  }
}

class _Shape implements _Gesture {
  _Shape(this.view, this.start, this.kind);

  final _BoardViewState view;
  final Offset start;
  final ElementKind kind;
  final id = randomId();
  BoardElement? _draft;

  @override
  void move(Offset world, PointerMoveEvent event) {
    final draft = _draft = _element(world, HardwareKeyboard.instance.isShiftPressed);
    view._interaction
      ..draft = draft
      ..changed();
    view.session.showDraft(draft);
  }

  BoardElement _element(Offset end, bool constrained) {
    final controller = view.controller;
    var delta = end - start;
    if (kind == ElementKind.line || kind == ElementKind.arrow) {
      if (constrained) {
        const step = math.pi / 12;
        delta = Offset.fromDirection((delta.direction / step).round() * step, delta.distance);
      }
      return BoardElement(
        id: id,
        kind: kind,
        z: 0,
        x: start.dx,
        y: start.dy,
        points: Float32List.fromList([0, 0, delta.dx, delta.dy]),
        color: controller.color,
        strokeWidth: controller.strokeWidth,
        dash: controller.dash,
      );
    }
    if (constrained) {
      final side = math.max(delta.dx.abs(), delta.dy.abs());
      delta = Offset(side * (delta.dx < 0 ? -1 : 1), side * (delta.dy < 0 ? -1 : 1));
    }
    final rect = Rect.fromPoints(start, start + delta);
    return BoardElement(
      id: id,
      kind: kind,
      z: 0,
      x: rect.left,
      y: rect.top,
      width: rect.width,
      height: rect.height,
      color: controller.color,
      strokeWidth: controller.strokeWidth,
      filled: controller.filled,
      dash: controller.dash,
    );
  }

  @override
  void end() {
    final draft = _draft;
    if (draft != null && draft.bounds.longestSide * view.controller.scale > 4) {
      view.session.apply(put: [draft.copyWith(z: view.board.topZ + 1)]);
    }
    cancel();
  }

  @override
  void cancel() {
    view._interaction
      ..draft = null
      ..changed();
    view.session.showDraft(null);
  }
}

class _Eraser implements _Gesture {
  _Eraser(this.view, Offset start) : _last = start {
    _sweep(start);
  }

  final _BoardViewState view;
  final _ids = <String>{};
  Offset _last;

  @override
  void move(Offset world, PointerMoveEvent event) => _sweep(world);

  void _sweep(Offset to) {
    final tolerance = view.tolerance;
    final steps = math.max(1, ((to - _last).distance / tolerance).ceil());
    final before = _ids.length;
    final swept = Rect.fromPoints(_last, to).inflate(tolerance);
    final near = [
      for (final e in view.board.elements)
        if (e.bounds.overlaps(swept) && !_ids.contains(e.id)) e,
    ];
    for (var i = 1; i <= steps && near.isNotEmpty; i++) {
      final p = Offset.lerp(_last, to, i / steps)!;
      for (final e in near) {
        if (!_ids.contains(e.id) && hits(e, p, tolerance)) _ids.add(e.id);
      }
    }
    _last = to;
    if (_ids.length != before) {
      view._interaction
        ..erasing = {..._ids}
        ..changed();
    }
  }

  @override
  void end() {
    view.session.apply(delete: _ids);
    cancel();
  }

  @override
  void cancel() {
    view._interaction
      ..erasing = const {}
      ..changed();
  }
}

class _Move implements _Gesture {
  _Move(this.view, this.start);

  final _BoardViewState view;
  final Offset start;
  var _shift = Offset.zero;

  @override
  void move(Offset world, PointerMoveEvent event) {
    _shift = world - start;
    view._interaction
      ..lifted = view.controller.selection
      ..shift = _shift
      ..changed();
  }

  @override
  void end() {
    if (_shift != Offset.zero) {
      view.session.apply(put: [for (final e in view.controller.selected) e.translated(_shift)]);
    }
    cancel();
  }

  @override
  void cancel() {
    view._interaction
      ..lifted = const {}
      ..shift = Offset.zero
      ..changed();
  }
}

/// Drags one [corner] of what [elements] span, the opposite one staying
/// where it is. An image, a freehand stroke, a text or several elements keep
/// their proportions, and so does a shape with Shift held.
class _Resize implements _Gesture {
  _Resize(this.view, this.elements, int corner, this.start) : _box = _span(elements) {
    _corner = _corners(_box)[corner];
    _anchor = _corners(_box)[(corner + 2) % 4];
  }

  static const _proportional = {ElementKind.image, ElementKind.stroke, ElementKind.text};

  final _BoardViewState view;
  final List<BoardElement> elements;
  final Offset start;
  final Rect _box;
  late final Offset _corner;
  late final Offset _anchor;
  var _resized = const <BoardElement>[];

  @override
  void move(Offset world, PointerMoveEvent event) {
    final span = _corner + (world - start) - _anchor;
    final least = 8 / view.controller.scale;
    var width = _box.width == 0 ? 0.0 : math.max(span.dx.abs(), least);
    var height = _box.height == 0 ? 0.0 : math.max(span.dy.abs(), least);
    final proportional =
        elements.length > 1 ||
        _proportional.contains(elements.single.kind) ||
        HardwareKeyboard.instance.isShiftPressed;
    if (proportional && _box.width > 0 && _box.height > 0) {
      final k = math.max(width / _box.width, height / _box.height);
      width = _box.width * k;
      height = _box.height * k;
    }
    final to = Rect.fromPoints(
      _anchor,
      _anchor + Offset(span.dx < 0 ? -width : width, span.dy < 0 ? -height : height),
    );
    final kx = _box.width == 0 ? 1.0 : to.width / _box.width;
    final ky = _box.height == 0 ? 1.0 : to.height / _box.height;
    _resized = [
      for (final e in elements)
        e.fitted(
          Rect.fromLTWH(
            to.left + (e.box.left - _box.left) * kx,
            to.top + (e.box.top - _box.top) * ky,
            e.box.width * kx,
            e.box.height * ky,
          ),
        ),
    ];
    view._interaction
      ..resized = _resized
      ..changed();
  }

  @override
  void end() {
    view.session.apply(put: _resized);
    cancel();
  }

  @override
  void cancel() {
    view._interaction
      ..resized = const []
      ..changed();
  }
}

class _Marquee implements _Gesture {
  _Marquee(this.view, this.start, {required this.additive});

  final _BoardViewState view;
  final Offset start;
  final bool additive;

  @override
  void move(Offset world, PointerMoveEvent event) {
    view._interaction
      ..marquee = Rect.fromPoints(start, world)
      ..changed();
  }

  @override
  void end() {
    final rect = view._interaction.marquee;
    if (rect != null) {
      final inside = [
        for (final e in view.board.elements)
          if (rect.contains(e.bounds.topLeft) && rect.contains(e.bounds.bottomRight)) e.id,
      ];
      view.controller.select(additive ? {...view.controller.selection, ...inside} : inside);
    }
    cancel();
  }

  @override
  void cancel() {
    view._interaction
      ..marquee = null
      ..changed();
  }
}

class _ScenePainter extends CustomPainter {
  _ScenePainter({
    required this.scene,
    required this.board,
    required this.controller,
    required this.hidden,
    required this.grid,
  }) : super(repaint: Listenable.merge([board, controller, hidden, scene]));

  static const _spacing = 24.0;

  final Scene scene;
  final Board board;
  final BoardController controller;
  final ValueListenable<Set<String>> hidden;
  final Color grid;

  @override
  void paint(Canvas canvas, Size size) {
    scene.sync(board, hidden.value);
    _grid(canvas, size);
    canvas
      ..save()
      ..translate(controller.offset.dx, controller.offset.dy)
      ..scale(controller.scale);
    scene.paint(canvas);
    canvas.restore();
  }

  void _grid(Canvas canvas, Size size) {
    var step = _spacing * controller.scale;
    while (step < 16) {
      step *= 2;
    }
    final left = controller.offset.dx % step, top = controller.offset.dy % step;
    final columns = math.max(0, ((size.width - left) / step).ceil());
    final rows = math.max(0, ((size.height - top) / step).ceil());
    final points = Float32List(2 * columns * rows);
    var i = 0;
    for (var c = 0; c < columns; c++) {
      for (var r = 0; r < rows; r++) {
        points[i++] = left + c * step;
        points[i++] = top + r * step;
      }
    }
    canvas.drawRawPoints(
      PointMode.points,
      points,
      Paint()
        ..color = grid
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_ScenePainter old) => old.grid != grid || old.board != board;
}

class _OverlayPainter extends CustomPainter {
  _OverlayPainter({
    required this.scene,
    required this.session,
    required this.controller,
    required this.interaction,
    required this.accent,
    required this.labels,
  }) : super(
         repaint: Listenable.merge([
           session.board,
           session.presence,
           controller,
           interaction,
           scene,
         ]),
       );

  final Scene scene;
  final BoardSession session;
  final BoardController controller;
  final _Interaction interaction;
  final Color accent;
  final Map<String, TextPainter> labels;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = controller.scale;
    final board = session.board;
    canvas
      ..save()
      ..translate(controller.offset.dx, controller.offset.dy)
      ..scale(scale);

    for (final id in interaction.erasing) {
      final e = board[id];
      if (e != null) paintElement(canvas, e, opacity: 0.25, images: scene.images);
    }
    for (final id in interaction.lifted) {
      final e = board[id];
      if (e != null) paintElement(canvas, e.translated(interaction.shift), images: scene.images);
    }
    for (final e in interaction.resized) {
      paintElement(canvas, e, images: scene.images);
    }
    for (final peer in session.peers) {
      final draft = peer.draft;
      if (draft != null) paintElement(canvas, draft);
    }
    final draft = interaction.draft;
    if (draft != null) paintElement(canvas, draft);

    final line = Paint()
      ..color = accent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5 / scale;
    final shift = interaction.lifted.isEmpty ? Offset.zero : interaction.shift;
    final resized = {for (final e in interaction.resized) e.id: e};
    final selected = [for (final e in controller.selected) resized[e.id] ?? e];
    for (final e in selected) {
      canvas.drawRect(_frame([e], scale).shift(shift), line);
    }
    if (_resizable(controller).isNotEmpty) {
      final frame = _frame(selected, scale).shift(shift);
      if (selected.length > 1) canvas.drawRect(frame, line);
      final fill = Paint()..color = const Color(0xFFFFFFFF);
      for (final corner in _corners(frame)) {
        final handle = Rect.fromCenter(center: corner, width: 8 / scale, height: 8 / scale);
        canvas
          ..drawRect(handle, fill)
          ..drawRect(handle, line);
      }
    }
    final marquee = interaction.marquee;
    if (marquee != null) {
      canvas
        ..drawRect(marquee, Paint()..color = accent.withValues(alpha: 0.08))
        ..drawRect(marquee, line);
    }
    canvas.restore();

    for (final peer in session.peers) {
      final cursor = peer.cursor;
      if (cursor != null) _cursor(canvas, controller.toScreen(cursor), peer.name);
    }
  }

  void _cursor(Canvas canvas, Offset at, String name) {
    final arrow = Path()
      ..moveTo(0, 0)
      ..lineTo(0, 16)
      ..lineTo(4.5, 12.5)
      ..lineTo(11, 12.5)
      ..close();
    canvas
      ..save()
      ..translate(at.dx, at.dy)
      ..drawPath(arrow, Paint()..color = accent)
      ..drawPath(
        arrow,
        Paint()
          ..color = const Color(0xFFFFFFFF)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2,
      );
    if (name.isNotEmpty) {
      final label = labels[name] ??= TextPainter(
        text: TextSpan(
          text: name,
          style: const TextStyle(
            color: Color(0xFFFFFFFF),
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: 160);
      final box = Rect.fromLTWH(10, 18, label.width + 12, label.height + 6);
      canvas.drawRRect(
        RRect.fromRectAndRadius(box, const Radius.circular(6)),
        Paint()..color = accent,
      );
      label.paint(canvas, box.topLeft + const Offset(6, 3));
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OverlayPainter old) => old.accent != accent || old.session != session;
}
