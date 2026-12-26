import 'package:material_ui/material_ui.dart';

import '../api/document_api_client.dart' show AxisRefDto;
import 'resizable_tool_panel.dart';
import 'svg_icon.dart';
import 'keyboard_shortcuts.dart';
import 'thin_wall_controls.dart';
import 'tool_notice.dart';

export 'thin_wall_controls.dart' show ThicknessDirection;

/// The "boss" or "cut" choice for an Extrude - mirrors the backend's
/// `extrude_type` string values exactly, so call sites can pass
/// [ExtrudeType.apiValue] straight into [DocumentApiClient] without a
/// separate mapping table.
enum ExtrudeType {
  boss,
  cut;

  String get apiValue => name;

  static ExtrudeType fromApiValue(String value) => ExtrudeType.values
      .firstWhere((t) => t.apiValue == value, orElse: () => ExtrudeType.boss);
}

/// Where an Extrude ends (`end_type`).
enum ExtrudeEnd {
  distance('distance'),
  throughAll('through_all'),
  upToFace('up_to_face');

  final String apiValue;
  const ExtrudeEnd(this.apiValue);

  static ExtrudeEnd fromApiValue(String value) =>
      ExtrudeEnd.values.firstWhere((e) => e.apiValue == value, orElse: () => ExtrudeEnd.distance);
}

/// Which way Through all and Up to face go (`end_side`): along the sketch's normal (or the direction), against it, or, for Through all,
/// both.
enum ExtrudeSide {
  positive,
  negative,
  both;

  String get apiValue => name;

  static ExtrudeSide fromApiValue(String value) =>
      ExtrudeSide.values.firstWhere((s) => s.apiValue == value, orElse: () => ExtrudeSide.positive);
}

/// Everything [ExtrudePanel] is a form for. The target bodies and the face to stop at are not here: they are picked in the viewport, and
/// [PartScreen] keeps them. A [direction] can come from either.
@immutable
class ExtrudeValues {
  final ExtrudeType type;
  final double start;

  /// Always past [start]. Where it ends for [ExtrudeEnd.distance]; for the other ends only what going back to a distance brings back.
  final double end;

  /// `null`: solid.
  final double? thickness;
  final ThicknessDirection thicknessDirection;

  /// `null`: no draft.
  final double? draftAngle;
  final bool draftOutward;
  final ExtrudeEnd endType;

  /// Means nothing for [ExtrudeEnd.distance].
  final ExtrudeSide endSide;

  /// `null`: along the sketch's normal.
  final AxisRefDto? direction;

  const ExtrudeValues({
    this.type = ExtrudeType.boss,
    this.start = 0.0,
    this.end = 10.0,
    this.thickness,
    this.thicknessDirection = ThicknessDirection.outward,
    this.draftAngle,
    this.draftOutward = true,
    this.endType = ExtrudeEnd.distance,
    this.endSide = ExtrudeSide.positive,
    this.direction,
  });

  ExtrudeValues withEndSide(ExtrudeSide side) => _with(side, direction);

  ExtrudeValues withDirection(AxisRefDto? direction) => _with(endSide, direction);

  ExtrudeValues _with(ExtrudeSide endSide, AxisRefDto? direction) => ExtrudeValues(
        type: type,
        start: start,
        end: end,
        thickness: thickness,
        thicknessDirection: thicknessDirection,
        draftAngle: draftAngle,
        draftOutward: draftOutward,
        endType: endType,
        endSide: endSide,
        direction: direction,
      );
}

/// The bottom-sheet-style panel [PartScreen] opens via the long-press
/// "Extrude" context-menu action. Slides up from the bottom (same
/// [AnimatedSlide] pattern the build tree/[PartToolbar] use for their own
/// slide-in, just along the opposite axis) rather than using
/// `showModalBottomSheet`, since a modal route would have to be popped and
/// re-pushed on every keystroke to keep the live mesh preview underneath it
/// visible and interactive.
///
/// Purely a form: every value change is reported immediately via
/// [onChanged] - debouncing the resulting PATCH/POST and mesh refresh is
/// [PartScreen]'s job, not this widget's, so this stays a dumb, easily
/// tested input panel.
class ExtrudePanel extends StatefulWidget {
  /// B4: 'Extrude' when creating a brand-new Feature (default, unchanged
  /// from before this prompt), 'Edit Extrude' when [PartScreen] opened this
  /// to edit an already-existing one instead - purely a label, doesn't
  /// affect any other behaviour of this panel.
  final String title;

