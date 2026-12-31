import '../api/document_api_client.dart';
import '../viewport3d/feature_tree_helpers.dart' show featureDisplayName;
import '../viewport3d/tree_multi_select_controller.dart' show TreeMultiSelectKeys;

/// The assembly tree's logic: no widgets, no network. It turns an [AssemblyTreeResponseDto]
/// (`GET /parts/{id}/assembly-tree`) into the flat list of rows a tree draws, following `docs/assembly-tree/spec.md`
/// (sections 3 to 8, and 11 to 14) rule for rule; `docs/assembly-tree/vectors.json` (version 4) pins the results.
///
/// Everything is linear in the number of nodes: the names, groups and keys are worked out once per load, and
/// [visibleRows] walks only what is open (the unsaved counts below each node are cached until the unsaved set changes).
/// Two ids are involved: a row *key* (spec section 8) names a row and survives a refresh; `resolvedPartId` is session-local and
/// never part of a key.

/// The one state slot of a row, most severe first within each of its two scales. [wire] is the spelling in the spec and the vectors.
///
/// An occurrence or group row (spec section 5) shows one of `missing` ... `fullyConstrained`. A row of the live part (spec section 13) shows one
/// of `lostReference` ... `hidden`: a feature the first that applies, a body, surface, curve or default plane [hidden] or nothing; a folder never
/// has one. Both scales end in [none]. [isLiveState] tells them apart; [occurrenceStates] is section 5's list in its order.
enum AssemblyRowState {
  missing('missing'),
  cycle('cycle'),
  broken('broken'),
  overConstrained('over_constrained'),
  near('near'),
  unsaved('unsaved'),
  underConstrained('under_constrained'),
  fixed('fixed'),
  fullyConstrained('fully_constrained'),

  /// The live part's scale (spec section 13), most severe first.
  lostReference('lost_reference'),
  movedReference('moved_reference'),
  pendingDetail('pending_detail'),
  rolledBack('rolled_back'),
  hidden('hidden'),
  none('none');

  final String wire;
  const AssemblyRowState(this.wire);

  /// One of the live part's states (spec section 13), not section 5's.
  bool get isLiveState => index >= lostReference.index && this != none;

  /// Spec section 5's states, in its order (what the vectors' `states` list).
  static List<AssemblyRowState> get occurrenceStates => [
        for (final s in values)
          if (!s.isLiveState) s
      ];
}

/// What a row is (spec sections 7 and 13). [wire] is the spelling in the spec and the vectors.
enum AssemblyRowKind {
  root('root'),
  assembly('assembly'),
  part('part'),
  missing('missing'),
  group('group'),

  /// A feature: a fetched feature under a part row (read-only, spec section 7), or a feature of the live part ([AssemblyTreeRow.live]: its
  /// `type`, state slot and actions; spec section 13).
  feature('feature'),
  matesFolder('mates_folder'),
  patternsFolder('patterns_folder'),

  /// A user folder of an assembly level (spec section 15, version 5): some of the level's placed components, named by the person. Its key is
  /// `<level key>#folder:<id>`; open, it lists its members (grouped among themselves). Not the Mates / Patterns / live part's folders.
  folder('folder'),

  /// A mate or a pattern listed under its level's folder (spec section 14): supplied by the host with [AssemblyTreeModel.setFolderItems]
  /// once it has read that level's `/mates` or `/component-patterns`. Its state is [AssemblyTreeRow.itemState].
  mate('mate'),
  pattern('pattern'),

  /// The live part's folders (spec section 13): they open like a group and never match a filter. [originFolder] is the live row's first
  /// child (version 7: the origin point, the three axes and the three default planes); Planes holds only the plane features.
  originFolder('origin_folder'),
  bodiesFolder('bodies_folder'),
  planesFolder('planes_folder'),
  surfacesFolder('surfaces_folder'),
  curvesFolder('curves_folder'),

  /// The bodies of one fabrication, in the Bodies folder: its members, under a row of their own (key `K#bodies:<feature id>`). Only listed
  /// for bodies that the host gave a group ([AssemblyLiveItem.group]).
  bodyGroup('body_group'),

  /// What the live part's folders hold: its bodies, surfaces and curves (from `GET /mesh`), and the Origin's items (version 7: the origin
  /// point `K#point:origin`, the axes `K#axis:x` / `y` / `z`, the three default planes `K#plane:xy`...).
  body('body'),
  surface('surface'),
  curve('curve'),
  originPoint('origin_point'),
  originAxis('origin_axis'),
  defaultPlane('default_plane'),

  /// The live part's rollback bar (spec section 13, version 5), key `K#rollback`: among the live part's features, directly before the first
  /// rolled-back one, else after the last; listed whenever the live part has a feature and no filter is on. Drawn as a thin bar.
  rollbackBar('rollback_bar');

  final String wire;
  const AssemblyRowKind(this.wire);

  /// One of the live part's folders (Origin, Bodies, Planes, Surfaces, Curves).
  bool get isLiveFolder =>
      this == originFolder ||
      this == bodiesFolder ||
      this == bodyGroup ||
      this == planesFolder ||
      this == surfacesFolder ||
      this == curvesFolder;

  /// A body, surface or curve row (the bar: Hide / Show, Zoom, More).
  bool get isLiveItem => this == body || this == surface || this == curve;

  /// One of the seven rows in an Origin folder (version 7): the point, an axis or a default plane.
  bool get isOriginItem => this == originPoint || this == originAxis || this == defaultPlane;
}

/// What a picker says about a row ([AssemblyPicker]).
enum AssemblyPickState { none, pickable, picked, locked }

/// A row's place against the focus (B3, `docs/assembly-tree-overhaul-scope.md` section 4): see [AssemblyTreeModel.focusRoleOf].
enum AssemblyFocusRole {
  /// Nothing is focused (the whole assembly is the working level).
  none,

  /// The focused row itself.
  focused,

  /// Below the focused row: the viewport draws it opaque, the tree marks it with the rail.
  inside,

  /// The root, or a row (or group) the way down to the focused row passes: context, not dimmed.
  ancestor,

  /// Anywhere else: the viewport fades it, the tree dims it, and a tap offers "Focus here".
  outside,
}

enum AssemblyBubbleLevel { error, warning, unsaved }

/// The count a collapsed row shows (spec section 6): at most one per row, the most severe level that has anything.
class AssemblyBubble {
  final AssemblyBubbleLevel level;
  final int count;
  const AssemblyBubble(this.level, this.count);

  @override
  bool operator ==(Object other) => other is AssemblyBubble && other.level == level && other.count == count;

  @override
  int get hashCode => Object.hash(level, count);

  @override
  String toString() => 'AssemblyBubble(${level.name}, $count)';
}

/// A Feature under a part row: its id (kept in the file, so it is a stable key part) and the label the tree shows.
class AssemblyFeature {
  final String id;
  final String label;
  const AssemblyFeature(this.id, this.label);
}

/// The state slot of a mate or pattern item row (spec section 14), in the spec's order: [lost] and [broken] are red, [held] and [near]
/// amber, [suppressed] dimmed. A held mate reads [held] even when its listing says `broken` (owner, 25 Nov: C1 review, answer (a)). [wire] is the spelling in the spec and the vectors. Its own enum (not [AssemblyRowState]) so that the
/// views' switches over the row states stay as they are; an item row's [AssemblyTreeRow.state] is [AssemblyRowState.none].
enum AssemblyItemState {
  lost('lost'),
  held('held'),
  broken('broken'),
  near('near'),
  suppressed('suppressed'),
  none('none');

  final String wire;
  const AssemblyItemState(this.wire);

  /// Red: what `:errors` finds.
  bool get isError => this == lost || this == broken;

  /// Amber: what `:warnings` finds.
  bool get isWarning => this == near || this == held;
}

/// A mate or a pattern under its level's Mates or Patterns folder (spec section 14).
///
/// The spec's input ([AssemblyFolderItem.spec], [AssemblyFolderItem.fromJson]): the label and the `/mates` listing's `status`, `held`, `lost`
/// and `suppressed` (a pattern: `suppressed`), from which [state] follows, and so the row's colour. Two things only the app draws ride along and
/// change no rule: [note], the second line (a phone row) or the dimmed text after the label (a desktop row), and [followed], an info icon for
/// a mate whose reference was re-found after an edit. (C2 moved the callers here and dropped A4's `tone` form.)
class AssemblyFolderItem {
  final String id;
  final String label;
  final String? note;
  final bool suppressed;

  /// A reference of the mate was re-found after an edit (the app's info line); no part of [state].
  final bool followed;

  /// The `/mates` listing's `status`: `ok`, `near` or `broken` (a pattern: `ok`).
  final String status;

  /// The mate is held out of every solve until its references are confirmed (the listing's `held`).
  final bool held;

  /// A reference of the mate is lost (the listing's `lost_references` is not empty).
  final bool lost;

  /// The spec's item input (section 14), with the app's [note] and [followed].
  const AssemblyFolderItem.spec({
    required this.id,
    required this.label,
    this.status = 'ok',
    this.suppressed = false,
    this.held = false,
    this.lost = false,
    this.note,
    this.followed = false,
  });

  /// One entry of the vectors' `items` (`{id, label, status, suppressed, held, lost}`; a pattern `{id, label, suppressed}`).
  factory AssemblyFolderItem.fromJson(Map<String, dynamic> j) => AssemblyFolderItem.spec(
        id: j['id'] as String,
        label: j['label'] as String,
        status: j['status'] as String? ?? 'ok',
        suppressed: j['suppressed'] == true,
        held: j['held'] == true,
        lost: j['lost'] == true,
      );

  /// The one state the item row shows (spec section 14): lost > held > broken > near > suppressed > none, so a held mate is amber even when
  /// its listing says `broken`.
  AssemblyItemState get state {
    if (lost) return AssemblyItemState.lost;
    if (held) return AssemblyItemState.held;
    if (status == 'broken') return AssemblyItemState.broken;
    if (status == 'near') return AssemblyItemState.near;
    if (suppressed) return AssemblyItemState.suppressed;
    return AssemblyItemState.none;
  }
}

/// A feature of the live part (spec section 13): what the tree needs to draw its row. [lostReference] is the reason, or null when no reference is
/// lost, and [leftOut] why the last rebuild left the feature out, or null when it is there; the other flags are false when absent.
class AssemblyLiveFeature {
  final String id;
  final String label;

  /// The backend's feature `type` (`sketch`, `extrude`, `create_plane`...).
  final String type;
  final String? lostReference;
  final String? leftOut;
  final bool movedReference;
  final bool pendingDetail;
  final bool rolledBack;
  final bool hidden;

  const AssemblyLiveFeature({
    required this.id,
    required this.label,
    required this.type,
    this.lostReference,
    this.leftOut,
    this.movedReference = false,
    this.pendingDetail = false,
    this.rolledBack = false,
    this.hidden = false,
  });

  factory AssemblyLiveFeature.fromJson(Map<String, dynamic> j) => AssemblyLiveFeature(
        id: j['id'] as String,
        label: j['label'] as String,
        type: j['type'] as String,
        lostReference: j['lost_reference'] as String?,
        leftOut: j['left_out'] as String?,
        movedReference: j['moved_reference'] == true,
        pendingDetail: j['pending_detail'] == true,
        rolledBack: j['rolled_back'] == true,
        hidden: j['hidden'] == true,
      );

  /// The one state the row shows: the most severe that applies (spec section 13).
  AssemblyRowState get state {
    if (lostReference != null || leftOut != null) return AssemblyRowState.lostReference;
    if (movedReference) return AssemblyRowState.movedReference;
    if (pendingDetail) return AssemblyRowState.pendingDetail;
    if (rolledBack) return AssemblyRowState.rolledBack;
    if (hidden) return AssemblyRowState.hidden;
    return AssemblyRowState.none;
  }
}

/// A body, surface or curve of the live part.
class AssemblyLiveItem {
  final String id;
  final String label;
  final bool hidden;

  /// For a body that is listed with others under a row of their own: that row's id (the feature's) and label.
  final ({String id, String label})? group;
  const AssemblyLiveItem(this.id, this.label, {this.hidden = false, this.group});

  factory AssemblyLiveItem.fromJson(Map<String, dynamic> j) =>
      AssemblyLiveItem(j['id'] as String, j['label'] as String, hidden: j['hidden'] == true);
}

/// The live part's inputs (spec section 13): the row that is live, its features in build order, and what its folders hold.
class AssemblyLivePart {
  /// The live row's key: `""` for a part opened on its own.
  final String key;
  final List<AssemblyLiveFeature> features;
  final List<AssemblyLiveItem> bodies;
  final List<AssemblyLiveItem> surfaces;
  final List<AssemblyLiveItem> curves;

  /// Which of the Origin's seven items are hidden (version 7, the input `origin_items_hidden`): `origin`, `x`, `y`, `z`, `xy`, `xz`, `yz`.
  final Set<String> hiddenOriginItems;

