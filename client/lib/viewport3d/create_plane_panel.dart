import 'package:material_ui/material_ui.dart';

import 'resizable_tool_panel.dart' show BottomToolPanelFrame;

import 'curve_panel.dart' show SketchFeatureChoice;
import 'keyboard_shortcuts.dart';

/// Which of the three v1 plane-construction flows [CreatePlanePanel] is
/// currently showing - decided by [PartScreen] from the selection that
/// enabled the Create Plane button (see `selection_actions.dart`'s
/// `contextActionsFor`), not by anything this panel picks itself.
///
/// C3 adds [midplane] (equidistant between two selected Faces) alongside
/// C2's original [offsetFace]/[normalToLineAtPoint]. C4 adds
/// [normalToEdgeThroughVertex] (normal to a selected straight Edge, through
/// a selected Vertex), [parallelToFaceThroughVertex] (parallel to a selected
/// planar Face, through a selected Vertex), and [threePoints] (through three
/// selected points, each a Body Vertex or a Sketch Point).
/// On-device feedback ("allow 'point and curve' as a valid combination to
/// create a plane, on point and normal to arc"): [normalToArcAtPoint] adds a
/// seventh flow, [normalToLineAtPoint]'s Arc-shaped sibling - a selected
/// Sketch Arc plus the Point that's one of its own two endpoints.
enum CreatePlaneMode {
  offsetFace,
  normalToLineAtPoint,
  midplane,
  normalToEdgeThroughVertex,
  parallelToFaceThroughVertex,
  threePoints,
  normalToArcAtPoint,

  /// Curve features: an eighth flow, [normalToArcAtPoint]'s CurveFeature-
  /// shaped sibling - normal to an existing Helix/Intersection curve's own
  /// tangent at a point along it, given as a live 0-1 arc-length-fraction
  /// slider (this panel's own field, like [offsetFace]'s numeric offset)
  /// rather than a tapped Sketch Point - a Helix/Intersection curve has no
  /// 2D point of its own to tap. Which curve feature is picked is a
  /// dropdown built from this Part's existing Curve features, same "no 3D-
  /// viewport picking yet" scope [CurvePanel]'s own Intersection mode has.
  normalToCurveFeatureAtParameter,

  /// Square to a line, an arc, a spline, an edge or a curve: through a point, or at a place along it that can be changed.
  squareToLine,
}

/// Where along its line a plane square to it is, as the panel asks for it.
class SquarePlaneChoice {
  /// Through the point that was picked; [value] then only says where the plane goes when the point is let go of.
  final bool throughPoint;
  final bool inMillimetres;

  /// The share of the line's length (0 to 1), or millimetres with [inMillimetres].
  final double value;
  final bool fromEnd;

  const SquarePlaneChoice({this.throughPoint = false, this.inMillimetres = false, this.value = 0.5, this.fromEnd = false});

  SquarePlaneChoice copyWith({bool? throughPoint, bool? inMillimetres, double? value, bool? fromEnd}) => SquarePlaneChoice(
        throughPoint: throughPoint ?? this.throughPoint,
        inMillimetres: inMillimetres ?? this.inMillimetres,
        value: value ?? this.value,
        fromEnd: fromEnd ?? this.fromEnd,
      );

  @override
  bool operator ==(Object other) =>
      other is SquarePlaneChoice &&
      other.throughPoint == throughPoint &&
      other.inMillimetres == inMillimetres &&
      other.value == value &&
      other.fromEnd == fromEnd;

  @override
  int get hashCode => Object.hash(throughPoint, inMillimetres, value, fromEnd);

  @override
  String toString() => 'SquarePlaneChoice(through: $throughPoint, mm: $inMillimetres, value: $value, fromEnd: $fromEnd)';
}

/// The bottom-sheet-style panel [PartScreen] opens once Create Plane is
/// enabled (a single planar Body Face selected, two Faces selected, or a
/// Sketch Line plus the Point that's its own endpoint) - mirrors
/// [ExtrudePanel]'s Confirm/Cancel session shape and slide-up presentation.
///
/// [CreatePlaneMode.offsetFace] shows a numeric offset field (Confirm
/// enabled once it parses); every other mode ([CreatePlaneMode.
/// normalToLineAtPoint], [CreatePlaneMode.midplane], and C4's
/// [CreatePlaneMode.normalToEdgeThroughVertex]/
/// [CreatePlaneMode.parallelToFaceThroughVertex]/[CreatePlaneMode.threePoints])
/// has no numeric input at all - all are fully determined by the references
/// alone, so Confirm is enabled unconditionally (those refs are already
/// guaranteed selected by the time this panel is even open -
/// `contextActionsFor` only enables the button once they are).
class CreatePlanePanel extends StatefulWidget {
  /// 'Create Plane' when creating a brand-new Feature (default),
  /// 'Edit Plane' when [PartScreen] opened this to edit an already-existing
  /// one instead - purely a label, same convention as
  /// [ExtrudePanel.title].
  final String title;