  /// On-device feedback ("the tooltip at the top of the screen blocks the
  /// FABs"): the target-body-picking banner text - see
  /// [ResizableToolPanel]'s own doc comment for why this now lives in the
  /// title row instead of a separate floating banner. Null once nothing
  /// about that step needs saying.
  final String? tooltip;

  final ExtrudeType initialType;
  final double initialStartDistance;
  final double initialEndDistance;

  /// Thin extrude: `null` (default) is the ordinary solid extrude,
  /// unchanged. Set (and nonzero), the profile is prismed as a thin wall of
  /// this signed thickness instead - see the backend `ExtrudeFeature.
  /// thickness`'s own doc comment for the sign convention (which side of
  /// the wall gets material).
  final double? initialThickness;

  /// Which side of the sketched wire the thin wall grows on - meaningful
  /// only when [initialThickness] is set. Defaults to `outward`, matching
  /// the backend's own default (and this feature's pre-existing behavior
  /// for a positive thickness, before this field existed).
  final ThicknessDirection initialThicknessDirection;

  /// Feature 5 (Extrude draft): the draft angle (degrees) this panel opens
  /// with - `null` (default) opens with the Draft toggle off (a plain
  /// straight-walled extrude). The neutral plane is always the sketch
  /// plane itself, so angle + [initialDraftOutward] are the only inputs.
  final double? initialDraftAngle;

  /// Meaningful only when [initialDraftAngle] is set: `true` tapers the
  /// walls outward (wider away from the sketch plane), `false` inward.
  final bool initialDraftOutward;

  /// Prompt A4: how many target bodies are currently picked in the 3D
  /// viewport (see [PartScreen]'s body-picking flow, driven independently
  /// of this panel's own fields) - read live on every build, unlike
  /// [initialType]/[initialStartDistance]/[initialEndDistance], which this
  /// widget only consults once to seed its own editable local state.
  /// Drives Cut's "requires 1+" rule below.
  final int targetBodyCount;

  final ExtrudeEnd initialEndType;

  /// Also read after the panel is open: [PartScreen] turns it to the side a newly picked face is on.
  final ExtrudeSide endSide;

  /// Also read after the panel is open: [PartScreen] sets the one picked in the viewport. A face's axis, which only the VR app can pick,
  /// stays on offer as it is.
  final AxisRefDto? direction;

  /// Whether the server can end an Extrude at something other than a distance, and run it along a direction. Nothing is shown for what it
  /// cannot do.
  final bool offersEnds;
  final bool offersDirection;

  /// The Sketch has no closed shape but one open line, so Thin is on for good. Can turn true while the panel is open.
  final bool openProfile;

  /// The Sketch has an open line beside its closed shape, which is not used.
  final bool openLineIgnored;

  /// What was picked to stop at, in words; null while nothing is.
  final String? endSummary;

  /// A tap in the viewport picks the face to stop at, not a body.
  final bool endPicking;
  final ValueChanged<bool>? onEndPickingChanged;

  /// A tap in the viewport picks the edge, line or Origin axis to run along, not a body. Never together with [endPicking].
  final bool directionPicking;
  final ValueChanged<bool>? onDirectionPickingChanged;

  /// The direction chosen in the menu, told also while [onChanged] is held back.
  final ValueChanged<AxisRefDto?>? onDirectionChanged;

  /// The backend's warnings, in words (it had to leave this Extrude out of the Part).
  final List<String> notices;

