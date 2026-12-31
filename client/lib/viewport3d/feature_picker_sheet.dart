import 'package:material_ui/material_ui.dart';

import 'find_field.dart';
import 'find_words.dart';
import 'svg_icon.dart';
import '../layout/adaptive_sheet.dart';
import '../layout/layout_mode.dart';

/// Actions available from the "Add" FAB's second-level Feature picker.
/// [extrude], (C3) [plane], (on-device feedback) [fillet], (Prompt E)
/// [chamfer], (Prompt F) [revolve], and [sweep] are all wired to a real
/// flow.
enum FeaturePickerAction {
  // A sketch on a plane or a flat face: no feature flow of its own, but it is where most of them start.
  newSketch,
  extrude,
  revolve,
  sweep,
  loft,
  plane,
  surface,
  // Phase 1 surfacing package: five new surface-producing tools, all
  // grouped into the existing "Surfacing" section alongside [surface]
  // ("Extrude Surface") below.
  planarSurface,
  revolveSurface,
  sweptSurface,
  loftSurface,
  ruledSurface,
  // Phase 2 surfacing package: Knit Surfaces/Offset Surface join the same
  // "Surfacing" section (both surface-producing); Thicken/Solid from
  // Surfaces get their own new "From Surfaces" section below it instead
  // (both solid-producing/surface-consuming - see that section's own doc
  // comment for why they don't belong in "Surfacing" itself).
  knitSurface,
  offsetSurface,
  thicken,
  solidFromSurfaces,
  fillet,
  chamfer,
  mirror,
  pattern,
  // Curve features: a Helix or an Intersection curve, each its own guided
  // flow (`part_screen.dart`'s own `_startHelix`/`_startIntersectionCurve`)
  // opening [CurvePanel] in the matching [CurveMode] (no toggle between them) - grouped with
  // "Sketch-based" since a Curve feature is a construction geometry source
  // in the same family, not with "Reference" (Plane) or "Surfacing".
  helix,
  intersectionCurve,
  // Points and lines anywhere in space (`docs/3d-sketch-scope.md`), only when the server lists `sketch_3d`.
  sketch3D,
  // A Spring (a compression spring as one Body, from its numbers) - next to Helix, its nearest
  // relative; `part_screen.dart`'s `_startSpring` opens [SpringPanel].
  spring,
  // A Fill Surface (grouped with "Surfacing" - it produces a Surface, same
  // as every other entry there) - opens [FillSurfacePanel] from whatever
  // 2-4 boundary-capable entities (Sketch lines/arcs/circles/ellipses/
  // splines, or existing Curve features) are already selected.
  fillSurface,
  // Boolean family, first entry.
  merge,
  // Boolean family, Subtract/Common.
  subtract,
  common,
  // Boolean family, fourth/last entry.
  split,
  // Direct Editing family - all five were previously ambient-entry-only
  // (`selection_actions.dart`'s `contextActionsFor`, reachable only once a
  // Body/face was already selected) with no guided "Add" FAB entry at all;
  // each now starts the same picking flow that entry point already has
  // (`part_screen.dart`'s own `_start*Picker` functions), just reachable
  // from here first too.
  deleteBody,
  scaleBody,
  moveBody,
  deleteFace,
  moveFace,
  // Shell: body-first face-picking Direct Edit tool - opens the Shell panel
  // straight away and the faces to open are picked from inside it.
  shell,
  // A Sketch laid on a curved face (`part_screen.dart`'s `_wrapSelectedFeature`).
  wrap,
  // Members along the lines of sketches (`lib/fabrication`).
  fabrication,
}