  AssemblyLivePart(
    this.key, {
    List<AssemblyLiveFeature> features = const [],
    List<AssemblyLiveItem> bodies = const [],
    List<AssemblyLiveItem> surfaces = const [],
    List<AssemblyLiveItem> curves = const [],
    Set<String> hiddenOriginItems = const {},
  })  : features = List.unmodifiable(features),
        bodies = List.unmodifiable(bodies),
        surfaces = List.unmodifiable(surfaces),
        curves = List.unmodifiable(curves),
        hiddenOriginItems = Set.unmodifiable(hiddenOriginItems);

  /// The vectors' `live` object.
  factory AssemblyLivePart.fromJson(Map<String, dynamic> j) {
    List<T> list<T>(String k, T Function(Map<String, dynamic>) f) =>
        [for (final e in (j[k] as List? ?? const [])) f(e as Map<String, dynamic>)];
    final hidden = (j['origin_items_hidden'] as Map<String, dynamic>?) ?? const {};
    return AssemblyLivePart(
      j['key'] as String,
      features: list('features', AssemblyLiveFeature.fromJson),
      bodies: list('bodies', AssemblyLiveItem.fromJson),
      surfaces: list('surfaces', AssemblyLiveItem.fromJson),
      curves: list('curves', AssemblyLiveItem.fromJson),
      hiddenOriginItems: {
        for (final e in hidden.entries)
          if (e.value == true) e.key
      },
    );
  }

  List<AssemblyLiveFeature> get planeFeatures => [
        for (final f in features)
          if (f.type == 'create_plane') f
      ];
}

/// The picker modes of the build tree as rules (P1; the old panel had one widget flag each). While a picker is set on the model
/// ([AssemblyTreeModel.setPicker]) every feature, body, surface, curve and default-plane row carries a pick state ([AssemblyTreeRow.pick]):
/// pickable, picked, or locked with a reason ([AssemblyTreeRow.pickReason]). Folders and occurrence rows are not touched (a tree must still open).
/// The sets hold [TreeMultiSelectKeys] (`feature:<id>`, `body:<id>`...), because a single-body feature's body id is its feature id.
/// The Origin folder's items, in order (spec section 13, version 7): the id (as `origin_items_hidden` names it), the key suffix after the part
/// row's key, the row kind and the label.
const List<(String, String, AssemblyRowKind, String)> originItems = [
  ('origin', '#point:origin', AssemblyRowKind.originPoint, 'Origin point'),
  ('x', '#axis:x', AssemblyRowKind.originAxis, 'X axis'),
  ('y', '#axis:y', AssemblyRowKind.originAxis, 'Y axis'),
  ('z', '#axis:z', AssemblyRowKind.originAxis, 'Z axis'),
  ('xy', '#plane:xy', AssemblyRowKind.defaultPlane, 'XY plane'),
  ('xz', '#plane:xz', AssemblyRowKind.defaultPlane, 'XZ plane'),
  ('yz', '#plane:yz', AssemblyRowKind.defaultPlane, 'YZ plane'),
];

class AssemblyPicker {
  /// The banner that replaces the selection bar while the picker is open; null for a lock with nothing to pick.
  final String? banner;

  /// Several rows can be picked (they tick) rather than one.
  final bool multi;
  final Set<String> pickable;
  final Set<String> picked;

  /// Rows that say why they cannot be picked (a convert pick's later sketches).
  final Map<String, String> lockedReasons;

  /// Why every other row of those kinds is locked; null leaves them untouched.
  final String? otherReason;

  /// Owner decision D5 (spec section 13, version 7): the picker may pick any part's Origin rows - a mate picker or Measure. False (a
  /// feature picker): another part's Origin rows are locked, as a read-only feature row is.
  final bool takesOtherPartsOrigin;

  /// Origin O3a: which kinds of Origin row the picker takes (the point, an axis, a plane): the live part's are pickable (and, with
  /// [takesOtherPartsOrigin], every part's). Empty: none.
  final Set<AssemblyRowKind> originKinds;

  /// Why another part's Origin row is locked under a feature picker with no [otherReason] of its own (D5).
  static const String otherPartsOriginReasonText = "A feature can only use its own part's Origin";

  const AssemblyPicker({
    this.banner,
    this.multi = false,
    this.pickable = const {},
    this.picked = const {},
    this.lockedReasons = const {},
    this.otherReason,
    this.takesOtherPartsOrigin = false,
    this.originKinds = const {},
  });

  /// The sketch picker of a pending Extrude: only the eligible sketches are pickable, one pick.
  factory AssemblyPicker.sketch({
    required Iterable<String> eligibleSketchIds,
    String banner = 'Select a sketch to extrude',
    String ineligibleReason = 'Pick a sketch with a closed profile',
  }) =>
      AssemblyPicker(
        banner: banner,
        pickable: {for (final id in eligibleSketchIds) TreeMultiSelectKeys.feature(id)},
        otherReason: ineligibleReason,
      );

  /// The Mirror / Pattern source multi-picker: the eligible features tick.
  factory AssemblyPicker.sources({
    required Iterable<String> pickableFeatureIds,
    Iterable<String> pickedFeatureIds = const [],
    String banner = 'Select the source features',
    String ineligibleReason = 'This feature cannot be a source',
  }) =>
      AssemblyPicker(
        banner: banner,
        multi: true,
        pickable: {for (final id in pickableFeatureIds) TreeMultiSelectKeys.feature(id)},
        picked: {for (final id in pickedFeatureIds) TreeMultiSelectKeys.feature(id)},
        otherReason: ineligibleReason,
      );

  /// Convert Entities in the sketcher: the earlier sketches are pickable, the later ones locked with [laterReason], the rest with [lockedReason].
  factory AssemblyPicker.convert({
    required Iterable<String> pickableSketchIds,
    Iterable<String> pickedSketchIds = const [],
    Iterable<String> laterSketchIds = const [],
    String laterReason = 'This sketch comes after the one being edited',
    String lockedReason = 'Exit the sketch first',
    String banner = 'Pick a sketch to convert',
  }) =>
      AssemblyPicker(
        banner: banner,
        multi: true,
        pickable: {for (final id in pickableSketchIds) TreeMultiSelectKeys.feature(id)},
        picked: {for (final id in pickedSketchIds) TreeMultiSelectKeys.feature(id)},
        lockedReasons: {for (final id in laterSketchIds) TreeMultiSelectKeys.feature(id): laterReason},
        otherReason: lockedReason,
      );

  /// The sketcher's read-mostly lock: every row says [reason]; there is no banner.
  factory AssemblyPicker.locked(String reason) => AssemblyPicker(otherReason: reason);
}

/// One line of the tree (spec section 7).
class AssemblyTreeRow {
  /// The row key (spec section 8). Unique among the rows of one list.
  final String key;
  final AssemblyRowKind kind;
  final int depth;
  final String label;
  final AssemblyRowState state;
  final AssemblyBubble? bubble;

  /// Whether the row can open (a chevron). An open key on a row that cannot open is ignored: [open] is false.
  final bool expandable;
  final bool open;

  /// Members of a group, items in a folder; null for other rows.
  final int? count;

  /// The node's path for an occurrence row (`[]` for the root); null for group, feature and folder rows.
  /// Map it back to the node with [AssemblyTreeModel.nodeAtPath] for `dof`, `rigid_set`, `color`, `placements`...
  final List<String>? path;
  final bool hidden;
  final bool suppressed;

  /// With `status`: this assembly level's status could not be worked out (spec section 2), which is not the same as status not
  /// being asked for. Show "status unavailable", not healthy.
  final bool statusFailed;

  /// The Feature id of a feature row; null otherwise.
  final String? featureId;

  /// A mate or pattern item row (see [AssemblyFolderItem]): its id and note; null otherwise. [followed]: the item's info icon.
  final String? itemId;
  final String? note;
  final bool followed;

  /// A mate or pattern item row's state slot (spec section 14); null on every other row. ([state] is [AssemblyRowState.none] on an item row.)
  final AssemblyItemState? itemState;

  /// With a filter on (spec section 11): this row is a match, not just an ancestor listed to show where the match is. Always false
  /// without a filter, and for the root.
  final bool match;

  /// A row of the live part (spec section 13): its folders, features, bodies, surfaces, curves and default planes. Only these are editable and
  /// pickable; a feature row under another part has the same [kind] and is read-only.
  final bool live;

  /// The feature's `type` on a live feature row; null otherwise.
  final String? type;

  /// The reason a live feature's reference is lost (its tooltip and the bar's text); null otherwise.
  final String? lostReason;

  /// A live feature that the last rebuild left out: why. Its state is [AssemblyRowState.lostReference] (the red one), lost reference or not.
  final String? leftOutReason;

  /// What the model's picker says about this row ([AssemblyTreeModel.setPicker]) and, when it is locked, why.
  final AssemblyPickState pick;
  final String? pickReason;

  const AssemblyTreeRow({
    required this.key,
    required this.kind,
    required this.depth,
    required this.label,
    required this.state,
    this.bubble,
    this.expandable = false,
    this.open = false,
    this.count,
    this.path,
    this.hidden = false,
    this.suppressed = false,
    this.statusFailed = false,
    this.featureId,
    this.itemId,
    this.note,
    this.followed = false,
    this.itemState,
    this.match = false,
    this.live = false,
    this.type,
    this.lostReason,
    this.leftOutReason,
    this.pick = AssemblyPickState.none,
    this.pickReason,
  });

  /// A feature row of the live part (the build-order row or a plane feature in the Planes folder).
  bool get isLiveFeature => live && kind == AssemblyRowKind.feature;

  /// This row with [match] set (the filter's output; rows are immutable).
  AssemblyTreeRow withMatch(bool value) => _copy(match: value);

  /// This row with a picker's verdict.
  AssemblyTreeRow withPick(AssemblyPickState state, String? reason) => _copy(match: match, pick: state, pickReason: reason);

  AssemblyTreeRow _copy({required bool match, AssemblyPickState? pick, String? pickReason}) => AssemblyTreeRow(
        key: key,
        kind: kind,
        depth: depth,
        label: label,
        state: state,
        bubble: bubble,
        expandable: expandable,
        open: open,
        count: count,
        path: path,
        hidden: hidden,
        suppressed: suppressed,
        statusFailed: statusFailed,
        featureId: featureId,
        itemId: itemId,
        note: note,
        followed: followed,
        itemState: itemState,
        match: match,
        live: live,
        type: type,
        lostReason: lostReason,
        leftOutReason: leftOutReason,
        pick: pick ?? this.pick,
        pickReason: pick == null ? this.pickReason : pickReason,
      );

  @override
  String toString() => 'AssemblyTreeRow($key, ${kind.wire}, depth $depth, "$label", ${state.wire})';
}

/// The display-name rules (spec section 3), exposed for the pieces that need one of them alone. Static members of a class so they do not
/// collide with the older `occurrenceDisplayName` / `looksGeneratedName` the existing panel still uses.
class AssemblyTreeNaming {
  AssemblyTreeNaming._();

  static final RegExp _uuid = RegExp(r'^[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}$');
  static final RegExp _prefixedHex = RegExp(r'^(?:[A-Za-z]{1,6}[-_])?[0-9a-fA-F]{16,}$');

  /// Empty or only spaces; a UUID (dashes or not); or 16+ hex digits with an optional 1-6 letter prefix and `-` / `_`.
  static bool looksGenerated(String? name) {
    if (name == null) return true;
    final t = name.trim();
    return t.isEmpty || _uuid.hasMatch(t) || _prefixedHex.hasMatch(t);
  }

  /// The last `/` segment of [externalRef] without its last extension (a leading dot is not an extension: `.washer`); null when there is
  /// no ref. Not checked for looking generated.
  static String? fileBaseName(String? externalRef) {
    if (externalRef == null) return null;
    final slash = externalRef.lastIndexOf('/');
    final file = slash < 0 ? externalRef : externalRef.substring(slash + 1);
    final dot = file.lastIndexOf('.');
    return dot > 0 ? file.substring(0, dot) : file;
  }

  static bool hasOverride(String? nameOverride) => nameOverride != null && nameOverride.trim().isNotEmpty;

  /// Spec section 3 (version 6): [fileName] with the Part's name after it in round brackets when that name is usable (does not look generated)
  /// and differs from the file name (compared trimmed, ignoring case): `bracket (Mount plate)`; else the file name alone. The Part's name is
  /// shown trimmed.
  static String withPartName(String fileName, String? partName) {
    final p = (partName ?? '').trim();
    if (looksGenerated(p) || p.toLowerCase() == fileName.trim().toLowerCase()) return fileName;
    return '$fileName ($p)';
  }
}

// Internal: one node plus everything worked out about it once per load.
class _N {
  final AssemblyTreeNodeDto dto;
  final String key;
  final List<_N> children = [];
  String label = '';

  /// Rows at this node's child level with grouping on: [_N], [_G] or [_F] (a user folder, spec section 15), in order. Filled in after the
  /// names. [flat] is the same with grouping off (no [_G]).
  List<Object> layout = const [];
  List<Object> flat = const [];
  _G? group;

  /// The user folder this node sits in at its level (spec section 15), or null.
  _F? folder;

  /// This node's place among its siblings (sibling order).
  int index = 0;

  /// Its instance group's base name among the whole level (spec section 3), or null when it has none (renamed, or no usable name).
  String? base;