  /// Not called while a field holds something that cannot be built, so that the preview does not turn into something else meanwhile.
  final ValueChanged<ExtrudeValues> onChanged;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  const ExtrudePanel({
    super.key,
    this.title = 'Extrude',
    this.tooltip,
    this.initialType = ExtrudeType.boss,
    this.initialStartDistance = 0.0,
    this.initialEndDistance = 10.0,
    this.initialThickness,
    this.initialThicknessDirection = ThicknessDirection.outward,
    this.initialDraftAngle,
    this.initialDraftOutward = true,
    this.initialEndType = ExtrudeEnd.distance,
    this.endSide = ExtrudeSide.positive,
    this.direction,
    this.offersEnds = false,
    this.offersDirection = false,
    this.openProfile = false,
    this.openLineIgnored = false,
    this.endSummary,
    this.endPicking = false,
    this.onEndPickingChanged,
    this.directionPicking = false,
    this.onDirectionPickingChanged,
    this.onDirectionChanged,
    this.notices = const [],
    required this.targetBodyCount,
    required this.onChanged,
    required this.onConfirm,
    required this.onCancel,
  });

  @override
  State<ExtrudePanel> createState() => _ExtrudePanelState();
}

class _ExtrudePanelState extends State<ExtrudePanel> {
  late ExtrudeType _type;
  late final TextEditingController _startController;
  late final TextEditingController _endController;
  late bool _isThin;
  late final TextEditingController _thicknessController;
  late ThicknessDirection _thicknessDirection;

  /// Feature 5: whether the Draft toggle is on - mirrors [_isThin]'s gating
  /// exactly. Draft and thin-wall are mutually exclusive (v1, enforced by
  /// the backend's `_validate_draft_payload` too) - each toggle is disabled
  /// while the other is on, so the common case never round-trips a 422.
  late bool _hasDraft;
  late final TextEditingController _draftAngleController;
  late bool _draftOutward;

  static const double _defaultDraftAngle = 5;
  static const double _defaultOpenWallThickness = 2;
  static const double _defaultDepth = 10;

  /// One depth, half of it each way; [_depthController] is then the only distance shown. Only with [ExtrudeEnd.distance].
  late bool _symmetric;
  late final TextEditingController _depthController;

  late ExtrudeEnd _endType;
  late ExtrudeSide _endSide;

  /// The side of the picked face, kept while the Extrude ends at something else.
  ExtrudeSide? _faceSide;

  /// The start that the fields shown for a distance were worked out from, and what they were then: put back if they are still that.
  ({double start, ExtrudeSide side, (double, double) fields})? _leftForDistance;

  /// The depth to go back to when [_endType] becomes a distance again.
  late double _depthWhenNotShown;

  late AxisRefDto? _direction;

  /// The edge or line picked last, or the one it opened with: on offer until the pick drops it.
  AxisRefDto? _pickedDirection;

  /// The face's axis it opened with: on offer for as long as the panel is open.
  late final AxisRefDto? _keptDirection;

  @override
  void initState() {
    super.initState();
    final depth = widget.initialEndDistance - widget.initialStartDistance;
    _type = widget.initialType;
    _startController = TextEditingController(
        text: _formatDistance(widget.initialStartDistance));
    _endController =
        TextEditingController(text: _formatDistance(widget.initialEndDistance));
    _endType = widget.initialEndType;
    // A distance has its side in its own signs.
    _endSide = _endType == ExtrudeEnd.distance ? ExtrudeSide.positive : widget.endSide;
    _symmetric = _endType == ExtrudeEnd.distance && depth > 0 && widget.initialStartDistance == -widget.initialEndDistance;
    _depthController = TextEditingController(text: _formatDistance(depth));
    // Kept with its sign by the VR client: an end that goes backwards has 0 to -5.
    _depthWhenNotShown = depth == 0 ? _defaultDepth : depth.abs();
    _direction = widget.direction;
    _keptDirection = _direction?.faceRef == null ? null : _direction;
    if (_isPicked(_direction)) _pickedDirection = _direction;
    _isThin = widget.initialThickness != null;
    final thickness = widget.initialThickness ?? (widget.openProfile ? _defaultOpenWallThickness : null);
    _thicknessController = TextEditingController(text: thickness == null ? '' : _formatDistance(thickness));
    _thicknessDirection = widget.initialThicknessDirection;
    _hasDraft = widget.initialDraftAngle != null;
    _draftAngleController =
        TextEditingController(text: _formatDistance(widget.initialDraftAngle ?? _defaultDraftAngle));
    _draftOutward = widget.initialDraftOutward;
    // Without this, the live preview underneath this panel doesn't appear
    // until the user actually edits a field - onChanged was only ever wired
    // to the TextField/SegmentedButton callbacks, never fired for the
    // initial values this panel opens with.
    _reportAfterBuild();
  }