/// Shows the fly-up bottom sheet listing every feature type the "Add" FAB's
/// Feature entry offers - same drag-handle/rounded-top-corner shape as
/// [showPlaneContextSheet], so both Stage 19b fly-ups feel consistent.
///
/// A search field at the top looks through all of them. The [recent] ones are a row under it. Under it [kFeatureGroups], each a section that opens (all closed at first: open, they are more
/// rows than fit most screens), in two columns that scroll on their own, so opening one in a column does not move the other's.
///
/// [offered]: whether the server lists a feature; an entry that [FeatureEntrySpec.needs] one it does not list is left out.
Future<FeaturePickerAction?> showFeaturePickerSheet(
  BuildContext context, {
  bool Function(String feature)? offered,
  List<FeaturePickerAction> recent = const [],
}) {
  return showAdaptiveSheet<FeaturePickerAction>(
    context: context,
    // C3: added a sixth entry (Plane) - scroll-controlled so this sheet can
    // grow past its old fixed-fraction default height instead of clipping/
    // overflowing on a short viewport (a small phone in landscape, or a
    // split-screen window) the way a fixed-size six-row sheet otherwise
    // risks doing.
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (context) => _FeaturePicker(offered: offered, recent: recent),
  );
}

class _FeaturePicker extends StatefulWidget {
  const _FeaturePicker({required this.offered, required this.recent});

  final bool Function(String feature)? offered;
  final List<FeaturePickerAction> recent;

  @override
  State<_FeaturePicker> createState() => _FeaturePickerState();
}

class _FeaturePickerState extends State<_FeaturePicker> {
  String _typed = '';

  @override
  Widget build(BuildContext context) {
      final offered = widget.offered, recent = widget.recent;
      final desktop = LayoutModeScope.isDesktop(context);
      final keyboard = desktop ? 0.0 : MediaQuery.viewInsetsOf(context).bottom;
      final columnAreaHeight = (MediaQuery.sizeOf(context).height - keyboard) * 0.6;
      final searching = _typed.trim().isNotEmpty;
      final found = searching ? featuresFound(_typed, offered ?? (_) => false) : const <FeatureEntrySpec>[];
      final lately = recentFeatureEntries(recent, offered ?? (_) => false);
      Widget column(List<FeatureGroupSpec> groups) => Expanded(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final group in groups) _FeatureSection(group: group, offered: offered ?? (_) => false),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          );
      return Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: _DragHandle(),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: FindField(
                key: const ValueKey('picker-find'),
                hint: 'Search features',
                autofocus: desktop, // On a phone the keyboard would hide the list.
                onChanged: (typed) => setState(() => _typed = typed),
                onSubmitted: (typed) {
                  if (typed.trim().isEmpty) return;
                  if (featuresFound(typed, offered ?? (_) => false).firstOrNull case final first?) Navigator.of(context).pop(first.action);
                },
              ),
            ),
            if (lately.isNotEmpty && !searching) _RecentRow(entries: lately),
            // On a low screen it gives way to the row above.
            Flexible(
              child: SizedBox(
                height: columnAreaHeight,
                child: searching ? _Found(entries: found, typed: _typed) : Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    column(kFeatureGroups.sublist(0, kFeaturePickerLeftColumnGroups)),
                    column(kFeatureGroups.sublist(kFeaturePickerLeftColumnGroups)),
                  ],
                ),
              ),
            ),
          ],
        ),
        ),
      );
  }
}

/// What the search found, in one list.
class _Found extends StatelessWidget {
  const _Found({required this.entries, required this.typed});

  final List<FeatureEntrySpec> entries;
  final String typed;

  @override
  Widget build(BuildContext context) => entries.isEmpty
      ? Center(child: Text('No feature found for “${typed.trim()}”', key: const ValueKey('picker-found-none')))
      : ListView(
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          children: [
            for (final entry in entries)
              ListTile(
                key: ValueKey('picker-found-${entry.label}'),
                dense: true,
                leading: SvgIcon(entry.icon),
                title: Text(entry.label),
                onTap: () => Navigator.of(context).pop(entry.action),
              ),
          ],
        );
}

/// One feature the picker (and the phone Start menu's Features tab) offers.
class FeatureEntrySpec {
  const FeatureEntrySpec(this.label, this.icon, this.action, {this.needs, this.also = ''});