  final CreatePlaneMode mode;
  final double initialOffset;

  /// Only meaningful (and only ever called) while [mode] is
  /// [CreatePlaneMode.offsetFace] - fired on every valid offset edit, same
  /// live-preview-drives-a-debounced-PATCH pattern [ExtrudePanel.onChanged]
  /// already uses.
  final void Function(double offset)? onOffsetChanged;

  /// Only meaningful while [mode] is
  /// [CreatePlaneMode.normalToCurveFeatureAtParameter] - this Part's
  /// existing Curve features, for the curve-picker dropdown.
  final List<SketchFeatureChoice> curveFeatureChoices;

  /// Only meaningful while [mode] is [CreatePlaneMode.
  /// normalToCurveFeatureAtParameter] - pre-selects this curve in the
  /// dropdown (the one already tapped/selected in the viewport when
  /// [PartScreen] opened this panel - see `PartScreen._onCreatePlaneTapped`),
  /// so choosing a curve a second time isn't needed. `null` leaves the
  /// dropdown unselected, same as before this field existed.
  final String? initialCurveFeatureId;
  final double initialCurveParameter;

  /// Only meaningful (and only ever called) while [mode] is
  /// [CreatePlaneMode.normalToCurveFeatureAtParameter] - fired on every
  /// valid curve-feature-id-and-parameter combination, same live-preview
  /// convention [onOffsetChanged] already uses.
  final void Function({required String curveFeatureId, required double curveParameter})?
      onCurveParameterChanged;

  /// Only meaningful while [mode] is [CreatePlaneMode.squareToLine]: what the plane was made with, or opened with. Read once, and again
  /// when [squareRevision] changes (a change the server refused).
  final SquarePlaneChoice square;
  final int squareRevision;

  /// A point was picked with the line, or the plane goes through one: "Through the point" is offered.
  final bool squareHasPoint;

  /// The line's length (mm) and where on it the plane is now (0 to 1 from the end counted from), as the server last said. Null while the
  /// plane is not there, or cannot be found.
  final double? lineLength;
  final double? fractionInUse;

  /// The line got shorter than the distance the plane is at, and the plane is at its end.
  final bool lineTooShort;
  final ValueChanged<SquarePlaneChoice>? onSquareChanged;

  /// "Fit size": the server picks the size of the plane again. Null: no
  /// button (an older server, or the plane is not there yet).
  final VoidCallback? onFitSize;

  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  const CreatePlanePanel({
    super.key,
    this.title = 'Create Plane',
    required this.mode,
    this.initialOffset = 0.0,
    this.onOffsetChanged,
    this.curveFeatureChoices = const [],
    this.initialCurveFeatureId,
    this.initialCurveParameter = 0.5,
    this.onCurveParameterChanged,
    this.square = const SquarePlaneChoice(),
    this.squareRevision = 0,
    this.squareHasPoint = false,
    this.lineLength,
    this.fractionInUse,
    this.lineTooShort = false,
    this.onSquareChanged,
    this.onFitSize,
    required this.onConfirm,
    required this.onCancel,
  });

  @override
  State<CreatePlanePanel> createState() => _CreatePlanePanelState();
}

class _CreatePlanePanelState extends State<CreatePlanePanel> {
  late final TextEditingController _offsetController;

  /// Null once the offset field no longer parses as a number - mirrors
  /// [ExtrudePanel]'s own `_depth` null-on-invalid-input pattern. Always
  /// non-null (and never consulted by [_canConfirm]) for
  /// [CreatePlaneMode.normalToLineAtPoint].
  double? _offset;

  /// Only meaningful for [CreatePlaneMode.normalToCurveFeatureAtParameter] -
  /// null until a curve is picked from [CreatePlanePanel.curveFeatureChoices].
  String? _curveFeatureId;
  double _curveParameter = 0.5;

  /// [CreatePlaneMode.squareToLine]'s own state: the choice, its number as typed, and whether that is one the line has.
  late SquarePlaneChoice _square;
  final TextEditingController _placeController = TextEditingController();
  bool _placeValid = true;

  @override
  void initState() {
    super.initState();
    _offsetController = TextEditingController(text: _formatDistance(widget.initialOffset));
    _offset = widget.initialOffset;
    _curveFeatureId = widget.initialCurveFeatureId;
    _curveParameter = widget.initialCurveParameter;
    _takeSquare();
  }

  @override
  void didUpdateWidget(CreatePlanePanel old) {
    super.didUpdateWidget(old);
    if (old.squareRevision != widget.squareRevision) _takeSquare();
  }

  @override
  void dispose() {
    _placeController.dispose();
    _offsetController.dispose();
    super.dispose();
  }