  void _reportAfterBuild() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _report();
      });

  @override
  void didUpdateWidget(ExtrudePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.endSide != oldWidget.endSide) _endSide = widget.endSide;
    final direction = widget.direction;
    if (!identical(direction, oldWidget.direction) && !identical(direction, _direction)) {
      _direction = direction;
      if (direction == null || _isPicked(direction)) _pickedDirection = direction;
    }
    if (widget.openProfile && !oldWidget.openProfile) {
      _hasDraft = false;
      if (_thickness == null) _thicknessController.text = _formatDistance(_defaultOpenWallThickness);
      _reportAfterBuild();
    }
  }

  @override
  void dispose() {
    _startController.dispose();
    _endController.dispose();
    _depthController.dispose();
    _thicknessController.dispose();
    _draftAngleController.dispose();
    super.dispose();
  }

  static String _formatDistance(double value) => value == value.roundToDouble()
      ? value.toStringAsFixed(0)
      : value.toString();

  /// Where it starts and ends as the fields stand, or null when they are not numbers.
  (double, double)? get _distances {
    if (_endType == ExtrudeEnd.distance && _symmetric) {
      final depth = double.tryParse(_depthController.text);
      return depth == null ? null : (-depth / 2, depth / 2);
    }
    final start = double.tryParse(_startController.text);
    if (_endType == ExtrudeEnd.distance) {
      final end = double.tryParse(_endController.text);
      return start == null || end == null ? null : (start, end);
    }
    // Both ways through everything starts nowhere: its field is not shown, so it cannot be wrong.
    final from = start ?? (_endSide == ExtrudeSide.both ? 0.0 : null);
    return from == null ? null : (from, from + _depthWhenNotShown);
  }

  bool get _distancesValid => switch (_distances) { null => false, (final start, final end) => end > start };

  bool get _wall => _isThin || widget.openProfile;

  /// The current thin-wall thickness, or `null` when there is no wall or
  /// the field doesn't hold a usable number yet. A wall along an open line
  /// takes its side from [_thicknessDirection] alone, never from the sign.
  double? get _thickness {
    if (!_wall) return null;
    final value = double.tryParse(_thicknessController.text);
    if (value == null || value == 0 || (widget.openProfile && value < 0)) return null;
    return value;
  }

  /// Feature 5: the Draft field's angle when [_hasDraft] is on and it
  /// parses to a value strictly inside (0, 90) degrees, else `null` - 90
  /// itself would lay the walls flat onto the sketch plane (a degenerate
  /// taper the backend rejects too).
  double? get _draftAngle {
    if (!_hasDraft) return null;
    final value = double.tryParse(_draftAngleController.text);
    return (value == null || value <= 0 || value >= 90) ? null : value;
  }

  /// Why Draft cannot be turned on now, or null (`docs/extrude-scope.md` P3: typed distances along the sketch normal only).
  String? get _draftBlockedReason {
    if (_wall) return 'Not available with thin extrude';
    if (_endType != ExtrudeEnd.distance) return 'Only with typed distances';
    if (_direction != null || widget.directionPicking) return 'Not available with a direction';
    return null;
  }

  /// Confirm is disabled for invalid fields, for a Cut with nothing picked
  /// yet (Prompt A4; Boss has no such requirement, 0 selected is exactly how
  /// a Boss starts a brand-new Body), and for Up to face with no face.
  bool get _canConfirm =>
      _distancesValid &&
      !(_type == ExtrudeType.cut && widget.targetBodyCount == 0) &&
      !(_endType == ExtrudeEnd.upToFace && widget.endSummary == null) &&
      (!_wall || _thickness != null) &&
      (!_hasDraft || _draftAngle != null);

  void _emitChange() {
    setState(() {});
    _report();
  }

  void _report() {
    final distances = _distances;
    if (distances == null) return;
    // While the Draft field holds an invalid angle, don't fire a preview
    // update at all (Confirm is disabled) - otherwise the preview would
    // silently flip back to an undrafted extrude mid-typing. Likewise an
    // open line with no usable thickness: there is no solid to show.
    if (_hasDraft && _draftAngle == null) return;
    if (widget.openProfile && _thickness == null) return;
    widget.onChanged(ExtrudeValues(
      type: _type,
      start: distances.$1,
      end: distances.$2,
      thickness: _thickness,
      thicknessDirection: _thicknessDirection,
      draftAngle: _draftAngle,
      draftOutward: _draftOutward,
      endType: _endType,
      endSide: _endSide,
      direction: _direction,
    ));
  }

  void _onTypeChanged(ExtrudeType type) {
    _type = type;
    if (type == ExtrudeType.boss && _endType == ExtrudeEnd.throughAll) _setEndType(ExtrudeEnd.distance);
    _emitChange();
  }

  /// Keeps what was typed: an Extrude that ran backwards (-10 to 0) goes on backwards from where it started, and going back to a distance
  /// gives the same depth on the same side.
  void _setEndType(ExtrudeEnd next) {
    final was = _endType;
    if (was == ExtrudeEnd.upToFace) _faceSide = _endSide;
    if (was == ExtrudeEnd.distance && next != ExtrudeEnd.distance) {
      final (start, end) = _distancesValid ? _distances! : (0.0, _depthWhenNotShown);
      _depthWhenNotShown = end - start;
      final left = _leftForDistance;
      if (left != null && !_symmetric && left.fields == (start, end)) {
        _endSide = left.side;
        _startController.text = _formatDistance(left.start);
      } else {
        final backwards = !_symmetric && start + end < 0;
        _endSide = backwards ? ExtrudeSide.negative : ExtrudeSide.positive;
        _startController.text = _formatDistance(_symmetric ? 0 : (backwards ? end : start));
      }
      _symmetric = false;
    } else if (was != ExtrudeEnd.distance && next == ExtrudeEnd.distance) {
      final start = double.tryParse(_startController.text) ?? 0;
      final backwards = _endSide == ExtrudeSide.negative;
      _startController.text = _formatDistance(backwards ? start - _depthWhenNotShown : start);
      _endController.text = _formatDistance(backwards ? start : start + _depthWhenNotShown);
      _leftForDistance = (
        start: start,
        side: backwards ? ExtrudeSide.negative : ExtrudeSide.positive,
        fields: (double.parse(_startController.text), double.parse(_endController.text)),
      );
      _endSide = ExtrudeSide.positive;
    }
    if (next == ExtrudeEnd.upToFace) {
      if (widget.endSummary != null && _faceSide != null) {
        _endSide = _faceSide!;
      } else if (_endSide == ExtrudeSide.both) {
        _endSide = ExtrudeSide.positive;
      }
    }
    _endType = next;
  }

  void _onEndTypeChanged(ExtrudeEnd next) {
    _setEndType(next);
    _emitChange();
    if (next != ExtrudeEnd.upToFace) {
      if (widget.endPicking) widget.onEndPickingChanged?.call(false);
    } else if (widget.endSummary == null) {
      widget.onEndPickingChanged?.call(true);
    }
  }

  void _onBothWaysToggled(bool value) {
    _endSide = value ? ExtrudeSide.both : ExtrudeSide.positive;
    _emitChange();
  }

  void _onSymmetricToggled(bool value) {
    final distances = _distances;
    if (value) {
      final depth = distances == null ? 0.0 : distances.$2 - distances.$1;
      _depthController.text = _formatDistance(depth > 0 ? depth : _defaultDepth);
    } else if (distances != null) {
      _startController.text = _formatDistance(distances.$1);
      _endController.text = _formatDistance(distances.$2);
    }
    _symmetric = value;
    _emitChange();
  }

  void _onRunAlongChanged(String? item) {
    if (item == _pickItem) {
      widget.onDirectionPickingChanged?.call(true);
      return;
    }
    _direction = switch (item) {
      null => null,
      _pickedItem => _pickedDirection,
      _keptItem => _keptDirection,
      _ => AxisRefDto.fixed(item),
    };
    widget.onDirectionChanged?.call(_direction);
    _emitChange();
    if (widget.directionPicking) widget.onDirectionPickingChanged?.call(false);
  }

  /// The menu entries that are no world axis: start the pick, [_pickedDirection] and [_keptDirection].
  static const String _pickItem = 'pick';
  static const String _pickedItem = 'picked';
  static const String _keptItem = 'kept';

  static bool _isPicked(AxisRefDto? direction) => direction?.edgeRef != null || direction?.sketchLineRef != null || direction?.sketch3DRef != null;

  static String? _directionItem(AxisRefDto? direction) =>
      direction == null ? null : direction.fixedAxis ?? (_isPicked(direction) ? _pickedItem : _keptItem);

  static String _directionName(AxisRefDto? direction) => direction == null
      ? 'the sketch normal'
      : direction.fixedAxis != null
          ? 'World ${direction.fixedAxis!.toUpperCase()}'
          : direction.edgeRef != null
              ? 'the picked edge'
              : direction.faceRef != null
                  ? "the picked face's axis"
                  : 'the picked line';

  void _onThinToggled(bool value) {
    setState(() => _isThin = value);
    _emitChange();
  }

  void _onDraftToggled(bool value) {
    setState(() => _hasDraft = value);
    _emitChange();
  }

  void _onDraftOutwardChanged(bool outward) {
    setState(() => _draftOutward = outward);
    _emitChange();
  }

  void _onDirectionChanged(ThicknessDirection direction) {
    setState(() => _thicknessDirection = direction);
    _emitChange();
  }

  /// On-device feedback ("add flip button to extrude to reverse
  /// direction"): `start_distance`/`end_distance` are already signed
  /// offsets from the sketch plane (see [ExtrudePanel.initialStartDistance]'s
  /// own doc comment), so reversing the extrude's direction is just
  /// negating both and swapping which is "start" vs "end" - a plain
  /// per-field negate would leave `end <= start` whenever the span doesn't
  /// straddle zero symmetrically, tripping the same depth validation
  /// [_canConfirm]/the backend both enforce; swapping first keeps
  /// `end > start` automatically (it held before negation, so it still
  /// holds after negating and swapping the pair).
  ///
  /// With another end than a distance it turns [_endSide] round; the start stays where it is.
  void _flipDirection() {
    if (_endType != ExtrudeEnd.distance) {
      _endSide = _endSide == ExtrudeSide.negative ? ExtrudeSide.positive : ExtrudeSide.negative;
      _emitChange();
      return;
    }
    final start = double.tryParse(_startController.text);
    final end = double.tryParse(_endController.text);
    if (start == null || end == null) return;
    _startController.text = _formatDistance(-end);
    _endController.text = _formatDistance(-start);
    _emitChange();
  }

  List<Widget> _endTypeChoice() => [
        SegmentedButton<ExtrudeEnd>(
          key: const ValueKey('extrude-end-type'),
          showSelectedIcon: false,
          segments: [
            const ButtonSegment(value: ExtrudeEnd.distance, label: Text('Distance')),
            if (_type == ExtrudeType.cut)
              ButtonSegment(value: ExtrudeEnd.throughAll, label: const Text('Through all'), enabled: !_hasDraft),
            ButtonSegment(value: ExtrudeEnd.upToFace, label: const Text('Up to face'), enabled: !_hasDraft),
          ],
          selected: {_endType},
          onSelectionChanged: (selection) => _onEndTypeChanged(selection.first),
        ),
        const SizedBox(height: 8),
      ];

  Widget _distanceField(TextEditingController controller, String label) => TextField(
        controller: controller,
        keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
        decoration: InputDecoration(labelText: label),
        onChanged: (_) => _emitChange(),
      );

  List<Widget> _distanceFields(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_endType != ExtrudeEnd.distance) {
      final bothWays = _endSide == ExtrudeSide.both;
      return [
        if (!bothWays) _distanceField(_startController, 'Start distance'),
        if (!bothWays && _distances == null)
          Text('Enter a number for the start', style: TextStyle(color: scheme.error, fontSize: 12)),
        if (_endType == ExtrudeEnd.throughAll)
          CheckboxListTile(
            key: const ValueKey('extrude-both-ways'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: const Text('Both ways'),
            value: bothWays,
            onChanged: (value) => _onBothWaysToggled(value ?? false),
          )
        else
          _endFaceRow(scheme),
      ];
    }
    final distances = _distances;
    final depth = distances == null ? null : distances.$2 - distances.$1;
    return [
      if (_symmetric)
        _distanceField(_depthController, 'Depth')
      else
        Row(
          children: [
            Expanded(child: _distanceField(_startController, 'Start distance')),
            const SizedBox(width: 12),
            Expanded(child: _distanceField(_endController, 'End distance')),
          ],
        ),
      const SizedBox(height: 8),
      Text(
        depth == null
            ? (_symmetric ? 'Enter a valid number for the depth' : 'Enter valid numbers for both distances')
            : depth > 0
                ? (_symmetric ? '${_formatDistance(depth / 2)} each way' : 'Depth: ${_formatDistance(depth)}')
                : (_symmetric ? 'Depth must be greater than 0' : 'End distance must be greater than start distance'),
        style: TextStyle(color: depth == null || depth <= 0 ? scheme.error : scheme.onSurfaceVariant, fontSize: 12),
      ),
      CheckboxListTile(
        key: const ValueKey('extrude-symmetric'),
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text('Symmetric'),
        value: _symmetric,
        onChanged: (value) => _onSymmetricToggled(value ?? false),
      ),
    ];
  }

  /// What it stops at, and what a tap in the viewport picks right now: that, or a body.
  Widget _endFaceRow(ColorScheme scheme) {
    final summary = widget.endSummary;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(summary == null ? 'No face picked' : 'Stops at $summary', key: const ValueKey('extrude-end-summary')),
                // While the direction is picked, its own row says what a tap does.
                if (!widget.directionPicking)
                  Text(
                    widget.endPicking ? 'A tap picks the face or plane to stop at, not a body' : 'A tap picks a body',
                    key: const ValueKey('extrude-end-tap-hint'),
                    style: TextStyle(color: widget.endPicking ? scheme.primary : scheme.onSurfaceVariant, fontSize: 12),
                  ),
              ],
            ),
          ),
          TextButton(
            key: const ValueKey('extrude-end-pick'),
            onPressed: () => widget.onEndPickingChanged?.call(!widget.endPicking),
            child: Text(widget.endPicking ? 'Stop picking' : (summary == null ? 'Pick' : 'Change')),
          ),
        ],
      ),
    );
  }

  Widget _directionRow() {
    return DropdownButtonFormField<String?>(
      key: const ValueKey('extrude-direction'),
      isExpanded: true,
      initialValue: widget.directionPicking ? _pickItem : _directionItem(_direction),
      decoration: InputDecoration(labelText: 'Direction', helperText: _hasDraft ? 'Not available with draft' : null),
      items: [
        const DropdownMenuItem(value: null, child: Text('Normal to sketch plane')),
        const DropdownMenuItem(value: 'x', child: Text('World X')),
        const DropdownMenuItem(value: 'y', child: Text('World Y')),
        const DropdownMenuItem(value: 'z', child: Text('World Z')),
        for (final (item, direction) in [(_pickedItem, _pickedDirection), (_keptItem, _keptDirection)])
          if (direction != null) DropdownMenuItem(value: item, child: Text('Along ${_directionName(direction)}')),
        const DropdownMenuItem(value: _pickItem, child: Text('Pick an edge or line')),
      ],
      onChanged: _hasDraft ? null : _onRunAlongChanged,
    );
  }

  /// While the direction is picked: what it runs along now, and what a tap does.
  Widget _directionPickRow(ColorScheme scheme) => Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Runs along ${_directionName(_direction)}', key: const ValueKey('extrude-direction-summary')),
                  Text(
                    'A tap picks the straight edge or line to run along, not a body',
                    key: const ValueKey('extrude-direction-tap-hint'),
                    style: TextStyle(color: scheme.primary, fontSize: 12),
                  ),
                ],
              ),
            ),
            TextButton(
              key: const ValueKey('extrude-direction-stop'),
              onPressed: () => widget.onDirectionPickingChanged?.call(false),
              child: const Text('Stop picking'),
            ),
          ],
        ),
      );

  /// Esc leaves an open pick first, then the panel.
  void _onEscape() {
    if (widget.endPicking) {
      widget.onEndPickingChanged?.call(false);
    } else if (widget.directionPicking) {
      widget.onDirectionPickingChanged?.call(false);
    } else {
      widget.onCancel();
    }
  }

  @override
  Widget build(BuildContext context) {
    final draftBlockedReason = _draftBlockedReason;
    return ResizableToolPanel(
      title: widget.title,
      tooltip: widget.tooltip,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: SegmentedButton<ExtrudeType>(
                  segments: const [
                    ButtonSegment(
                      value: ExtrudeType.boss,
                      label: Text('Boss'),
                      icon: SvgIcon('assets/icons/feature/feature_boss.svg'),
                    ),
                    ButtonSegment(
                      value: ExtrudeType.cut,
                      label: Text('Cut'),
                      icon: SvgIcon('assets/icons/feature/feature_cut.svg'),
                    ),
                  ],
                  selected: {_type},
                  onSelectionChanged: (selection) => _onTypeChanged(selection.first),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: 'Flip direction',
                icon: const Icon(Icons.swap_vert),
                // The same both ways: nothing to turn round.
                onPressed: _symmetric || _endSide == ExtrudeSide.both ? null : _flipDirection,
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (widget.offersEnds) ..._endTypeChoice(),
          ..._distanceFields(context),
          if (widget.offersDirection) _directionRow(),
          if (widget.offersDirection && widget.directionPicking) _directionPickRow(Theme.of(context).colorScheme),
          const SizedBox(height: 4),
          if (widget.openLineIgnored) const OpenLineIgnoredNote(),
          ThinWallControls(
            title: 'Thin extrude',
            isThin: _isThin,
            locked: widget.openProfile,
            lockedHint: 'An open line extrudes as a wall',
            labels: widget.openProfile ? ThinWallLabels.openLine : ThinWallLabels.closed,
            onThinChanged: _hasDraft ? null : _onThinToggled,
            thinDisabledSubtitle: 'Not available with draft',
            controller: _thicknessController,
            direction: _thicknessDirection,
            onDirectionChanged: _onDirectionChanged,
            onChanged: _emitChange,
          ),
          CheckboxListTile(
            key: const ValueKey('extrude-draft-toggle'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: const Text('Draft'),
            subtitle: draftBlockedReason == null ? null : Text(draftBlockedReason),
            value: _hasDraft,
            onChanged: draftBlockedReason == null ? (value) => _onDraftToggled(value ?? false) : null,
          ),
          if (_hasDraft) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: TextField(
                key: const ValueKey('extrude-draft-angle-field'),
                controller: _draftAngleController,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'Draft angle (°)'),
                onChanged: (_) => _emitChange(),
              ),
            ),
            if (_draftAngle == null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  'Enter an angle between 0 and 90',
                  style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12),
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SegmentedButton<bool>(
                key: const ValueKey('extrude-draft-direction'),
                segments: const [
                  ButtonSegment(value: true, label: Text('Outward')),
                  ButtonSegment(value: false, label: Text('Inward')),
                ],
                selected: {_draftOutward},
                onSelectionChanged: (selection) => _onDraftOutwardChanged(selection.first),
              ),
            ),
          ],
          // Prompt A4: Cut requires 1+ target bodies (Boss doesn't -
          // zero is a valid "start a new body" pick) - picking itself
          // happens in the 3D viewport behind this panel, driven by
          // [PartScreen], not by any field in here.
          if (_type == ExtrudeType.cut)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                widget.targetBodyCount == 0
                    ? 'Select at least one target body in the viewport'
                    : '${widget.targetBodyCount} target body/bodies selected',
                style: TextStyle(
                  color: widget.targetBodyCount == 0
                      ? Theme.of(context).colorScheme.error
                      : Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
            ),
          for (final notice in widget.notices) ToolNotice(notice, textKey: const ValueKey('extrude-notice')),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ToolPanelKeys(
                onConfirm: _canConfirm ? widget.onConfirm : null,
                onCancel: _onEscape,
              ),
              TextButton(
                  onPressed: widget.onCancel, child: const Text('Cancel')),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _canConfirm ? widget.onConfirm : null,
                child: const Text('Confirm'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