  final String label;
  final String icon;
  final FeaturePickerAction action;

  /// What the server must list for this to be offered, or null.
  final String? needs;

  /// Words of other programs that a search finds it by.
  final String also;
}

/// A titled run of [FeatureEntrySpec]s.
class FeatureGroupSpec {
  const FeatureGroupSpec(this.title, this.entries);

  final String title;
  final List<FeatureEntrySpec> entries;

  /// The [entries] a server that lists what [offered] says yes to can do.
  List<FeatureEntrySpec> entriesOn(bool Function(String feature) offered) =>
      [for (final e in entries) if (e.needs == null || offered(e.needs!)) e];
}

/// How many of [kFeatureGroups] the picker puts in its left column (the rest go right).
const int kFeaturePickerLeftColumnGroups = 3;

/// Every feature, grouped by what it does to the part. The one table behind [showFeaturePickerSheet], the Start menu's Features tab
/// (`docs/touch-viewport-ux-plan.md` section 3) and, of [kRibbonFeatures], the desktop ribbon's, so they cannot drift. The owner approved the
/// groups and their order (`docs/fabrications-worker-briefs.md`, brief D2).
const List<FeatureGroupSpec> kFeatureGroups = [
  FeatureGroupSpec('Start', [
    FeatureEntrySpec('New Sketch', 'assets/icons/feature/feature_new_sketch.svg', FeaturePickerAction.newSketch, also: '2D draw drawing'),
    FeatureEntrySpec('3D Sketch', 'assets/icons/feature/feature_sketch_3d.svg', FeaturePickerAction.sketch3D, needs: 'sketch_3d', also: 'space wireframe'),
    FeatureEntrySpec('Plane', 'assets/icons/feature/feature_plane.svg', FeaturePickerAction.plane, also: 'datum workplane work reference offset'),
  ]),
  FeatureGroupSpec('Create', [
    FeatureEntrySpec('Extrude', 'assets/icons/feature/feature_extrude.svg', FeaturePickerAction.extrude, also: 'boss base pad cut pocket hole extrusion push pull'),
    FeatureEntrySpec('Revolve', 'assets/icons/feature/feature_revolve.svg', FeaturePickerAction.revolve, also: 'lathe turned spin shaft groove rotate revolution'),
    FeatureEntrySpec('Sweep', 'assets/icons/feature/feature_sweep.svg', FeaturePickerAction.sweep, also: 'pipe swept follow path rib slot'),
    FeatureEntrySpec('Loft', 'assets/icons/feature/feature_loft.svg', FeaturePickerAction.loft, also: 'blend transition multi-section'),
    FeatureEntrySpec('Wrap', 'assets/icons/feature/feature_wrap.svg', FeaturePickerAction.wrap, also: 'emboss engrave deboss text project'),
    FeatureEntrySpec('Fabrication', 'assets/icons/feature/feature_fabrication.svg', FeaturePickerAction.fabrication, needs: 'fabrications', also: 'weldment frame generator structural structure member steel tube tubing pipe profile section beam channel angle box truss SHS RHS CHS joint trim mitre'),
    FeatureEntrySpec('Spring', 'assets/icons/feature/feature_spring.svg', FeaturePickerAction.spring, also: 'coil compression'),
  ]),
  FeatureGroupSpec('Modify', [
    FeatureEntrySpec('Fillet', 'assets/icons/feature/feature_fillet.svg', FeaturePickerAction.fillet, also: 'round radius rounded blend edge'),
    FeatureEntrySpec('Chamfer', 'assets/icons/feature/feature_chamfer.svg', FeaturePickerAction.chamfer, also: 'bevel edge'),
    FeatureEntrySpec('Shell', 'assets/icons/feature/feature_shell.svg', FeaturePickerAction.shell, also: 'hollow thin wall thickness'),
    FeatureEntrySpec('Scale Body', 'assets/icons/feature/feature_scale.svg', FeaturePickerAction.scaleBody, also: 'resize size enlarge shrink'),
    FeatureEntrySpec('Move Face', 'assets/icons/feature/feature_move_face.svg', FeaturePickerAction.moveFace, also: 'push pull press offset direct'),
    FeatureEntrySpec('Delete Face', 'assets/icons/feature/feature_delete_face.svg', FeaturePickerAction.deleteFace, also: 'remove heal defeature direct'),
  ]),
  FeatureGroupSpec('Copy and combine', [
    FeatureEntrySpec('Mirror', 'assets/icons/feature/feature_mirror.svg', FeaturePickerAction.mirror, also: 'symmetry symmetric reflect flip'),
    FeatureEntrySpec('Pattern', 'assets/icons/feature/feature_pattern.svg', FeaturePickerAction.pattern, also: 'array linear circular rectangular copy repeat'),
    FeatureEntrySpec('Move/Copy Body', 'assets/icons/feature/feature_move_body.svg', FeaturePickerAction.moveBody, also: 'translate rotate transform duplicate'),
    FeatureEntrySpec('Merge', 'assets/icons/feature/feature_merge.svg', FeaturePickerAction.merge, also: 'combine join union boolean add fuse'),
    FeatureEntrySpec('Subtract', 'assets/icons/feature/feature_merge.svg', FeaturePickerAction.subtract, also: 'combine cut difference boolean remove'),
    FeatureEntrySpec('Common', 'assets/icons/feature/feature_merge.svg', FeaturePickerAction.common, also: 'combine intersect intersection boolean'),
    FeatureEntrySpec('Split', 'assets/icons/feature/feature_split.svg', FeaturePickerAction.split, also: 'divide slice cut partition'),
    FeatureEntrySpec('Delete Body', 'assets/icons/feature/feature_delete_body.svg', FeaturePickerAction.deleteBody, also: 'remove keep'),
  ]),
  FeatureGroupSpec('Curves', [
    FeatureEntrySpec('Helix', 'assets/icons/feature/feature_helix.svg', FeaturePickerAction.helix, also: 'spiral coil thread screw'),
    FeatureEntrySpec('Intersection Curve', 'assets/icons/feature/feature_intersection_curve.svg', FeaturePickerAction.intersectionCurve, also: 'cross section'),
  ]),
  FeatureGroupSpec('Surfaces', [
    FeatureEntrySpec('Extrude Surface', 'assets/icons/feature/feature_surface.svg', FeaturePickerAction.surface, also: 'sheet extruded'),
    FeatureEntrySpec('Planar Surface', 'assets/icons/feature/feature_planar_surface.svg', FeaturePickerAction.planarSurface, also: 'flat patch'),
    FeatureEntrySpec('Revolve Surface', 'assets/icons/feature/feature_revolve.svg', FeaturePickerAction.revolveSurface, also: 'revolved'),
    FeatureEntrySpec('Swept Surface', 'assets/icons/feature/feature_sweep.svg', FeaturePickerAction.sweptSurface, also: 'sweep'),
    FeatureEntrySpec('Loft Surface', 'assets/icons/feature/feature_loft.svg', FeaturePickerAction.loftSurface, also: 'lofted blend boundary'),
    FeatureEntrySpec('Ruled Surface', 'assets/icons/feature/feature_ruled_surface.svg', FeaturePickerAction.ruledSurface, also: 'draft tangent flange'),
    FeatureEntrySpec('Knit Surfaces', 'assets/icons/feature/feature_knit.svg', FeaturePickerAction.knitSurface, also: 'sew stitch join'),
    FeatureEntrySpec('Offset Surface', 'assets/icons/feature/feature_offset_surface.svg', FeaturePickerAction.offsetSurface, also: 'copy parallel'),
    FeatureEntrySpec('Fill Surface', 'assets/icons/feature/feature_surface.svg', FeaturePickerAction.fillSurface, also: 'filled patch cap boundary'),
    FeatureEntrySpec('Thicken', 'assets/icons/feature/feature_thicken.svg', FeaturePickerAction.thicken, also: 'thickness solid'),
    FeatureEntrySpec('Solid from Surfaces', 'assets/icons/feature/feature_solid_from_surfaces.svg', FeaturePickerAction.solidFromSurfaces, also: 'stitch enclose fill'),
  ]),
];