  void _takeSquare() {
    _square = widget.square;
    _showPlace();
  }

  /// Up to two decimals, without trailing zeros.
  static String _formatPlace(double value) {
    var text = value.toStringAsFixed(2);
    while (text.endsWith('0')) {
      text = text.substring(0, text.length - 1);
    }
    return text.endsWith('.') ? text.substring(0, text.length - 1) : text;
  }

  /// Puts [_square]'s number in the field.
  void _showPlace() {
    _placeController.text = _formatPlace(_square.inMillimetres ? _square.value : _square.value * 100);
    _placeValid = true;
  }

  void _emitSquare(SquarePlaneChoice square, {bool rewrite = true}) {
    setState(() {
      _square = square;
      if (rewrite) _showPlace();
    });
    widget.onSquareChanged?.call(square);
  }

  /// [fraction] of the line, in whichever unit is shown.
  void _goTo(double fraction) {
    final length = widget.lineLength;
    if (_square.inMillimetres && length == null) return;
    _emitSquare(_square.copyWith(value: _square.inMillimetres ? fraction * length! : fraction));
  }

  /// Where the slider stands: 0 to 1.
  double get _fraction {
    if (!_square.inMillimetres) return _square.value.clamp(0.0, 1.0);
    final length = widget.lineLength;
    return length == null || length <= 0 ? 0 : (_square.value / length).clamp(0.0, 1.0);
  }

  void _onPlaceTyped(String text) {
    final typed = double.tryParse(text.trim().replaceAll(',', '.'));
    final length = widget.lineLength;
    final valid = typed != null &&
        typed >= 0 &&
        (_square.inMillimetres ? length == null || typed <= length + 0.001 : typed <= 100);
    if (!valid) {
      setState(() => _placeValid = false);
      return;
    }
    _placeValid = true;
    _emitSquare(_square.copyWith(value: _square.inMillimetres ? typed : typed / 100), rewrite: false);
  }

  void _setUnit(bool millimetres) {
    final length = widget.lineLength;
    if (millimetres == _square.inMillimetres || length == null) return;
    final fraction = _fraction;
    _emitSquare(_square.copyWith(inMillimetres: millimetres, value: millimetres ? fraction * length : fraction));
  }

  void _setThroughPoint(bool through) {
    if (through) {
      _emitSquare(_square.copyWith(throughPoint: true));
      return;
    }
    // Let go of it where it put the plane (or at the nearest end, for a point beside the ends of a straight line).
    final fraction = (widget.fractionInUse ?? 0.5).clamp(0.0, 1.0);
    final length = widget.lineLength;
    final millimetres = _square.inMillimetres && length != null;
    _emitSquare(_square.copyWith(throughPoint: false, inMillimetres: millimetres, value: millimetres ? fraction * length : fraction));
  }

