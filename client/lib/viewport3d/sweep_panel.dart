import 'package:material_ui/material_ui.dart';

import 'resizable_tool_panel.dart';
import 'svg_icon.dart';
import 'keyboard_shortcuts.dart';
import 'thin_wall_controls.dart';
import 'tool_notice.dart';

export 'thin_wall_controls.dart' show ThicknessDirection;

/// The "boss" or "cut" choice for a Sweep - Boss/Cut parity with
/// Extrude/Revolve (this feature's own resolved decision) - mirrors
/// `revolve_panel.dart`'s [RevolveMode] exactly, as its own separate enum
/// rather than a shared one, matching this codebase's "each Feature type
/// owns its own enum" convention.
enum SweepMode {
  boss,
  cut;

  String get apiValue => name;

  static SweepMode fromApiValue(String value) => SweepMode.values
      .firstWhere((m) => m.apiValue == value, orElse: () => SweepMode.boss);
}

/// The bottom-sheet-style panel [PartScreen] opens for Sweep - structurally
/// mirrors [RevolvePanel]'s Boss/Cut toggle + target-body-count session shape,
/// substituting a read-only path summary line for the angle field: unlike
/// Revolve's axis (picked live while its panel is open), a Sweep's path is
/// picked once, before this panel ever opens (see [PartScreen]'s
/// path-picking flow) and never re-picked for the rest of the create/edit
/// session (create-time-only picking, same as [profileRefs] already is) - so
/// there is nothing about the path for this panel to let the user change.
///
/// Every value change is reported immediately via [onChanged] - debouncing
/// the resulting PATCH/POST and mesh refresh is [PartScreen]'s job, not this
/// widget's, same as [RevolvePanel].
class SweepPanel extends StatefulWidget {
  /// 'Sweep' when creating a brand-new Feature (default), 'Edit Sweep' when
  /// [PartScreen] opened this to edit an already-existing one instead -
  /// purely a label, same convention as [RevolvePanel.title].
  final String title;

  /// On-device feedback ("the tooltip at the top of the screen blocks the
  /// FABs"): see [ResizableToolPanel]'s own doc comment - the target-body-
  /// picking banner text, now shown in the title row instead of a separate
  /// floating banner.
  final String? tooltip;

  final SweepMode initialMode;

  /// How many path segments were picked, and whether they form a closed
  /// (looping) path or an open one - both confirmed in scope, see
  /// `app.document.models.SweepFeature`'s own docstring. Purely
  /// informational (no field here changes it).
  final int pathSegmentCount;
  final bool pathIsClosed;

  /// How many target bodies are currently picked in the 3D viewport - same
  /// meaning and same live-read convention as [RevolvePanel.targetBodyCount].
  /// Drives Cut's "requires 1+" rule below.
  final int targetBodyCount;

  /// The stored wall thickness when editing a thin Sweep; null: solid.
  final double? initialThickness;
  final ThicknessDirection initialThicknessDirection;

  /// Whether the server can sweep a wall. Nothing is shown when it cannot.
  final bool offersThin;

  /// The Sketch has no closed shape but one open line, so Thin is on for good. Can turn true while the panel is open.
  final bool openProfile;

  /// The Sketch has an open line beside its closed shape, which is not used.
  final bool openLineIgnored;

  /// [thickness] is null for a solid sweep; [thicknessDirection] only matters when it is set. Not called while Thin is on without a usable
  /// thickness: the preview would silently turn solid.
  final void Function(SweepMode mode, double? thickness, ThicknessDirection thicknessDirection) onChanged;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  const SweepPanel({
    super.key,
    this.title = 'Sweep',
    this.tooltip,
    this.initialMode = SweepMode.boss,
    this.initialThickness,
    this.initialThicknessDirection = ThicknessDirection.outward,
    this.offersThin = false,
    this.openProfile = false,
    this.openLineIgnored = false,
    required this.pathSegmentCount,
    required this.pathIsClosed,
    required this.targetBodyCount,
    required this.onChanged,
    required this.onConfirm,
    required this.onCancel,
  });

  @override
  State<SweepPanel> createState() => _SweepPanelState();
}

class _SweepPanelState extends State<SweepPanel> {
  late SweepMode _mode;
  late bool _isThin;
  late final TextEditingController _thicknessController;
  late ThicknessDirection _thicknessDirection;