/// Those of [kFeatureGroups] that [typed] finds, by their names and by what other programs call them.
List<FeatureEntrySpec> featuresFound(String typed, bool Function(String feature) offered) => findIn(
      typed,
      kFeatureGroups.expand((group) => group.entriesOn(offered)),
      label: (entry) => entry.label,
      also: (entry) => [entry.also],
    );

/// The features on the desktop ribbon's Features tab, in the groups and the order of [kFeatureGroups]; the rest are under "All features".
const Set<FeaturePickerAction> kRibbonFeatures = {
  FeaturePickerAction.newSketch,
  FeaturePickerAction.sketch3D,
  FeaturePickerAction.plane,
  FeaturePickerAction.extrude,
  FeaturePickerAction.revolve,
  FeaturePickerAction.sweep,
  FeaturePickerAction.loft,
  FeaturePickerAction.wrap,
  FeaturePickerAction.fabrication,
  FeaturePickerAction.fillet,
  FeaturePickerAction.chamfer,
  FeaturePickerAction.shell,
  FeaturePickerAction.moveFace,
  FeaturePickerAction.mirror,
  FeaturePickerAction.pattern,
  FeaturePickerAction.moveBody,
  FeaturePickerAction.merge,
  FeaturePickerAction.subtract,
  FeaturePickerAction.common,
  FeaturePickerAction.split,
};