  /// Rows below (not suppressed, not under a suppressed row, not missing) whose Part is unsaved. Depends on the unsaved set.
  int unsavedBelow = 0;

  _N(this.dto, this.key);

  bool get missing => dto.kind == 'missing';
}

class _G {
  final String key;
  final String base;
  final List<_N> members = [];
  _G(this.key, this.base);
}

/// A user folder of one level (spec section 15): its members in sibling order, and their rows with grouping on ([layout]: [_N] or [_G]).
class _F {
  final String key;
  final String id;
  final String name;
  final List<_N> members = [];
  List<Object> layout = const [];
  _F(this.key, this.id, this.name);
}

/// The result of [AssemblyTreeModel.filteredRows] (spec section 11): the rows to draw, and the tokens the query used that no filter knows.
class AssemblyFilterResult {
  /// With no filter (an empty query) these are the ordinary [AssemblyTreeModel.visibleRows], every `match` false.
  final List<AssemblyTreeRow> rows;

  /// Unknown `:tokens`, lower case, once each, in query order ("unknown filter :foo").
  final List<String> unknown;

  /// Whether the query held anything: false for an empty or all-space query.
  final bool active;

  /// Some part has features that were not read (it was never opened), so the filter could not look at them (spec section 11: say so).
  final bool featuresNotRead;

  /// Some level has mates or patterns whose items were not read (its folder was never opened), so `:mates` and the rest could not look at
  /// them (spec section 14: only fetched items can match).
  final bool itemsNotRead;

  const AssemblyFilterResult(this.rows, this.unknown, {required this.active, this.featuresNotRead = false, this.itemsNotRead = false});
}

/// At most this many open keys are remembered per document (spec section 12).
const int kAssemblyTreeMaxStoredKeys = 2000;

/// What a filter token tests (spec section 11): the row, and whether its occurrence is `fixed` whatever its state.
typedef _TokenTest = bool Function(AssemblyTreeRow row, bool fixed);

const _errorStates = {AssemblyRowState.missing, AssemblyRowState.cycle, AssemblyRowState.broken, AssemblyRowState.overConstrained};

// Written out one by one, in the spec's order, so the two can be compared line by line. `:sketches` needs a feature's `type`, which rows have
// only with the live part (spec section 13). Item rows (section 14) carry their state in [AssemblyTreeRow.itemState].
final Map<String, _TokenTest> _filterTokens = {
  ':missing': (r, f) => r.state == AssemblyRowState.missing,
  ':errors': (r, f) => _errorStates.contains(r.state) || r.state == AssemblyRowState.lostReference || (r.itemState?.isError ?? false),
  ':warnings': (r, f) => r.state == AssemblyRowState.near || r.state == AssemblyRowState.movedReference || (r.itemState?.isWarning ?? false),
  ':unsaved': (r, f) => r.state == AssemblyRowState.unsaved,
  ':fixed': (r, f) => f,
  ':hidden': (r, f) => r.hidden,
  ':suppressed': (r, f) => r.suppressed,
  ':parts': (r, f) => r.kind == AssemblyRowKind.part,
  ':assemblies': (r, f) => r.kind == AssemblyRowKind.assembly,
  ':features': (r, f) => r.kind == AssemblyRowKind.feature,
  ':sketches': (r, f) => r.type == 'sketch',
  ':mates': (r, f) => r.kind == AssemblyRowKind.mate,
};

/// Rows that never match themselves (spec sections 11, 13 and 14). Mate and pattern item rows match (by label and tokens); a folder is
/// listed only as the parent of a match. A user folder (section 15) is not here: it matches by its name alone (see [AssemblyTreeModel._filter]).
const _nonMatchingKinds = {
  AssemblyRowKind.root,
  AssemblyRowKind.group,
  AssemblyRowKind.rollbackBar,
  AssemblyRowKind.matesFolder,
  AssemblyRowKind.patternsFolder,
  AssemblyRowKind.originFolder,
  AssemblyRowKind.bodiesFolder,
  AssemblyRowKind.bodyGroup,
  AssemblyRowKind.planesFolder,
  AssemblyRowKind.surfacesFolder,
  AssemblyRowKind.curvesFolder,
};

/// What a row walk records about each row it emits: its parent's key (null for the root) and its occurrence's `fixed` flag.
class _Trace {
  final String? parent;
  final bool fixed;
  const _Trace(this.parent, this.fixed);
}

/// A row of the live part: its parent's key (the live row or one of its folders) and its [TreeMultiSelectKeys] key when it has one.
class _LiveRef {
  final String parent;
  final String? ms;
  const _LiveRef(this.parent, this.ms);
}

/// One walk of the rows (spec section 7): which keys are open, whether grouping is on, and, for the filter, which keys are listed. The
/// ordinary [AssemblyTreeModel.visibleRows] is the walk of the model's own open keys; the filter and restore walk with everything open.
class _Walk {
  final List<AssemblyTreeRow> rows = [];
  final Set<String> open;
  final bool openAll;
  final bool grouping;

  /// When set, only these keys are emitted (a row that is not listed is skipped with everything below it).
  final Set<String>? listed;
  final Map<String, _Trace>? trace;

  /// List the live part's rows even while it is hidden ([AssemblyTreeModel.livePartShown] false): the restore walk.
  final bool liveHidden;

  _Walk({required this.open, required this.grouping, this.openAll = false, this.listed, this.trace, this.liveHidden = false});

  bool isOpen(String key) => openAll || open.contains(key);

  /// Emits [row] under [parent]; false when a filter does not list it.
  bool add(AssemblyTreeRow row, String? parent, {bool fixed = false}) {
    if (listed != null && !listed!.contains(row.key)) return false;
    rows.add(row);
    trace?[row.key] = _Trace(parent, fixed);
    return true;
  }
}

class AssemblyTreeModel {
  AssemblyTreeModel({AssemblyTreeResponseDto? tree, bool grouping = true, Set<String> unsavedPartIds = const {}})
      : _grouping = grouping,
        _unsaved = {...unsavedPartIds} {
    if (tree != null) _load(tree);
  }

  AssemblyTreeResponseDto? _tree;
  bool _grouping;
  Set<String> _unsaved;
  final Set<String> _open = {};
  final Map<String, List<AssemblyFeature>> _features = {};
  final Map<String, List<AssemblyFolderItem>> _folderItems = {};
  Set<String> _sessionHidden = const {};
  AssemblyLivePart? _live;

  /// The live key whose row was last opened because it became live (so closing it again is the person's choice).
  String? _liveOpenedFor;

  /// Rows open only because they became live (nobody opened them): kept out of [keysToStore] until the person opens or closes them, or a
  /// restore of stored keys opens them (then they are the person's). A set: when the live row moves, the row it left stays open and still
  /// is not the person's. Pruned with the open keys.
  final Set<String> _autoOpen = {};
  AssemblyPicker? _picker;
  Map<String, _LiveRef>? _liveRefs;
  Map<String, String>? _liveMs;

  // Load products.
  List<Object> _topLayout = const [];
  List<Object> _topFlat = const [];
  final Map<String, _N> _byKey = {};
  final Map<String, _G> _groupsByKey = {};
  final Map<String, _F> _foldersByKey = {};
  List<_N> _preorder = const [];

  List<AssemblyTreeRow>? _rows;
  Map<String, int>? _index;

  /// The filter's working copy: every row with everything open (and what each row's parent is), and the results by query. Cleared by anything
  /// that changes a row.
  _Walk? _everything;
  final Map<String, AssemblyFilterResult> _filtered = {};

  // ----- State in -----

  AssemblyTreeResponseDto? get tree => _tree;
  bool get hasTree => _tree != null;

  /// Repeats of 4 or more identical siblings are one group row (spec section 4). On by default.
  bool get grouping => _grouping;
  set grouping(bool value) {
    if (value == _grouping) return;
    _grouping = value;
    _invalidate();
  }

  String? _documentName;

  /// The document's name for the root row (spec section 3, version 4): the file the document was opened from or saved as, without its
  /// extension. Set it only for a tree rooted at the document's root Part (not Edit Alone's tree, the focus-rooted fallback, a room's tree
  /// or a part opened from inside an assembly); null (the default) leaves the root row as the Part's name.
  String? get documentName => _documentName;
  set documentName(String? value) {
    if (value == _documentName) return;
    _documentName = value;
    _invalidate();
  }

  /// The root row's label: `Rover (Part 1)` for a document named Rover whose root Part is Part 1, just `Rover` when the two names are the
  /// same (trimmed, ignoring case) or the Part's name looks generated, else the Part's name (spec section 3). Public for the title and tests.
  String get rootLabel => rootRowLabel(_tree?.partName ?? '', _documentName);

  /// Spec section 3's root row name for [partName] and an optional [documentName] (null, empty or only spaces: no document name).
  static String rootRowLabel(String partName, String? documentName) {
    final doc = (documentName ?? '').trim();
    if (doc.isEmpty) return partName;
    final part = partName.trim();
    if (AssemblyTreeNaming.looksGenerated(part) || part.toLowerCase() == doc.toLowerCase()) return doc;
    // Version 6: round brackets, as every other row's Part name (`Rover (Part 1)`); the angle brackets are the instance numbers' alone.
    return '$doc ($part)';
  }

  Map<String, String> _movedFiles = const {};

  /// E1 (spec section 3, version 6): the file each Part was moved to in this session (Part id, the nodes' `resolvedPartId` -> its new path),
  /// for a client whose backend still holds the old `external_ref` (Rename file... moves the file on Save; nothing tells the backend). Rows
  /// are named by the moved file, so a renamed file reads as its new name, not `old (New name)`. Not a contract input (no vector has it).
  Map<String, String> get movedFiles => _movedFiles;
  set movedFiles(Map<String, String> value) {
    if (value.length == _movedFiles.length && value.entries.every((e) => _movedFiles[e.key] == e.value)) return;
    _movedFiles = Map.unmodifiable(value);
    final t = _tree;
    if (t == null) return;
    // The names are worked out on load; no key depends on a name, so nothing is pruned (not [merge]: medium review).
    _load(t);
    _invalidate();
  }

  /// Part ids (the nodes' `resolvedPartId`) the client has unsaved changes to.
  Set<String> get unsavedPartIds => Set.unmodifiable(_unsaved);
  void setUnsavedPartIds(Iterable<String> ids) {
    final next = ids.toSet();
    if (next.length == _unsaved.length && next.containsAll(_unsaved)) return;
    _unsaved = next;
    _countUnsaved();
    _invalidate();
  }

  /// Whether the last response asked for `status=true`. False means status has not been fetched (yet): every status-dependent state is
  /// then just absent. See [statusIncomplete] for the failed case.
  bool get statusIncluded => _tree?.statusIncluded ?? false;

  /// Status was asked for but some level could not be worked out (its rows have [AssemblyTreeRow.statusFailed]).
  bool get statusIncomplete => _tree?.statusIncomplete ?? false;

  /// A depth or node cap was hit: the tree and its problem counts are incomplete.
  bool get truncated => (_tree?.truncatedDepth ?? false) || (_tree?.truncatedNodes ?? false);

  // ----- Open rows and selection -----

  Set<String> get openKeys => Set.unmodifiable(_open);
  bool isOpen(String key) => _open.contains(key);

  /// Called after the open keys were changed by [setOpen], [toggle], [openAll] or [closeAll] (not by [merge] dropping keys of rows that are
  /// gone, nor by an [openAll] with `remember: false`). The host stores the keys (spec section 12).
  void Function()? onOpenKeysChanged;

  /// Whether the person changed the open keys since this model was made: a change that opened or closed something, or a collapse all (even of
  /// nothing: that is still the person asking for it collapsed). An open of what was open already (an expand to selection with nothing to
  /// open) is not. A restore of stored keys is skipped when it is true: the person's own change comes first (spec section 12).
  bool get openKeysTouched => _openTouched;
  bool _openTouched = false;

  void _opened(bool changed, {bool remember = true, bool deliberate = false}) {
    if (!remember) {
      if (changed) _invalidate();
      return;
    }
    if (changed || deliberate) _openTouched = true;
    if (changed) {
      _invalidate();
      onOpenKeysChanged?.call();
    }
  }

  void setOpen(String key, bool open) {
    _autoOpen.remove(key); // the person's own choice from here on
    _opened(open ? _open.add(key) : _open.remove(key));
  }

  void toggle(String key) => setOpen(key, !_open.contains(key));

  /// Opens [keys]. With `remember: false` this is a restore (or the like), not a change the person made: it is not stored and does not
  /// count as one.
  ///
  /// A key that is open only because its row became live stays so when this opens nothing new for it (an expand to selection through it); a
  /// restore (`remember: false`) of such a key makes it the person's again: it came from their stored rows.
  void openAll(Iterable<String> keys, {bool remember = true}) {
    var changed = false;
    for (final k in keys) {
      final added = _open.add(k);
      if (added || !remember) _autoOpen.remove(k);
      changed = added || changed;
    }
    _opened(changed, remember: remember);
  }

  /// Empties the open keys (the root stays open: it always is).
  void closeAll() {
    _autoOpen.clear();
    final changed = _open.isNotEmpty;
    _open.clear();
    _opened(changed, deliberate: true);
  }