  @override
  void initState() {
    super.initState();
    _mode = widget.initialMode;
    _isThin = widget.initialThickness != null;
    final thickness = widget.initialThickness ?? 2.0;
    _thicknessController =
        TextEditingController(text: thickness == thickness.roundToDouble() ? thickness.toStringAsFixed(0) : '$thickness');
    _thicknessDirection = widget.initialThicknessDirection;
    // On-device feedback ("a preview of the body should be shown after the
    // user confirms the path selection... the preview currently only
    // generates after the user clicks somewhere on the screen"): mirrors
    // ExtrudePanel/RevolvePanel's own identical fix - onChanged was only
    // ever wired to this panel's own SegmentedButton callback, never fired
    // for the initial value this panel opens with.
    _reportAfterBuild();
  }

  void _reportAfterBuild() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _report();
      });

  @override
  void didUpdateWidget(SweepPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.openProfile && !oldWidget.openProfile) _reportAfterBuild();
  }

  @override
  void dispose() {
    _thicknessController.dispose();
    super.dispose();
  }

  bool get _wall => _isThin || widget.openProfile;

  /// The wall thickness, or null when there is no wall or the field holds no number above 0.
  double? get _thickness {
    if (!_wall) return null;
    final value = double.tryParse(_thicknessController.text);
    return value == null || value <= 0 ? null : value;
  }

  void _report() {
    if (_wall && _thickness == null) return;
    widget.onChanged(_mode, _thickness, _thicknessDirection);
  }

  void _emitChange() {
    setState(() {});
    _report();
  }

  /// Confirm is disabled for a Cut with nothing picked yet (mirrors
  /// [RevolvePanel]'s own rule) - Boss has no target-body requirement, 0
  /// selected is exactly how a Boss starts a brand-new Body. The path is
  /// always already valid by the time this panel is showing (the
  /// path-picking flow that preceded it only ever hands over a confirmed,
  /// resolvable path - see [PartScreen]'s own path-picking state), so there
  /// is no path-validity condition to gate on here.
  bool get _canConfirm =>
      !(_mode == SweepMode.cut && widget.targetBodyCount == 0) && (!_wall || _thickness != null);

  void _onModeChanged(SweepMode mode) {
    _mode = mode;
    _emitChange();
  }

  @override
  Widget build(BuildContext context) {
    return ResizableToolPanel(
      title: widget.title,
      tooltip: widget.tooltip,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SegmentedButton<SweepMode>(
            segments: const [
              ButtonSegment(
                value: SweepMode.boss,
                label: Text('Boss'),
                icon: SvgIcon('assets/icons/feature/feature_boss.svg'),
              ),
              ButtonSegment(
                value: SweepMode.cut,
                label: Text('Cut'),
                icon: SvgIcon('assets/icons/feature/feature_cut.svg'),
              ),
            ],
            selected: {_mode},
            onSelectionChanged: (selection) => _onModeChanged(selection.first),
          ),
          const SizedBox(height: 12),
          Text(
            'Path: ${widget.pathSegmentCount} segment'
            '${widget.pathSegmentCount == 1 ? '' : 's'}, '
            '${widget.pathIsClosed ? 'closed' : 'open'}',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 12,
            ),
          ),
          if (widget.openLineIgnored) const OpenLineIgnoredNote(),
          if (widget.offersThin)
            ThinWallControls(
              title: 'Thin wall',
              isThin: _isThin,
              onThinChanged: (value) {
                _isThin = value;
                _emitChange();
              },
              locked: widget.openProfile,
              lockedHint: 'An open line sweeps as a wall',
              labels: widget.openProfile ? ThinWallLabels.openLine : ThinWallLabels.closed,
              controller: _thicknessController,
              direction: _thicknessDirection,
              onDirectionChanged: (direction) {
                _thicknessDirection = direction;
                _emitChange();
              },
              onChanged: _emitChange,
            ),
          // Mirrors RevolvePanel's own Cut target-body status line -
          // picking itself happens in the 3D viewport behind this
          // panel, driven by PartScreen, not by any field in here.
          if (_mode == SweepMode.cut)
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
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ToolPanelKeys(onConfirm: _canConfirm ? widget.onConfirm : null, onCancel: widget.onCancel),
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