/// The entry of [kFeatureGroups] that starts [action].
FeatureEntrySpec featureEntryOf(FeaturePickerAction action) =>
    kFeatureGroups.expand((group) => group.entries).firstWhere((entry) => entry.action == action);

/// What the row of the features used last shows: of [recent], those that a server that lists what [offered] says yes to can do.
List<FeatureEntrySpec> recentFeatureEntries(List<FeaturePickerAction> recent, bool Function(String feature) offered) =>
    FeatureGroupSpec(kRecentFeaturesTitle, [for (final action in recent) featureEntryOf(action)]).entriesOn(offered);

const String kRecentFeaturesTitle = 'Recently used';

class _RecentRow extends StatelessWidget {
  const _RecentRow({required this.entries});

  final List<FeatureEntrySpec> entries;

  @override
  Widget build(BuildContext context) => Padding(
        key: const ValueKey('picker-recent'),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(kRecentFeaturesTitle, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final entry in entries)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ActionChip(
                        key: ValueKey('picker-recent-${entry.label}'),
                        avatar: SvgIcon(entry.icon),
                        label: Text(entry.label),
                        onPressed: () => Navigator.of(context).pop(entry.action),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      );
}

/// One collapsible group of Feature entries - mirrors the old build tree panel's
/// own Bodies/Planes `ExpansionTile` convention (dense, compact visual
/// density, a section-weight title) rather than inventing a new grouping
/// widget. Every section starts collapsed: opened fully expanded, the
/// sheet showed more rows than fit most viewports at once.
class _FeatureSection extends StatelessWidget {
  final FeatureGroupSpec group;
  final bool Function(String feature) offered;

  const _FeatureSection({required this.group, required this.offered});

  @override
  Widget build(BuildContext context) {
    return ExpansionTile(
      initiallyExpanded: false,
      dense: true,
      visualDensity: VisualDensity.compact,
      title: Text(
        group.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
      children: [
        for (final entry in group.entriesOn(offered))
          ListTile(
            leading: SvgIcon(entry.icon),
            title: Text(entry.label),
            onTap: () => Navigator.of(context).pop(entry.action),
          ),
      ],
    );
  }
}

class _DragHandle extends StatelessWidget {
  const _DragHandle();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 32,
      height: 4,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(2),
      ),
    );
  }
}