  /// The selected row key (any row: occurrence, group, feature, folder) or null. Kept across [merge] while the row still exists.
  String? selectedKey;

  /// The selected node's path, when the selection is an occurrence row.
  List<String>? get selectedPath {
    final k = selectedKey;
    if (k == null) return null;
    if (k.isEmpty) return const [];
    return _byKey[k]?.dto.path;
  }

  // ----- Features (lazy, under a part row) -----

  /// Sets the Features listed under the row at [path] (`[]` is the root Part). They show when that row is open. [features]' labels are
  /// whatever the caller names them; [setFeatureDtos] uses the existing `featureDisplayName`.
  void setFeatures(List<String> path, List<AssemblyFeature> features) {
    _features[_keyOf(path)] = List.unmodifiable(features);
    _invalidate();
  }

  /// Like [setFeatures] from the backend's Feature list, named with `featureDisplayName` (the same names the feature tree uses).
  void setFeatureDtos(List<String> path, List<FeatureDto> features) => setFeatures(path, [
        for (var i = 0; i < features.length; i++) AssemblyFeature(features[i].id, featureDisplayName(features, i)),
      ]);

  void clearFeatures(List<String> path) {
    if (_features.remove(_keyOf(path)) != null) _invalidate();
  }

  /// Whether the row at [path] already has its features (an open part row without them lists nothing under it; show progress on it).
  bool hasFeatures(List<String> path) => _features.containsKey(_keyOf(path)) || (_liveValid && _live!.key == _keyOf(path));

  // ----- The live part (spec section 13) -----

  /// The live part's inputs, or null. A live row whose key names no row of the tree, or a missing row, is ignored (nothing is added).
  AssemblyLivePart? get livePart => _live;
  /// The live part is set, its row exists, and it is shown ([livePartShown]): its rows are listed.
  bool get _liveValid => _liveShown && _liveDataValid;

  /// The live part is set and its row exists, shown or not: its keys name rows that exist (they are kept by [merge] and [setLivePart]).
  bool get _liveDataValid {
    final l = _live;
    if (l == null || _tree == null) return false;
    if (l.key.isEmpty) return true;
    final n = _byKey[l.key];
    return n != null && !n.missing;
  }

  /// The key of the row that is live now, or null (none set, or its row does not exist).
  String? get liveKey => _liveValid ? _live!.key : null;

  /// Makes [live] the live part: its folders and features replace what [setFeatures] gave that row. When the row becomes live (a different row
  /// from the one before) its key is added to the open keys so it shows open; that is not the person's change: nothing is reported,
  /// [openKeysTouched] stays as it was, and [keysToStore] leaves the key out until the person opens or closes it themselves. Later calls for the
  /// same row refresh the data and leave its open state. A refresh of the same live row drops, like [merge], a selected row and open folders the
  /// live part no longer has. Clearing it, or making another row live, drops a selection that no longer names a row; the old row's open folders
  /// are kept (a clear then a set of the same row, or another row made live and then this one again, brings them back; a [merge] in between
  /// keeps them too, C10-2) but not stored while their rows are gone.
  void setLivePart(AssemblyLivePart? live) {
    final before = _live;
    final clearedKey = _clearedLiveKey;
    _live = live;
    if (live == null) _liveOpenedFor = null;
    // C10-2: the row that was live (cleared, or another row made live) keeps its open folders for a return, across [merge] too.
    if (before != null && (live == null || live.key != before.key)) _formerLiveKeys.add(before.key);
    if (live != null) _formerLiveKeys.remove(live.key);
    // While cleared, the folders of the row that was live stay storable ([_storable]): a short clear while its data reloads, during which the
    // person opens or closes another row, does not drop them from the store.
    if (live == null) {
      _clearedLiveKey = before?.key ?? _clearedLiveKey;
    } else {
      _clearedLiveKey = null;
    }
    _invalidate();
    // Like merge(): what the refreshed live part no longer has goes (a selected row, a folder that emptied and so starts collapsed when it fills
    // again).
    if (_tree != null && before != null && live != null && before.key == live.key) {
      _open.removeWhere((k) => !_rowKeyExists(k) && !_formerLiveFolder(k));
      final sel = selectedKey;
      if (sel != null && !_selectionExists(sel)) selectedKey = null;
      _autoOpen.retainAll(_open);
    } else if (_tree != null && before == null && live != null && clearedKey == live.key && _liveDataValid) {
      // X6-7: a clear then a set of the same row prunes as a refresh of it does: a folder that emptied during the clear does not come back
      // open when it fills again.
      _open.removeWhere((k) => _isLiveRowKeyOf(live.key, k) && !_rowKeyExists(k));
      _autoOpen.retainAll(_open);
    } else if (_tree != null && before != null) {
      // X6 (C10-2, the return path): a row made live again after another one was live drops the folders of its own that its new data no
      // longer has, as a refresh of the same live row does; they would otherwise come back open when the folder fills again.
      // Only while its row exists: before a merge that brings the row in, nothing of it is a row yet and its remembered folders must wait.
      if (live != null && _liveDataValid) {
        _open.removeWhere((k) => _isLiveRowKeyOf(live.key, k) && !_rowKeyExists(k));
        _autoOpen.retainAll(_open);
      }
      // Cleared, or another row made live: a selection that names no row now goes. The old row's open folders stay in the open keys (a clear
      // then a set of the same row brings them back), but they are not stored while their rows do not exist ([keysToStore]). A selection a
      // clear dropped comes back if the same row is made live again (a short clear while its data reloads).
      // A row of the old live part (a feature, a body, a folder) goes even if [setFeatures] once gave that row a feature of the same id: the
      // live part's rows are its own, and that older list does not keep them.
      final sel = selectedKey;
      if (sel != null && (!_selectionExists(sel) || _isLiveRowKeyOf(before.key, sel))) {
        selectedKey = null;
        _heldSelection = live == null ? (before.key, sel) : null;
      } else {
        _heldSelection = null;
      }
    }
    final held = _heldSelection;
    if (live != null && held != null && held.$1 == live.key) {
      _heldSelection = null;
      if (selectedKey == null && _selectionExists(held.$2)) selectedKey = held.$2;
    } else if (live != null) {
      _heldSelection = null;
    }
    _openLive();
  }

  void clearLivePart() => setLivePart(null);

  /// A live row's selection that a clear of the live part dropped, and the live key it was under: restored if that row is made live again.
  (String, String)? _heldSelection;

  /// The key of the row that was live when the live part was last cleared (null while one is set): its folder keys stay storable.
  String? _clearedLiveKey;

  /// Rows that were live and are not now (cleared, or another row was made live), while their rows exist (C10-2). Their open folders stay in
  /// the open keys across [merge] and a refresh, so making the row live again brings them back; they are not stored while their rows are gone
  /// ([keysToStore]).
  final Set<String> _formerLiveKeys = {};

  /// Whether [key] is a live folder (Origin, Bodies, Planes, Surfaces, Curves) of a row that was live before ([_formerLiveKeys]) and still exists.
  bool _formerLiveFolder(String key) {
    final i = key.lastIndexOf('#');
    if (i < 0 || !_isLiveFolderSuffix(key.substring(i + 1))) return false;
    final owner = key.substring(0, i);
    return _formerLiveKeys.contains(owner) && _ownerExists(owner);
  }

  static const _liveFolderSuffixes = {'origin', 'bodies', 'planes', 'surfaces', 'curves'};
  static bool _isLiveFolderSuffix(String suffix) => _liveFolderSuffixes.contains(suffix) || suffix.startsWith('bodies:');

  /// Whether [key] names a row of the live part under the live row [liveKey] (spec section 13's keys): a folder, a feature, a body, surface or
  /// curve, a plane.
  static bool _isLiveRowKeyOf(String liveKey, String key) {
    final prefix = '$liveKey#';
    if (!key.startsWith(prefix)) return false;
    final rest = key.substring(prefix.length);
    return _isLiveFolderSuffix(rest) ||
        const ['feature:', 'body:', 'surface:', 'curve:', 'plane:'].any(rest.startsWith);
  }

  bool _liveShown = true;

  /// Whether the live part's rows are listed (P2: the Part lens shows them, the Assembly lens does not). Hidden, the live part keeps its inputs
  /// and nothing of it is listed (its row lists what [setFeatures] gave it, as any other part row), but its open folders and a selected live row
  /// are not dropped by [merge] or [setLivePart]: they name rows that come back when it is shown again. Switching it is not the person's change:
  /// nothing is reported or stored and [openKeysTouched] is unchanged. On by default.
  bool get livePartShown => _liveShown;
  set livePartShown(bool value) {
    if (value == _liveShown) return;
    _liveShown = value;
    _invalidate();
    if (value) _openLive();
  }

  void _openLive() {
    final l = _live;
    if (l == null || !_liveValid) return;
    if (_liveOpenedFor == l.key) return;
    _liveOpenedFor = l.key;
    if (l.key.isNotEmpty && !_open.contains(l.key)) {
      openAll([l.key], remember: false);
      _autoOpen.add(l.key);
    }
  }

  /// A feature row's key in the live part, for the id [featureId] (the build-order row); null when it is not a live feature.
  String? liveFeatureKey(String featureId) => _liveValid ? _liveMsMap[TreeMultiSelectKeys.feature(featureId)] : null;

  // ----- Multi-select keys (P1) -----

  /// The [TreeMultiSelectKeys] key (`feature:<id>`, `body:<id>`, `surface:<id>`, `curve:<id>`) of a live row, or null for any other row (an
  /// occurrence, a folder, a default plane). A plane feature listed in the Planes folder gives its feature's key, the same as its build-order row.
  String? multiSelectKeyOfRow(String rowKey) => _liveValid ? _liveRefMap[rowKey]?.ms : null;

  /// The row key of the live row a [TreeMultiSelectKeys] key names: the build-order row for a feature, else the body, surface or curve row; null
  /// when the live part has no such row.
  String? rowKeyOfMultiSelect(String key) => _liveValid ? _liveMsMap[key] : null;

  /// Every live row a [TreeMultiSelectKeys] key names: a plane feature has two (its build-order row and its row in the Planes folder), so a
  /// multi-select ticks both. Empty when the live part has none (or is not shown).
  List<String> rowKeysOfMultiSelect(String key) => !_liveValid
      ? const []
      : [
          for (final e in _liveRefMap.entries)
            if (e.value.ms == key) e.key
        ];

  Map<String, _LiveRef> get _liveRefMap => _liveRefs ??= _buildLiveRefs();
  Map<String, String> get _liveMsMap {
    _liveRefMap;
    return _liveMs!;
  }

  /// Every row key of the live part (what a walk with everything open lists), with its parent and multi-select key. Empty when no live part.
  Map<String, _LiveRef> _buildLiveRefs() {
    final refs = <String, _LiveRef>{};
    final ms = <String, String>{};
    _liveMs = ms;
    final l = _live;
    if (l == null || !_liveDataValid) return refs;
    final k = l.key;
    for (final f in l.features) {
      final key = '$k#feature:${f.id}';
      final m = TreeMultiSelectKeys.feature(f.id);
      refs[key] = _LiveRef(k, m);
      ms.putIfAbsent(m, () => key);
    }
    void items(String folder, String prefix, List<AssemblyLiveItem> list, String Function(String) msKey) {
      if (list.isEmpty) return;
      refs['$k#$folder'] = _LiveRef(k, null);
      for (final it in list) {
        final key = '$k#$prefix:${it.id}';
        final m = msKey(it.id);
        final group = it.group;
        if (group != null) refs['$k#$folder:${group.id}'] = _LiveRef('$k#$folder', null);
        refs[key] = _LiveRef(group == null ? '$k#$folder' : '$k#$folder:${group.id}', m);
        ms[m] = key;
      }
    }

    // Origin is always there, first (spec section 13, version 4); Planes holds only the plane features and is there only with some.
    refs['$k#origin'] = _LiveRef(k, null);
    for (final (_, suffix, _, _) in originItems) {
      refs['$k$suffix'] = _LiveRef('$k#origin', null);
    }
    items('bodies', 'body', l.bodies, TreeMultiSelectKeys.body);
    if (l.planeFeatures.isNotEmpty) refs['$k#planes'] = _LiveRef(k, null);
    for (final f in l.planeFeatures) {
      refs['$k#plane:feature:${f.id}'] = _LiveRef('$k#planes', TreeMultiSelectKeys.feature(f.id));
    }
    items('surfaces', 'surface', l.surfaces, TreeMultiSelectKeys.surface);
    items('curves', 'curve', l.curves, TreeMultiSelectKeys.curve);
    return refs;
  }

  // ----- Pickers (P1) -----

  /// The picker that is open, or null. Set it to make every feature, body, surface, curve and default-plane row carry a pick state
  /// ([AssemblyTreeRow.pick]); the view shows the picker's banner in place of the selection bar.
  AssemblyPicker? get picker => _picker;
  void setPicker(AssemblyPicker? picker) {
    _picker = picker;
    _invalidate();
  }