  List<Widget> _squareControls(BuildContext context) {
    final muted = TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 12);
    final error = TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12);
    final length = widget.lineLength;
    final fraction = widget.fractionInUse;
    final places = !_square.throughPoint;
    return [
      Text('Square to a line', style: muted),
      if (widget.squareHasPoint)
        SwitchListTile(
          key: const ValueKey('square-through-point'),
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('Through the point'),
          value: _square.throughPoint,
          onChanged: _setThroughPoint,
        ),
      if (places) ...[
        const SizedBox(height: 8),
        Row(
          children: [
            for (final (label, at) in const [('Start', 0.0), ('Middle', 0.5), ('End', 1.0)]) ...[
              if (at > 0) const SizedBox(width: 8),
              Expanded(child: OutlinedButton(onPressed: () => _goTo(at), child: Text(label))),
            ],
          ],
        ),
        Slider(value: _fraction, onChanged: _square.inMillimetres && length == null ? null : _goTo),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('square-place'),
                controller: _placeController,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: _square.inMillimetres ? 'Distance (mm)' : 'Along the line (%)'),
                onChanged: _onPlaceTyped,
              ),
            ),
            const SizedBox(width: 12),
            SegmentedButton<bool>(
              showSelectedIcon: false,
              segments: const [ButtonSegment(value: false, label: Text('%')), ButtonSegment(value: true, label: Text('mm'))],
              selected: {_square.inMillimetres},
              onSelectionChanged: length == null ? null : (chosen) => _setUnit(chosen.single),
            ),
          ],
        ),
        CheckboxListTile(
          key: const ValueKey('square-from-end'),
          contentPadding: EdgeInsets.zero,
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          title: const Text('From the other end'),
          value: _square.fromEnd,
          onChanged: (value) => _emitSquare(_square.copyWith(fromEnd: value ?? false), rewrite: false),
        ),
      ],
      if (!_placeValid && places)
        Text(
          _square.inMillimetres && length != null ? 'The line is ${_formatPlace(length)} mm long' : 'Enter a place from 0 to 100',
          style: error,
        )
      else if (widget.lineTooShort && places)
        Text('The line is now shorter than that: the plane is at its end', style: error)
      else if (length != null && fraction != null)
        Text('${_formatPlace(fraction * length)} mm (${_formatPlace(fraction * 100)}%) of ${_formatPlace(length)} mm', style: muted),
    ];
  }

  static String _formatDistance(double value) =>
      value == value.roundToDouble() ? value.toStringAsFixed(0) : value.toString();

  static String _descriptionFor(CreatePlaneMode mode) {
    switch (mode) {
      case CreatePlaneMode.midplane:
        return 'Plane equidistant between the two selected faces';
      case CreatePlaneMode.normalToLineAtPoint:
        return 'Plane normal to the selected line, through the selected point';
      case CreatePlaneMode.normalToArcAtPoint:
        return 'Plane normal to the selected arc, through the selected point';
      case CreatePlaneMode.normalToEdgeThroughVertex:
        return 'Plane normal to the selected edge, through the selected vertex';
      case CreatePlaneMode.parallelToFaceThroughVertex:
        return 'Plane parallel to the selected face, through the selected vertex';
      case CreatePlaneMode.threePoints:
        return 'Plane through the three selected points';
      case CreatePlaneMode.offsetFace:
      case CreatePlaneMode.normalToCurveFeatureAtParameter:
      case CreatePlaneMode.squareToLine:
        throw StateError('this mode has its own branch, not this description');
    }
  }

  bool get _canConfirm => switch (widget.mode) {
        CreatePlaneMode.offsetFace => _offset != null,
        CreatePlaneMode.normalToCurveFeatureAtParameter => _curveFeatureId != null,
        CreatePlaneMode.squareToLine => _placeValid || _square.throughPoint,
        _ => true,
      };

  void _emitOffsetChange() {
    final value = double.tryParse(_offsetController.text);
    setState(() => _offset = value);
    if (value != null) widget.onOffsetChanged?.call(value);
  }

  void _emitCurveParameterChange() {
    final curveFeatureId = _curveFeatureId;
    if (curveFeatureId != null) {
      widget.onCurveParameterChanged?.call(curveFeatureId: curveFeatureId, curveParameter: _curveParameter);
    }
  }

  @override
  Widget build(BuildContext context) {
    return BottomToolPanelFrame(
      // Scrolls only when there is less height than it needs: a phone with its keyboard up.
      child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(widget.title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                const SizedBox(height: 12),
                if (widget.mode == CreatePlaneMode.offsetFace) ...[
                  TextField(
                    controller: _offsetController,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                    decoration: const InputDecoration(labelText: 'Offset'),
                    onChanged: (_) => _emitOffsetChange(),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _offset == null ? 'Enter a valid offset' : 'Offset: ${_formatDistance(_offset!)}',
                    style: TextStyle(
                      color: _offset == null
                          ? Theme.of(context).colorScheme.error
                          : Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ] else if (widget.mode == CreatePlaneMode.normalToCurveFeatureAtParameter) ...[
                  DropdownButtonFormField<String>(
                    // A curve that is gone is not in the list, and the list refuses what it does not have.
                    initialValue: widget.curveFeatureChoices.any((c) => c.featureId == _curveFeatureId) ? _curveFeatureId : null,
                    decoration: const InputDecoration(labelText: 'Curve'),
                    items: widget.curveFeatureChoices
                        .map((c) => DropdownMenuItem(value: c.featureId, child: Text(c.label)))
                        .toList(),
                    onChanged: (value) {
                      setState(() => _curveFeatureId = value);
                      _emitCurveParameterChange();
                    },
                  ),
                  const SizedBox(height: 8),
                  Text('Position along curve: ${(_curveParameter * 100).round()}%'),
                  Slider(
                    value: _curveParameter,
                    onChanged: (value) {
                      setState(() => _curveParameter = value);
                      _emitCurveParameterChange();
                    },
                  ),
                  if (_curveFeatureId == null)
                    Text(
                      'Select a curve',
                      style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12),
                    ),
                ] else if (widget.mode == CreatePlaneMode.squareToLine)
                  ..._squareControls(context)
                else
                  Text(
                    _descriptionFor(widget.mode),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    ToolPanelKeys(onConfirm: _canConfirm ? widget.onConfirm : null, onCancel: widget.onCancel),
                    if (widget.onFitSize != null) ...[
                      TextButton(onPressed: widget.onFitSize, child: const Text('Fit size')),
                      const Spacer(),
                    ],
                    TextButton(onPressed: widget.onCancel, child: const Text('Cancel')),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _canConfirm ? widget.onConfirm : null,
                      child: const Text('Confirm'),
                    ),
                  ],
                ),
              ],
            ),
          )));
  }
}