  AssemblyTreeRow _withPick(AssemblyTreeRow r) {
    final p = _picker;
    if (p == null) return r;
    // An Origin row of another part (version 6, read-only) is locked as a read-only feature row is, unless the picker takes any part's
    // Origin (owner decision D5, spec section 13: a mate picker, Measure).
    if (!(r.kind == AssemblyRowKind.feature || r.kind.isOriginItem || (r.live && !r.kind.isLiveFolder))) return r;
    if (r.kind.isOriginItem) {
      final takes = p.originKinds.contains(r.kind);
      if (r.live || p.takesOtherPartsOrigin) {
        if (takes) return r.withPick(AssemblyPickState.pickable, null);
        return p.otherReason == null ? r : r.withPick(AssemblyPickState.locked, p.otherReason);
      }
      return r.withPick(AssemblyPickState.locked, p.otherReason ?? AssemblyPicker.otherPartsOriginReasonText);
    }
    final m = r.live ? _liveRefMap[r.key]?.ms : null;
    if (m != null) {
      if (p.picked.contains(m)) return r.withPick(AssemblyPickState.picked, null);
      if (p.pickable.contains(m)) return r.withPick(AssemblyPickState.pickable, null);
    }
    final why = (m == null ? null : p.lockedReasons[m]) ?? p.otherReason;
    return why == null ? r : r.withPick(AssemblyPickState.locked, why);
  }

  // ----- Mates and patterns under each level's folders (spec section 14) -----

  /// Sets what is listed under the folder [folderKey] when it is open: a level's Mates or Patterns folder, `<row key>#mates` /
  /// `<row key>#patterns` (the root's `#mates`, `#patterns`). The host reads the level's `/mates` or `/component-patterns` (the owner is the
  /// row's `resolved_part_id`) when the folder first opens and names the items (spec section 14). A folder with nothing set lists nothing
  /// under it, even open; only items set here can match a filter.
  void setFolderItems(String folderKey, List<AssemblyFolderItem> items) {
    _folderItems[folderKey] = List.unmodifiable(items);
    _invalidate();
  }

  /// What [setFolderItems] last set for [folderKey] (empty when nothing was).
  List<AssemblyFolderItem> folderItems(String folderKey) => _folderItems[folderKey] ?? const [];

  /// Whether [setFolderItems] has set [folderKey] (an empty list counts): a folder without lists nothing yet, and the host reads it.
  bool hasFolderItems(String folderKey) => _folderItems.containsKey(folderKey);

  /// The owning row's path (`[]` for the root) when [folderKey] is a Mates or Patterns folder that shows (spec section 14); null otherwise.
  List<String>? levelFolderOwnerPath(String folderKey) {
    final owner = _levelFolderOwner(folderKey);
    return owner == null ? null : (owner.isEmpty ? const <String>[] : _byKey[owner]!.dto.path);
  }

  // ----- Hidden for this session (A4) -----

  /// Row keys hidden for this session only, on top of each node's own `hidden`: Hide on a nested row hides that placement alone (the
  /// backend's flag sits on the sub-assembly's occurrence, which every placement shares). Those rows read as hidden (the eye-off).
  Set<String> get sessionHiddenKeys => _sessionHidden;
  void setSessionHiddenKeys(Set<String> keys) {
    if (keys.length == _sessionHidden.length && keys.containsAll(_sessionHidden)) return;
    _sessionHidden = {...keys};
    _invalidate();
  }

  /// Takes what [other]'s host fetched, for a copy that only reads (P3: the sketcher's tree): the features [setFeatures] gave each row, the
  /// Mates and Patterns folder items, the rows hidden for this session and the unsaved Parts (B3: the two trees agree on which Parts show
  /// the unsaved dot), and the moved files (E1: rows renamed, the open keys untouched). The tree, the open keys, the live part, the selection and the picker stay this model's own. Nothing changes (and no rows
  /// are rebuilt) when [other] holds what was copied last.
  void copyFetchedFrom(AssemblyTreeModel other) {
    bool sameLists<T>(Map<String, List<T>> a, Map<String, List<T>> b) =>
        a.length == b.length && b.entries.every((e) => identical(a[e.key], e.value));
    final hidden = other._sessionHidden;
    final unsavedSame = other._unsaved.length == _unsaved.length && other._unsaved.containsAll(_unsaved);
    movedFiles = other._movedFiles; // E1 (review): the sketcher's tree names a moved Part as the screen's does
    if (sameLists(_features, other._features) &&
        sameLists(_folderItems, other._folderItems) &&
        hidden.length == _sessionHidden.length &&
        hidden.containsAll(_sessionHidden) &&
        unsavedSame) {
      return;
    }
    if (!unsavedSame) {
      _unsaved = {...other._unsaved};
      _countUnsaved();
    }
    _features
      ..clear()
      ..addAll(other._features);
    _folderItems
      ..clear()
      ..addAll(other._folderItems);
    _sessionHidden = {...hidden};
    _invalidate();
  }

  // ----- Focus (B3) -----

  List<String> _focus = const [];
  String _focusKey = '';

  /// The focused row's path from the tree's root (`[]`: nothing is focused). The host sets it from the focus stack; the model only reads it
  /// to say which rows are inside, around or outside the focus ([focusRoleOf]). It changes no row.
  List<String> get focusPath => _focus;
  set focusPath(List<String> path) {
    if (path.length == _focus.length) {
      var same = true;
      for (var i = 0; i < path.length; i++) {
        if (path[i] != _focus[i]) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    _focus = List.unmodifiable(path);
    _focusKey = path.join('/');
  }

  /// Where [row] stands against the focus: the focused row, a row inside it, an ancestor (the root, the rows on the way down, and the group
  /// or user folder a row on the way sits in) or outside. Rows of the live part (folders, features) are inside when the live row is the focused one.
  AssemblyFocusRole focusRoleOf(AssemblyTreeRow row) {
    if (_focus.isEmpty) return AssemblyFocusRole.none;
    final focus = _focusKey;
    final key = row.key;
    if (key == focus) return AssemblyFocusRole.focused;
    if (key.startsWith('$focus/') || key.startsWith('$focus#')) return AssemblyFocusRole.inside;
    if (key.isEmpty || focus.startsWith('$key/')) return AssemblyFocusRole.ancestor;
    final members = switch (row.kind) {
      AssemblyRowKind.group => _groupsByKey[key]?.members,
      AssemblyRowKind.folder => _foldersByKey[key]?.members,
      _ => null,
    };
    if (members != null) {
      for (final member in members) {
        final mk = member.key;
        if (mk == focus || focus.startsWith('$mk/')) return AssemblyFocusRole.ancestor;
      }
    }
    return AssemblyFocusRole.outside;
  }

  // ----- Lookups -----

  AssemblyTreeNodeDto? nodeAtPath(List<String> path) => _byKey[_keyOf(path)]?.dto;
  AssemblyTreeNodeDto? nodeForKey(String key) => _byKey[key]?.dto;

  /// The display name of the node at [path] (spec section 3), or null.
  String? labelAtPath(List<String> path) => _byKey[_keyOf(path)]?.label;

  /// C4 (#12): the paths of the members of the group row [groupKey] (hovering a group lights every member); D4 (D1-4): also of a user
  /// folder row's key (spec section 15). Empty for any other key.
  List<List<String>> groupMemberPaths(String groupKey) {
    final g = _groupsByKey[groupKey];
    if (g != null) return [for (final m in g.members) m.dto.path];
    final f = _foldersByKey[groupKey];
    return f == null ? const [] : [for (final m in f.members) m.dto.path];
  }

  /// D4/D5: the id of the user folder the occurrence at [path] sits in at its level (spec section 15), or null.
  String? folderIdOfPath(List<String> path) => _byKey[_keyOf(path)]?.folder?.id;

  /// D5 (Move up, Move down, the drop lines): the entries of the level [levelPath] (`[]`: the root) in the order the tree lists them now
  /// (grouping as set): a loose component, an instance group or a user folder, each with the occurrence ids it holds in sibling order and,
  /// for a folder, its id. Pattern copies and folders with no member are left out (they hold no place in the Part's order).
  List<({String? folderId, List<String> ids})> listedLevelEntries(List<String> levelPath) {
    if (levelPath.isEmpty) return _entriesOf(_grouping ? _topLayout : _topFlat);
    final n = _byKey[_keyOf(levelPath)];
    return n == null ? const [] : _entriesOf(_grouping ? n.layout : n.flat);
  }

  /// D5: the entries listed beside the occurrence at [path] (as [listedLevelEntries]): its instance group's members (grouping on), else its
  /// user folder's rows, else its level's; [container] says which ('group', 'folder', 'level'). Null when the path names no node.
  ({String container, List<({String? folderId, List<String> ids})> entries})? entriesListedWith(List<String> path) {
    final n = _byKey[_keyOf(path)];
    if (n == null) return null;
    final g = n.group;
    if (_grouping && g != null) return (container: 'group', entries: _entriesOf(g.members));
    final f = n.folder;
    if (f != null) return (container: 'folder', entries: _entriesOf(_grouping ? f.layout : f.members));
    return (container: 'level', entries: listedLevelEntries(path.sublist(0, path.length - 1)));
  }

  static List<({String? folderId, List<String> ids})> _entriesOf(List<Object> items) {
    List<String> idsOf(Iterable<_N> nodes) => [for (final m in nodes) if (!m.dto.occurrenceId.contains('#pattern:')) m.dto.occurrenceId];
    final out = <({String? folderId, List<String> ids})>[];
    for (final item in items) {
      final (folderId, ids) = switch (item) {
        _N n => (null, idsOf([n])),
        _G g => (null, idsOf(g.members)),
        _F f => (f.id, idsOf(f.members)),
        _ => (null, const <String>[]),
      };
      if (ids.isNotEmpty) out.add((folderId: folderId, ids: ids));
    }
    return out;
  }

  /// C4 (#12): the key of the row that stands for the occurrence at [path] in the list now: its own row, else (grouping on) the group row it
  /// sits in, else the user folder it sits in, else the nearest ancestor that is listed (the occurrence is in a collapsed branch). Null when nothing but the root is listed
  /// or the path names no node. Never opens a row: the hover marks the row, it does not reveal.
  String? listedRowKeyOfPath(List<String> path) {
    for (var n = path.length; n >= 1; n--) {
      final node = _byKey[_keyOf(path.sublist(0, n))];
      if (node == null) continue;
      if (indexOf(node.key) >= 0) return node.key;
      final g = node.group;
      if (_grouping && g != null && indexOf(g.key) >= 0) return g.key;
      final f = node.folder; // spec section 15: else the user folder it sits in
      if (f != null && indexOf(f.key) >= 0) return f.key;
    }
    return null;
  }

  // ----- Rows -----

  /// The flat list of rows for the open keys, the grouping switch, the unsaved set and the fetched features (spec section 7). The list
  /// is cached until something changes and must not be modified.
  List<AssemblyTreeRow> visibleRows() => _rows ??= _buildRows();

  /// The position of the row [key] in [visibleRows], or -1 when it is not listed.
  int indexOf(String key) {
    final rows = visibleRows();
    var index = _index;
    if (index == null) {
      index = {for (var i = 0; i < rows.length; i++) rows[i].key: i};
      _index = index;
    }
    return index[key] ?? -1;
  }

  /// The keys to open (in order) so the row at [path] is listed: each ancestor, the user folder any node of the path sits in (section 15),
  /// and with grouping on the group row it sits in (spec section 8). Empty when nothing is needed or the path is unknown. Does not change the open set: see [revealAndOpen].
  List<String> reveal(List<String> path) {
    final keys = <String>[];
    for (var i = 0; i < path.length; i++) {
      final n = _byKey[_keyOf(path.sublist(0, i + 1))];
      if (n == null) return const [];
      final f = n.folder; // spec section 15 (version 5): the folder first, then the group inside it
      if (f != null) keys.add(f.key);
      final g = n.group;
      if (_grouping && g != null) keys.add(g.key);
      if (i < path.length - 1) keys.add(n.key);
    }
    return keys;
  }

  /// Opens what [reveal] returns.
  void revealAndOpen(List<String> path) => openAll(reveal(path));

  // ----- Expand to selection (spec section 12) -----

  /// The keys to open so the selected row is listed: [reveal] for an occurrence row, and for a feature row its owner too, for a group row
  /// its parent. Empty with no selection, for the root, or when the row is unknown. Does not change the open set.
  List<String> selectionRevealKeys() {
    final key = selectedKey;
    if (key == null || key.isEmpty) return const [];
    final path = selectedPath;
    if (path != null) return reveal(path);
    List<String> ownerKeys(String owner) {
      if (owner.isEmpty) return const [];
      final ownerPath = _byKey[owner]?.dto.path;
      return ownerPath == null ? const [] : [...reveal(ownerPath), owner];
    }

    final ref = _liveValid ? _liveRefMap[key] : null;
    if (ref != null) {
      final owner = _live!.key;
      // A member of a frame is in the frame's group, in Bodies.
      final folders = <String>[];
      for (String? k = ref.parent; k != null && k != owner; k = _liveRefMap[k]?.parent) {
        folders.insert(0, k);
      }
      return [...ownerKeys(owner), ...folders];
    }

    final f = key.indexOf('#feature:');
    if (f >= 0) return ownerKeys(key.substring(0, f));
    // A mate or pattern item (spec section 14): its level's row and its folder; a folder: its level's row.
    final item = key.indexOf('#item:');
    final folder = item >= 0 ? key.substring(0, item) : key;
    final level = _levelFolderOwner(folder);
    if (level != null) return [...ownerKeys(level), if (item >= 0) folder];
    final group = _groupsByKey[key];
    if (group != null) {
      final slash = key.lastIndexOf('/');
      // A group inside a user folder keeps its level's key (spec section 4): its folder is opened too.
      final folder = group.members.first.folder;
      return [...ownerKeys(slash < 0 ? '' : key.substring(0, slash)), if (folder != null) folder.key];
    }
    if (_foldersByKey.containsKey(key)) return ownerKeys(key.substring(0, key.lastIndexOf('#folder:')));
    return const [];
  }

  /// Opens what [selectionRevealKeys] returns; true when that changed anything.
  bool expandToSelection() {
    final before = _open.length;
    openAll(selectionRevealKeys());
    return _open.length != before;
  }

  // ----- Remembered open rows (spec section 12) -----

  /// The stored keys that still name a row that can open, in the order of the tree's rows with everything open and grouping on (so it
  /// is the same whatever the current grouping), at most [limit]. A group key is checked as if grouping were on, so switching grouping off
  /// and on loses nothing. Never kept: the root, feature keys. Does not change the open set: the host opens what this returns
  /// (`openAll(keys, remember: false)`). Empty with no tree.
  List<String> restoreOpenKeys(Iterable<String> stored, {int limit = kAssemblyTreeMaxStoredKeys}) {
    if (_tree == null) return const [];
    final wanted = stored is Set<String> ? stored : stored.toSet();
    if (wanted.isEmpty) return const [];
    // The live part's folders are restorable whether or not it is shown (the Assembly lens hides it; its folders come back with it).
    final rows = _walk(_Walk(open: const {}, grouping: true, openAll: true, liveHidden: true));
    const kinds = {
      AssemblyRowKind.assembly,
      AssemblyRowKind.part,
      AssemblyRowKind.group,
      AssemblyRowKind.folder,
      AssemblyRowKind.matesFolder,
      AssemblyRowKind.patternsFolder,
      AssemblyRowKind.originFolder,
      AssemblyRowKind.bodiesFolder,
      AssemblyRowKind.bodyGroup,
      AssemblyRowKind.planesFolder,
      AssemblyRowKind.surfacesFolder,
      AssemblyRowKind.curvesFolder,
    };
    final kept = <String>[];
    for (final r in rows) {
      if (kept.length >= limit) break;
      if (r.expandable && kinds.contains(r.kind) && wanted.contains(r.key)) kept.add(r.key);
    }
    return kept;
  }

  /// The open keys to store: all of them, or past the cap the first [limit] in the order of [restoreOpenKeys].
  List<String> keysToStore({int limit = kAssemblyTreeMaxStoredKeys}) =>
      _storable().length <= limit ? _storable().toList() : restoreOpenKeys(_storable(), limit: limit);

  /// The open keys without a live row that is open only because it became live, and without keys of rows that do not exist now (the folders
  /// of a row that was live before another row was made live, kept in the open keys for a return). While the live part is cleared, the folders
  /// of the row it was are kept: they come back when it is set again.
  Set<String> _storable() => {
        for (final k in _open)
          if (!_autoOpen.contains(k) && (_rowKeyExists(k) || _clearedLiveFolder(k))) k
      };

  /// A folder key of the row that was live when the live part was cleared, while it is cleared and that row still exists (see
  /// [_clearedLiveKey]).
  bool _clearedLiveFolder(String key) {
    final last = _clearedLiveKey;
    if (_live != null || last == null || !_ownerExists(last) || !key.startsWith('$last#')) return false;
    return _isLiveFolderSuffix(key.substring(last.length + 1));
  }

  // ----- Filter (spec section 11) -----

  /// The rows for [query]: the root, every row that matches, and every ancestor of a match (with grouping on, the group a match sits in),
  /// each with `match` set; an empty query is no filter (the ordinary rows). Words starting with `:` are tokens (`:errors`...); an unknown
  /// one is listed in `unknown`. The open keys are not changed. A Mates or Patterns folder is listed exactly when an item in it matches (spec
  /// section 14); see [AssemblyFilterResult.itemsNotRead]. Cached until something changes.
  AssemblyFilterResult filteredRows(String query) {
    final cached = _filtered[query];
    if (cached != null) return cached;
    final result = _filter(query);
    if (_filtered.length >= 16) _filtered.remove(_filtered.keys.first);
    return _filtered[query] = result;
  }

  AssemblyFilterResult _filter(String query) {
    if (_tree == null) return const AssemblyFilterResult([], [], active: false);
    final terms = <String>[];
    final tokens = <String>[];
    final unknown = <String>[];
    for (final word in query.toLowerCase().split(RegExp(r'\s+'))) {
      if (word.isEmpty) continue;
      final bucket = word.startsWith(':') ? (_filterTokens.containsKey(word) ? tokens : unknown) : terms;
      if (!bucket.contains(word)) bucket.add(word);
    }
    if (terms.isEmpty && tokens.isEmpty && unknown.isEmpty) return AssemblyFilterResult(visibleRows(), const [], active: false);

    final everything = _everything ??= _everythingWalk();
    final trace = everything.trace!;
    final matches = <String>{};
    if (terms.isNotEmpty || tokens.isNotEmpty) {
      for (final r in everything.rows) {
        if (_nonMatchingKinds.contains(r.kind)) continue;
        final label = r.label.toLowerCase();
        if (r.kind == AssemblyRowKind.folder) {
          // Spec section 15: a user folder matches by its name only: every name term in its label, and no known token.
          if (terms.isNotEmpty && tokens.isEmpty && terms.every(label.contains)) matches.add(r.key);
          continue;
        }
        if (terms.every(label.contains) && tokens.every((t) => _filterTokens[t]!(r, trace[r.key]!.fixed))) matches.add(r.key);
      }
    }
    final listed = <String>{''};
    for (final m in matches) {
      String? k = m;
      while (k != null && listed.add(k)) {
        k = trace[k]!.parent;
      }
    }
    // A listed row is open when something below it is listed.
    final open = {
      for (final k in listed)
        if (k.isNotEmpty) trace[k]!.parent!
    };
    final rows = _walk(_Walk(open: open, grouping: _grouping, listed: listed));
    return AssemblyFilterResult(
      List.unmodifiable([for (final r in rows) _withPick(r.withMatch(matches.contains(r.key)))]),
      unknown,
      active: true,
      featuresNotRead: _featuresNotRead(),
      itemsNotRead: _itemsNotRead(),
    );
  }

  /// Some level (the root, or any assembly in the tree) has mates or patterns and nothing was set for that folder ([setFolderItems]).
  bool _itemsNotRead() {
    bool unread(String owner, AssemblyTreeMatesDto? mates, AssemblyTreePatternsDto? patterns) =>
        ((mates?.count ?? 0) > 0 && !_folderItems.containsKey('$owner#mates')) ||
        ((patterns?.count ?? 0) > 0 && !_folderItems.containsKey('$owner#patterns'));
    final t = _tree!;
    if (unread('', t.mates, t.patterns)) return true;
    for (final n in _preorder) {
      if (unread(n.key, n.dto.mates, n.dto.patterns)) return true;
    }
    return false;
  }

  bool _featuresNotRead() {
    if ((_tree?.featureCount ?? 0) > 0 && !hasFeatures(const [])) return true;
    for (final n in _preorder) {
      if (!n.missing && (n.dto.featureCount ?? 0) > 0 && !hasFeatures(n.dto.path)) return true;
    }
    return false;
  }

  _Walk _everythingWalk() {
    final w = _Walk(open: const {}, grouping: _grouping, openAll: true, trace: {});
    _walk(w);
    return w;
  }

  // ----- Refresh -----

  /// Loads the first response, or replaces the tree with a newer one (a structure refresh, or the `status=true` answer arriving after the
  /// structure) and keeps what the person had: the open keys, the selection and the fetched features, dropping those whose rows no longer
  /// exist (spec section 8). A group key changes when its first member is deleted, so that group starts collapsed.
  void merge(AssemblyTreeResponseDto newTree) {
    _load(newTree);
    _open.removeWhere((k) => !_rowKeyExists(k) && !_clearedLiveFolder(k) && !_formerLiveFolder(k)); // a cleared or switched-away live row's folders wait for it
    _formerLiveKeys.removeWhere((k) => !_ownerExists(k));
    _autoOpen.retainAll(_open);
    _features.removeWhere((k, _) => !_ownerExists(k));
    // C1-2: the items of a folder that no longer shows (its row is gone, or its level has no mates / patterns now) go too, so a level that
    // gets mates again lists nothing until the host reads them again (spec section 14: an unfetched folder lists nothing).
    _folderItems.removeWhere((k, _) => _levelFolderOwner(k) == null);
    final sel = selectedKey;
    if (sel != null && !_selectionExists(sel)) selectedKey = null;
    _invalidate();
    _openLive(); // a live part set before the tree arrived opens its row now
  }

  // ----- Internals -----

  static String _keyOf(List<String> path) => path.join('/');

  void _invalidate() {
    _liveRefs = null;
    _liveMs = null;
    _rows = null;
    _index = null;
    _everything = null;
    _filtered.clear();
  }

  bool _ownerExists(String key) => key.isEmpty || _byKey.containsKey(key);

  bool _rowKeyExists(String key) {
    if (_byKey.containsKey(key)) return true;
    if (_groupsByKey.containsKey(key)) return true; // whatever the grouping switch says: it may be turned back on
    // A user folder (spec section 15) while it can open: an empty one drops its open key (section 12), so it starts collapsed when it fills.
    if (_foldersByKey[key]?.members.isNotEmpty ?? false) return true;
    final t = _tree;
    if (t == null) return false;
    if (_levelFolderOwner(key) != null) return true;
    if (_partOriginOwner(key, '#origin') != null) return true; // version 6: a part row's Origin, live or not
    final ref = _liveRefMap[key];
    return ref != null && ref.ms == null && _liveFolderKey(key); // a live folder (the only live rows that can open)
  }

  /// The part row whose Origin row [key] is (spec section 13, version 6: every part row has one): [key] is `<row key><suffix>` for an
  /// occurrence row drawn as a part (not an assembly, not missing); null otherwise. [suffix] is `#origin` or a default plane's `#plane:xy`...
  _N? _partOriginOwner(String key, String suffix) {
    if (!key.endsWith(suffix)) return null;
    final n = _byKey[key.substring(0, key.length - suffix.length)];
    return n != null && _hasOrigin(n) ? n : null;
  }

  /// Whether [key] is an item row under a part row's Origin (version 7: `<row key>#point:origin`, `#axis:x`..., `#plane:xy`...).
  bool _partOriginItemExists(String key) => originItems.any((item) => _partOriginOwner(key, item.$2) != null);

  /// The owning row's key when [key] is a Mates or Patterns folder that shows (spec section 14): `<row key>#mates` / `#patterns` of the root
  /// or of an occurrence whose level has mates / patterns; null otherwise.
  String? _levelFolderOwner(String key) {
    final t = _tree;
    if (t == null) return null;
    final String owner;
    final bool mates;
    if (key.endsWith('#mates')) {
      owner = key.substring(0, key.length - '#mates'.length);
      mates = true;
    } else if (key.endsWith('#patterns')) {
      owner = key.substring(0, key.length - '#patterns'.length);
      mates = false;
    } else {
      return null;
    }
    if (owner.contains('#')) return null; // the root's key is '', an occurrence's has no '#'
    final AssemblyTreeMatesDto? m;
    final AssemblyTreePatternsDto? p;
    if (owner.isEmpty) {
      m = t.mates;
      p = t.patterns;
    } else {
      final n = _byKey[owner];
      if (n == null) return null;
      m = n.dto.mates;
      p = n.dto.patterns;
    }
    return ((mates ? m?.count : p?.count) ?? 0) > 0 ? owner : null;
  }

  bool _liveFolderKey(String key) {
    final k = _live!.key;
    return key == '$k#origin' ||
        key == '$k#bodies' ||
        key == '$k#planes' ||
        key == '$k#surfaces' ||
        key == '$k#curves' ||
        key.startsWith('$k#bodies:') && _liveRefMap.containsKey(key);
  }

  bool _selectionExists(String key) {
    // A user folder stays selectable while it is a row, empty or not (only its open key goes when it empties).
    if (key.isEmpty || _rowKeyExists(key) || _foldersByKey.containsKey(key) || _liveRefMap.containsKey(key) || _partOriginItemExists(key)) return true;
    // D6 (D1-3): the live part's rollback bar is selectable (its bar says Roll forward) while the part has a feature, as it is listed then.
    final live = _live;
    if (live != null && _liveDataValid && key == '${live.key}#rollback') return live.features.isNotEmpty;
    final item = key.indexOf('#item:');
    if (item >= 0) {
      // A mate or pattern item: its folder still shows and still lists it (spec section 14).
      final folder = key.substring(0, item);
      final id = key.substring(item + '#item:'.length);
      return _levelFolderOwner(folder) != null && (_folderItems[folder]?.any((it) => it.id == id) ?? false);
    }
    final i = key.indexOf('#feature:');
    if (i < 0) return false;
    final owner = key.substring(0, i);
    // The live row's features are the live part's (checked above): what [setFeatures] once gave that row does not keep a deleted one selected.
    if (_liveDataValid && owner == _live!.key) return false;
    final id = key.substring(i + '#feature:'.length);
    final fs = _features[owner];
    return fs != null && _ownerExists(owner) && fs.any((f) => f.id == id);
  }

  void _load(AssemblyTreeResponseDto tree) {
    _tree = tree;
    _byKey.clear();
    _groupsByKey.clear();
    _foldersByKey.clear();
    final pre = <_N>[];
    _loadLevel(tree.children, null, pre);
    _preorder = pre;
    _countUnsaved();
    _liveRefs = null;
  }

  List<_N> _loadLevel(List<AssemblyTreeNodeDto> dtos, _N? parent, List<_N> pre) {
    final nodes = <_N>[];
    for (final d in dtos) {
      final n = _N(d, _keyOf(d.path));
      nodes.add(n);
      _byKey[n.key] = n;
      pre.add(n);
      // A level with folders is laid out even when it lists no child (the node cap cut them): its folders are rows, empty (spec section 15).
      if (d.children.isNotEmpty || d.folders.isNotEmpty) n.children.addAll(_loadLevel(d.children, n, pre));
    }
    final ownerKey = parent?.key ?? '';
    _nameLevel(nodes);
    final (layout, flat) = _layoutLevel(nodes, parent == null ? _tree!.folders : parent.dto.folders, ownerKey);
    if (parent == null) {
      _topLayout = layout;
      _topFlat = flat;
    } else {
      parent.layout = layout;
      parent.flat = flat;
    }
    return nodes;
  }

  /// Spec section 3: base names, instance groups and `<n>` numbers among one set of siblings (the whole level, whatever folder a node is in).
  /// Sets each node's label and place; the groups are [_layoutLevel]'s.
  void _nameLevel(List<_N> siblings) {
    // Instance groups: non-renamed siblings that place the same Part (missing: the same file).
    final byInstance = <String, List<_N>>{};
    for (final n in siblings) {
      if (AssemblyTreeNaming.hasOverride(n.dto.nameOverride)) continue;
      final k = _instanceKey(n.dto);
      if (k != null) (byInstance[k] ??= []).add(n);
    }
    final baseOf = <String, String?>{};
    for (final e in byInstance.entries) {
      baseOf[e.key] = _groupBase(e.value);
    }
    final numbered = <String, int>{};
    for (var i = 0; i < siblings.length; i++) {
      final n = siblings[i];
      n.index = i;
      final d = n.dto;
      if (AssemblyTreeNaming.hasOverride(d.nameOverride)) {
        n.label = d.nameOverride!;
        continue;
      }
      final k = _instanceKey(d);
      final base = k == null ? null : baseOf[k];
      n.base = base;
      if (base == null) {
        n.label = 'Component ${i + 1}';
        continue;
      }
      final size = byInstance[k]!.length;
      if (size >= 2) {
        final next = (numbered[k!] ?? 0) + 1;
        numbered[k] = next;
        n.label = '$base <$next>';
      } else {
        n.label = base;
      }
    }
  }

  /// Spec sections 4 and 15 for one level: its user [folders] (the answer's, members in sibling order; an id that names none of [siblings] is
  /// skipped, an id in two folders goes in the first), the groups (4 or more members with a name, formed inside each folder and among the
  /// loose nodes separately, whether or not grouping is on; keyed by the level and the first member), and the level's rows with grouping on
  /// and off: the loose nodes (or their groups) and each folder where its first member is; empty folders last, in the folder order.
  (List<Object>, List<Object>) _layoutLevel(List<_N> siblings, List<AssemblyTreeFolderDto> folders, String ownerKey) {
    final byId = <String, _N>{};
    for (final n in siblings) {
      byId.putIfAbsent(n.dto.occurrenceId, () => n);
    }
    final fs = <_F>[];
    for (final f in folders) {
      final folder = _F('$ownerKey#folder:${f.id}', f.id, f.name);
      for (final id in f.occurrenceIds) {
        final n = byId[id];
        if (n == null || n.folder != null) continue;
        n.folder = folder;
        folder.members.add(n);
      }
      folder.members.sort((a, b) => a.index.compareTo(b.index));
      fs.add(folder);
      _foldersByKey.putIfAbsent(folder.key, () => folder);
    }
    void groupAmong(List<_N> nodes) {
      final byInstance = <String, List<_N>>{};
      for (final n in nodes) {
        if (AssemblyTreeNaming.hasOverride(n.dto.nameOverride)) continue;
        final k = _instanceKey(n.dto);
        if (k != null) (byInstance[k] ??= []).add(n);
      }
      for (final members in byInstance.values) {
        final base = members.first.base; // the level's name for them (section 3), not one worked out inside the folder
        if (base == null || members.length < 4) continue;
        final first = members.first;
        final gk = ownerKey.isEmpty ? '#group:${first.dto.occurrenceId}' : '$ownerKey/#group:${first.dto.occurrenceId}';
        final g = _G(gk, base)..members.addAll(members);
        _groupsByKey[gk] = g;
        for (final m in members) {
          m.group = g;
        }
      }
    }

    final loose = [
      for (final n in siblings)
        if (n.folder == null) n
    ];
    groupAmong(loose);
    for (final f in fs) {
      groupAmong(f.members);
      f.layout = _layoutOf(f.members);
    }
    List<Object> arrange(List<Object> looseItems) {
      int anchor(Object item) => switch (item) {
            _G g => g.members.first.index,
            _F f => f.members.first.index,
            _ => (item as _N).index,
          };
      final anchored = [
        ...looseItems,
        for (final f in fs)
          if (f.members.isNotEmpty) f
      ]..sort((a, b) => anchor(a).compareTo(anchor(b)));
      return [
        ...anchored,
        for (final f in fs)
          if (f.members.isEmpty) f
      ];
    }

    return (arrange(_layoutOf(loose)), arrange(loose));
  }

  static String? _instanceKey(AssemblyTreeNodeDto d) {
    if (d.kind == 'missing') return d.externalRef == null ? null : 'f:${d.externalRef}';
    return d.resolvedPartId == null ? null : 'p:${d.resolvedPartId}';
  }

  /// The group's shared base name (spec section 3, version 6): the first member's usable file name, with the Part's name in round brackets
  /// when it differs ([AssemblyTreeNaming.withPartName]); else the Part's name unless it looks generated; null for none.
  String? _groupBase(List<_N> members) {
    for (final m in members) {
      final f = AssemblyTreeNaming.fileBaseName(_movedFiles[m.dto.resolvedPartId] ?? m.dto.externalRef);
      if (!AssemblyTreeNaming.looksGenerated(f)) return AssemblyTreeNaming.withPartName(f!, m.dto.partName);
    }
    final partName = members.first.dto.partName;
    return AssemblyTreeNaming.looksGenerated(partName) ? null : partName;
  }

  /// A level's rows with grouping on: each node, with a group's members replaced (at the first member) by the group.
  List<Object> _layoutOf(List<_N> nodes) {
    final out = <Object>[];
    for (final n in nodes) {
      final g = n.group;
      if (g == null) {
        out.add(n);
      } else if (identical(g.members.first, n)) {
        out.add(g);
      }
    }
    return out;
  }

  /// `unsavedBelow` for every node, children before parents (the pre-order list reversed).
  void _countUnsaved() {
    for (final n in _preorder) {
      n.unsavedBelow = 0;
    }
    for (var i = _preorder.length - 1; i >= 0; i--) {
      final n = _preorder[i];
      var sum = 0;
      for (final c in n.children) {
        if (c.dto.suppressed) continue;
        sum += c.unsavedBelow + (_nodeUnsaved(c) ? 1 : 0);
      }
      n.unsavedBelow = sum;
    }
  }

  bool _nodeUnsaved(_N n) => !n.missing && n.dto.resolvedPartId != null && _unsaved.contains(n.dto.resolvedPartId);

  AssemblyRowState _stateOf(_N n) {
    final d = n.dto;
    if (d.kind == 'missing') return AssemblyRowState.missing;
    if (d.cycle) return AssemblyRowState.cycle;
    final c = d.constraint;
    if (c != null) {
      if (c.brokenMates > 0) return AssemblyRowState.broken;
      if (c.status == ConstraintState.overConstrained) {
        return c.nearMates > 0 ? AssemblyRowState.near : AssemblyRowState.overConstrained;
      }
    }
    if (_nodeUnsaved(n)) return AssemblyRowState.unsaved;
    if (c != null) {
      switch (c.status) {
        case ConstraintState.underConstrained:
          return AssemblyRowState.underConstrained;
        case ConstraintState.fixed:
          return AssemblyRowState.fixed;
        case ConstraintState.fullyConstrained:
          return AssemblyRowState.fullyConstrained;
        case ConstraintState.overConstrained:
          break;
      }
    } else if (d.fixed) {
      return AssemblyRowState.fixed;
    }
    return AssemblyRowState.none;
  }

  /// Spec sections 7 and 13 (version 6): every part row (not missing, not an assembly) lists an Origin folder first when open, live or not, so
  /// it can always open (a new component with no features opens to its Origin). An assembly row has one only while it is the live row.
  static bool _hasOrigin(_N n) => _isPartRow(n.dto);

  /// Whether [d] is drawn as a `part` row ([AssemblyRowKind.part]: neither an assembly nor a missing file).
  static bool _isPartRow(AssemblyTreeNodeDto d) => d.kind != 'assembly' && d.kind != 'missing';

  /// Spec section 7 rule 6: children, features, or (version 5) user folders: a level the node cap cut still opens onto its folders.
  bool _canOpen(_N n) => !n.missing && (n.children.isNotEmpty || (n.dto.featureCount ?? 0) > 0 || n.dto.folders.isNotEmpty);

  AssemblyBubble? _bubbleFrom(int error, int warning, int unsaved) {
    if (error > 0) return AssemblyBubble(AssemblyBubbleLevel.error, error);
    if (warning > 0) return AssemblyBubble(AssemblyBubbleLevel.warning, warning);
    if (unsaved > 0) return AssemblyBubble(AssemblyBubbleLevel.unsaved, unsaved);
    return null;
  }

  static int _problemErrors(AssemblyTreeProblemsDto? p) =>
      p == null ? 0 : p.missing + p.cycles + (p.broken ?? 0) + (p.overConstrained ?? 0);

  List<AssemblyTreeRow> _buildRows() {
    if (_tree == null) return const [];
    return List.unmodifiable([for (final r in _walk(_Walk(open: _open, grouping: _grouping))) _withPick(r)]);
  }

  /// Spec section 7 for one [_Walk]: the root, its children, its Mates and Patterns folders (section 14), the root's features.
  List<AssemblyTreeRow> _walk(_Walk w) {
    final t = _tree!;
    w.add(
      AssemblyTreeRow(
        key: '',
        kind: AssemblyRowKind.root,
        depth: 0,
        label: rootLabel,
        state: _unsaved.contains(t.partId) ? AssemblyRowState.unsaved : AssemblyRowState.none,
        open: true,
        path: const [],
        statusFailed: t.statusFailed,
      ),
      null,
    );
    if (_liveIn(w) && _live!.key.isEmpty) _emitOrigin('', 1, w);
    _emitLevel(w.grouping ? _topLayout : _topFlat, 1, '', w);
    _emitLevelFolders('', t.mates, t.patterns, t.statusFailed, 1, w);
    _emitTail('', 1, w);
    return w.rows;
  }

  void _emitLevel(List<Object> items, int depth, String parentKey, _Walk w) {
    for (final item in items) {
      if (item is _G) {
        _emitGroup(item, depth, parentKey, w);
      } else if (item is _F) {
        _emitUserFolder(item, depth, parentKey, w);
      } else {
        _emitNode(item as _N, depth, parentKey, w);
      }
    }
  }

  void _emitNode(_N n, int depth, String parentKey, _Walk w) {
    final d = n.dto;
    final hasOrigin = _hasOrigin(n) || (_liveIn(w) && _live!.key == n.key);
    final expandable = _canOpen(n) || hasOrigin;
    final open = expandable && w.isOpen(n.key);
    AssemblyBubble? bubble;
    if (expandable) {
      if (!open) {
        bubble = _bubbleFrom(_problemErrors(d.problems), d.problems?.near ?? 0, n.unsavedBelow);
      } else if (!_matesFolderListed(n.key, d.mates, w)) {
        // Spec section 14: an open row's own mates show on its Mates folder; only while that folder is not listed (a filter) does the row keep them.
        bubble = _bubbleFrom(d.mates?.broken ?? 0, d.mates?.near ?? 0, 0);
      }
    }
    final shown = w.add(
      AssemblyTreeRow(
        key: n.key,
        kind: switch (d.kind) {
          'assembly' => AssemblyRowKind.assembly,
          'missing' => AssemblyRowKind.missing,
          _ => AssemblyRowKind.part,
        },
        depth: depth,
        label: n.label,
        state: _stateOf(n),
        bubble: bubble,
        expandable: expandable,
        open: open,
        path: d.path,
        hidden: d.hidden || _sessionHidden.contains(n.key),
        suppressed: d.suppressed,
        statusFailed: d.statusFailed,
      ),
      parentKey,
      fixed: d.fixed,
    );
    if (!shown || !open) return;
    if (hasOrigin) _emitOrigin(n.key, depth + 1, w);
    _emitLevel(w.grouping ? n.layout : n.flat, depth + 1, n.key, w);
    _emitLevelFolders(n.key, d.mates, d.patterns, d.statusFailed, depth + 1, w);
    _emitTail(n.key, depth + 1, w);
  }

  /// Whether the Mates folder of the open row [ownerKey] is listed by [w]: its level has mates, and no filter leaves the folder out.
  static bool _matesFolderListed(String ownerKey, AssemblyTreeMatesDto? mates, _Walk w) =>
      (mates?.count ?? 0) > 0 && (w.listed == null || w.listed!.contains('$ownerKey#mates'));

  /// Spec section 14: under an open assembly row (or the root), after its children, its Mates folder (when it has mates), then its Patterns
  /// folder (when it has patterns), each at [depth], collapsed unless open, followed when open by the items [setFolderItems] gave it.
  void _emitLevelFolders(String ownerKey, AssemblyTreeMatesDto? mates, AssemblyTreePatternsDto? patterns, bool statusFailed, int depth, _Walk w) {
    if (mates != null && mates.count > 0) {
      final key = '$ownerKey#mates';
      final open = w.isOpen(key);
      final shown = w.add(
        AssemblyTreeRow(
          key: key,
          kind: AssemblyRowKind.matesFolder,
          depth: depth,
          label: 'Mates',
          state: AssemblyRowState.none,
          bubble: _bubbleFrom(mates.broken ?? 0, mates.near ?? 0, 0),
          expandable: true,
          open: open,
          count: mates.count,
          statusFailed: statusFailed,
        ),
        ownerKey,
      );
      if (shown && open) _emitItems(key, AssemblyRowKind.mate, depth + 1, w);
    }
    if (patterns != null && patterns.count > 0) {
      final key = '$ownerKey#patterns';
      final open = w.isOpen(key);
      final shown = w.add(
        AssemblyTreeRow(
          key: key,
          kind: AssemblyRowKind.patternsFolder,
          depth: depth,
          label: 'Patterns',
          state: AssemblyRowState.none,
          expandable: true,
          open: open,
          count: patterns.count,
        ),
        ownerKey,
      );
      if (shown && open) _emitItems(key, AssemblyRowKind.pattern, depth + 1, w);
    }
  }

  /// A group's or user folder's state, `hidden`, `suppressed` and bubble over its [members] (spec sections 4 to 6 and 15): the worst state
  /// of its unsuppressed members (all suppressed: of all; none: `none`); hidden / suppressed when every member is (none: false); collapsed,
  /// the bubble counts its unsuppressed members' own rows and everything below them; open, none.
  (AssemblyRowState, bool, bool, AssemblyBubble?) _membersSummary(List<_N> members, bool open) {
    final live = [
      for (final m in members)
        if (!m.dto.suppressed) m
    ];
    final stateMembers = live.isEmpty ? members : live;
    var state = AssemblyRowState.none;
    var hidden = members.isNotEmpty;
    var suppressed = members.isNotEmpty;
    var first = true;
    for (final m in stateMembers) {
      final s = _stateOf(m);
      if (first || s.index < state.index) state = s;
      first = false;
    }
    for (final m in members) {
      hidden = hidden && (m.dto.hidden || _sessionHidden.contains(m.key));
      suppressed = suppressed && m.dto.suppressed;
    }
    AssemblyBubble? bubble;
    if (!open) {
      var error = 0, warning = 0, unsaved = 0;
      for (final m in live) {
        final s = _stateOf(m);
        if (s == AssemblyRowState.missing || s == AssemblyRowState.cycle || s == AssemblyRowState.overConstrained) error++;
        if (_nodeUnsaved(m)) unsaved++;
        error += _problemErrors(m.dto.problems);
        warning += m.dto.problems?.near ?? 0;
        unsaved += m.unsavedBelow;
      }
      bubble = _bubbleFrom(error, warning, unsaved);
    }
    return (state, hidden, suppressed, bubble);
  }

  /// Spec section 15: a user folder at the depth of its level's children; open, its members (grouped among themselves) at depth + 1. It can
  /// open when it has members.
  void _emitUserFolder(_F f, int depth, String parentKey, _Walk w) {
    final expandable = f.members.isNotEmpty;
    final open = expandable && w.isOpen(f.key);
    final (state, hidden, suppressed, bubble) = _membersSummary(f.members, open);
    final shown = w.add(
      AssemblyTreeRow(
        key: f.key,
        kind: AssemblyRowKind.folder,
        depth: depth,
        label: f.name,
        state: state,
        bubble: bubble,
        expandable: expandable,
        open: open,
        count: f.members.length,
        hidden: hidden,
        suppressed: suppressed,
      ),
      parentKey,
    );
    if (!shown || !open) return;
    _emitLevel(w.grouping ? f.layout : f.members, depth + 1, f.key, w);
  }

  void _emitGroup(_G g, int depth, String parentKey, _Walk w) {
    final open = w.isOpen(g.key);
    final (state, hidden, suppressed, bubble) = _membersSummary(g.members, open);
    final shown = w.add(
      AssemblyTreeRow(
        key: g.key,
        kind: AssemblyRowKind.group,
        depth: depth,
        label: '${g.base} x${g.members.length}',
        state: state,
        bubble: bubble,
        expandable: true,
        open: open,
        count: g.members.length,
        hidden: hidden,
        suppressed: suppressed,
      ),
      parentKey,
    );
    if (!shown || !open) return;
    for (final m in g.members) {
      _emitNode(m, depth + 1, g.key, w);
    }
  }

  void _emitItems(String folderKey, AssemblyRowKind kind, int depth, _Walk w) {
    final items = _folderItems[folderKey];
    if (items == null) return;
    for (final it in items) {
      w.add(
        AssemblyTreeRow(
          key: '$folderKey#item:${it.id}',
          kind: kind,
          depth: depth,
          label: it.label,
          state: AssemblyRowState.none,
          suppressed: it.suppressed,
          itemId: it.id,
          note: it.note,
          followed: it.followed,
          itemState: it.state,
        ),
        folderKey,
      );
    }
  }

  /// What follows a row's occurrences: the live row's folders and features (spec section 13), else the features fetched for it.
  /// Whether [w] lists the live part: shown, or the restore walk over a hidden one.
  bool _liveIn(_Walk w) => w.liveHidden ? _liveDataValid : _liveValid;

  void _emitTail(String ownerKey, int depth, _Walk w) {
    if (_liveIn(w) && _live!.key == ownerKey) {
      _emitLive(ownerKey, depth, w);
    } else {
      _emitFeatures(ownerKey, depth, w);
    }
  }

  AssemblyTreeRow _liveItemRow(String key, AssemblyRowKind kind, int d, AssemblyLiveItem it, {bool live = true}) => AssemblyTreeRow(
        key: key,
        kind: kind,
        live: live,
        depth: d,
        label: it.label,
        state: it.hidden ? AssemblyRowState.hidden : AssemblyRowState.none,
        hidden: it.hidden,
        itemId: it.id,
      );

  /// Spec section 13 (version 4): the Origin folder, the live row's first child, above its child occurrences. Version 7: the origin point,
  /// the three axes and the three default planes ([originItems]). Since version 6 every open part row lists one too ([_hasOrigin]); away from
  /// the live part its rows are read-only (`live` false: no bar actions, no eye; only the live part's Origin items can be hidden).
  void _emitOrigin(String k, int depth, _Walk w) {
    final l = _liveIn(w) && _live!.key == k ? _live : null;
    final fkey = '$k#origin';
    final open = w.isOpen(fkey);
    final shown = w.add(
      AssemblyTreeRow(
        key: fkey,
        kind: AssemblyRowKind.originFolder,
        live: l != null,
        depth: depth,
        label: 'Origin',
        state: AssemblyRowState.none,
        expandable: true,
        open: open,
        count: originItems.length,
      ),
      k,
    );
    if (!shown || !open) return;
    for (final (id, suffix, kind, plabel) in originItems) {
      final item = AssemblyLiveItem(id, plabel, hidden: l?.hiddenOriginItems.contains(id) ?? false);
      w.add(_liveItemRow('$k$suffix', kind, depth + 1, item, live: l != null), fkey);
    }
  }

  void _emitLive(String k, int depth, _Walk w) {
    final l = _live!;
    final item = _liveItemRow;
    AssemblyTreeRow feature(String key, int d, AssemblyLiveFeature f) => AssemblyTreeRow(
          key: key,
          kind: AssemblyRowKind.feature,
          live: true,
          depth: d,
          label: f.label,
          state: f.state,
          lostReason: f.lostReference,
          leftOutReason: f.leftOut,
          hidden: f.hidden,
          featureId: f.id,
          type: f.type,
        );
    // The folders in order (Origin came first, [_emitOrigin]), each only with something in it; Planes holds only the plane features.
    final folders = [
      ('bodies', 'Bodies', AssemblyRowKind.bodiesFolder, l.bodies.length),
      ('planes', 'Planes', AssemblyRowKind.planesFolder, l.planeFeatures.length),
      ('surfaces', 'Surfaces', AssemblyRowKind.surfacesFolder, l.surfaces.length),
      ('curves', 'Curves', AssemblyRowKind.curvesFolder, l.curves.length),
    ];
    for (final (name, label, kind, count) in folders) {
      if (count == 0) continue;
      final fkey = '$k#$name';
      final open = w.isOpen(fkey);
      final shown = w.add(
        AssemblyTreeRow(
          key: fkey,
          kind: kind,
          live: true,
          depth: depth,
          label: label,
          state: AssemblyRowState.none,
          expandable: true,
          open: open,
          count: count,
        ),
        k,
      );
      if (!shown || !open) continue;
      switch (name) {
        case 'planes':
          for (final f in l.planeFeatures) {
            w.add(feature('$k#plane:feature:${f.id}', depth + 1, f), fkey);
          }
        case 'bodies':
          final grouped = <String, List<AssemblyLiveItem>>{};
          for (final it in l.bodies) {
            if (it.group case final group?) (grouped[group.id] ??= []).add(it);
          }
          for (final it in l.bodies) {
            final group = it.group;
            if (group == null) {
              w.add(item('$k#body:${it.id}', AssemblyRowKind.body, depth + 1, it), fkey);
              continue;
            }
            // All of them where the first one is.
            final members = grouped.remove(group.id);
            if (members == null) continue;
            final gkey = '$fkey:${group.id}';
            final open = w.isOpen(gkey);
            final shown = w.add(
              AssemblyTreeRow(
                key: gkey,
                kind: AssemblyRowKind.bodyGroup,
                live: true,
                depth: depth + 1,
                label: group.label,
                state: AssemblyRowState.none,
                expandable: true,
                open: open,
                count: members.length,
              ),
              fkey,
            );
            if (!shown || !open) continue;
            for (final member in members) {
              w.add(item('$k#body:${member.id}', AssemblyRowKind.body, depth + 2, member), gkey);
            }
          }
        case 'surfaces':
          for (final it in l.surfaces) {
            w.add(item('$k#surface:${it.id}', AssemblyRowKind.surface, depth + 1, it), fkey);
          }
        default:
          for (final it in l.curves) {
            w.add(item('$k#curve:${it.id}', AssemblyRowKind.curve, depth + 1, it), fkey);
          }
      }
    }
    // The rollback bar (spec section 13, version 5): whenever the part has a feature, directly before the first rolled-back feature, else
    // after the last; never while a filter is on.
    // Not `live`: the bar is no feature, body or plane, so it has no eye and is never a pick (the view and [_withPick] key on `live`).
    final bar = AssemblyTreeRow(key: '$k#rollback', kind: AssemblyRowKind.rollbackBar, depth: depth, label: 'Rollback', state: AssemblyRowState.none);
    final showBar = w.listed == null && l.features.isNotEmpty;
    var barAdded = false;
    for (final f in l.features) {
      if (showBar && !barAdded && f.rolledBack) {
        w.add(bar, k);
        barAdded = true;
      }
      w.add(feature('$k#feature:${f.id}', depth, f), k);
    }
    if (showBar && !barAdded) w.add(bar, k);
  }

  void _emitFeatures(String ownerKey, int depth, _Walk w) {
    final fs = _features[ownerKey];
    if (fs == null) return;
    for (final f in fs) {
      w.add(
        AssemblyTreeRow(
          key: '$ownerKey#feature:${f.id}',
          kind: AssemblyRowKind.feature,
          depth: depth,
          label: f.label,
          state: AssemblyRowState.none,
          featureId: f.id,
        ),
        ownerKey,
      );
    }
  }
}
