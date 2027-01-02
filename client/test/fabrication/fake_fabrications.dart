import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:http/http.dart' as http;
import 'package:vector_math/vector_math_64.dart' show Vector3;

import '../sketch3d/box_mesh.dart';
import '../sketch3d/fake_sketch_http.dart' show json;

/// Recorded from a real server (`backend` at 5f01e2a); [sections] cut down to a few families.
final Map<String, dynamic> recorded = _fixture('answers');
final Map<String, dynamic> sections = _fixture('sections');

/// Also from a real server (this branch's): a table and a cage of twelve, the ways to make a corner of the table (without their meshes), its
/// frame after that corner was changed, its cut list, and that with bars that are too short.
final Map<String, dynamic> realFrames = _fixture('frames');

/// From a real server too: what `from-plan` and `outline` answer for the plan in `section_answer.md`.
final Map<String, dynamic> ownSection = _fixture('own_section');

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('test/fabrication/fixtures/$name.json').readAsStringSync()) as Map<String, dynamic>;

Map<String, dynamic> boxMeshJson() {
  final m = boxMesh(Vector3(0, -25, -25), Vector3(500, 25, 25)).mesh;
  return {
    'vertices': m.vertices,
    'normals': m.normals,
    'triangle_indices': m.triangleIndices,
    'edges': m.edges,
    'face_ids': m.faceIds,
    'edge_ids': m.edgeIds,
    'topology_vertices': m.topologyVertices,
    'topology_vertex_ids': m.topologyVertexIds,
    'face_edge_ids': m.faceEdgeIds,
    'face_is_planar': m.faceIsPlanar,
  };
}

/// The fabrications of one Part over HTTP. Members are boxes: only which there are is worked out here, by [linesOf] for a whole sketch.
class FakeFabrications {
  /// By feature.
  final Map<String, Map<String, dynamic>> frames = {};
  int _made = 0;

  /// Every call that changes something, with how many sources it sent: `create 1`, `state 3`.
  final List<String> calls = [];

  /// The lines of a sketch that can be members.
  List<String> Function(String sketchFeatureId) linesOf = (_) => const [];

  /// Where members meet, whichever of them there are: `{ends, at, kind, order}`.
  List<Map<String, dynamic>> corners = [];

  /// The ways that every one of them can be made.
  List<String> kinds = ['mitre', 'through', 'open'];

  /// Where three meet, each two of them can be mitred too.
  bool mitresOfTwo = false;
  List<Map<String, dynamic>> warnings = [];

  /// Members that are one piece with others.
  List<List<String>> bent = [];

  /// The bodies of the calls about sections of the user's own, by the last part of their path.
  final List<(String, Map<String, dynamic>)> drawn = [];

  /// Why `from-sketch` and `from-plan` refuse, when they do.
  String? noSection;

  /// The drawing of a section of the user's own.
  Map<String, dynamic> ownOutline = ownSection['outline'] as Map<String, dynamic>;

  /// What the cut list was asked for.
  final List<Map<String, dynamic>> listed = [];

  /// Lines that are not in their sketch any more: `<sketch>/<line>`.
  Set<String> gone = {};

  /// Members with no material: their mass is not known.
  Set<String> withoutMaterial = {};

  /// Stands in for the server: null does as usual.
  Future<http.Response?> Function(String call)? before;

  /// Called when a change is saved and before it is answered.
  Future<http.Response?> Function(String call)? after;

  static final RegExp _path = RegExp(r'^/document/parts/[^/]+/fabrication-features(?:/([^/]+)(/state|/joint-options)?)?$');
  static final RegExp _cutListPath = RegExp(r'^/document/parts/[^/]+/cut-list(\.csv)?$');

  List<Map<String, dynamic>> _joints(Map<String, dynamic> state, Set<String> members) => [
        for (final corner in corners)
          if ([for (final e in corner['ends'] as List) if (members.contains(memberOfEnd(e as String))) e] case final ends when ends.length > 1)
            {
              ...corner,
              'ends': ends,
              'radius': null,
              'gap': state['gap'] ?? 0.0,
              'chosen': false,
              'possible': kinds,
              for (final j in (state['joints'] as List?) ?? const [])
                if (((j as Map)['ends'] as List).toSet().containsAll(ends)) ...{
                  'kind': j['kind'],
                  'order': j['order'] ?? corner['order'],
                  'radius': j['radius'],
                  if (j['gap'] != null) 'gap': j['gap'],
                  'chosen': true,
                },
            },
      ];

  /// Every member is one piece of 500, all of them alike.
  Map<String, dynamic> cutList(double stock) {
    final bodies = [for (final id in frames.keys) for (final m in feature(id)['members'] as List) (m as Map)['body_id'] as String];
    const of = {'section': 'SHS 50x50x3', 'standard': 'EN 10219-2', 'material': 'S235JRH Steel'};
    final n = bodies.length;
    return {
      'items': [
        if (n > 0)
          {
            'item': 1,
            'quantity': n,
            ...of,
            'length_mm': 500.0,
            'ends': [for (var i = 0; i < 2; i++) {'angle_deg': 0.0, 'plane_deg': 0.0, 'cut': 'square'}],
            'mass_each_kg': 2.0,
            'mass_total_kg': 2.0 * n,
            'body_ids': bodies,
            'handed': false,
          },
      ],
      'bars': [
        if (n > 0)
          {...of, 'stock_mm': stock, 'quantity': 1, 'pieces': [for (var i = 0; i < n; i++) {'item': 1, 'length_mm': 500.0}], 'offcut_mm': stock - 500 * n},
      ],
      'too_long': <Object>[],
      'totals': {'mass_kg': 2.0 * n, 'length_mm': 500.0 * n, 'bars': n > 0 ? 1 : 0, 'least_bars': n > 0 ? 1 : 0},
      'not_counted': <Object>[],
    };
  }

  Map<String, dynamic> feature(String id) {
    final state = frames[id]!;
    final members = <String, Map<String, dynamic>>{};
    final lost = <String>[];
    for (final (i, s) in FabricationState(state).sources.indexed) {
      final edge = s.line?.edgeRef;
      final lines = s.isWholeSketch
          ? [for (final l in linesOf(s.sketchFeatureId!)) if (!s.except.contains(l)) '${s.sketchFeatureId}/$l']
          : edge != null
              ? [s.id]
              : ['${s.line!.sketch3DFeatureId ?? 'of-${s.line!.sketchId}'}/${s.line!.sketch3DLineId ?? s.line!.entityId}'];
      for (final line in lines) {
        if (gone.contains(line)) {
          lost.add('state.sources[$i].line');
          continue;
        }
        final member = memberIdOf(line);
        members[member] = {
          'id': member,
          'line_ids': [member],
          'body_id': '$id#$member',
          'source_id': s.id,
          'section': s.section,
          'start': [0, 0, 0],
          'end': [500, 0, 0],
          'up': [0, 1, 0],
          'length_mm': 500.0,
          'mass_kg': withoutMaterial.contains(member) ? null : 2.0,
          'item': null,
          'ends': <Object>[],
        };
      }
    }
    final lines = members.keys.toSet();
    for (final piece in bent) {
      if (!piece.every(members.containsKey)) continue;
      members[piece.first]!['line_ids'] = piece;
      piece.skip(1).forEach(members.remove);
    }
    return {
      'type': 'fabrication',
      'id': id,
      'state': {
        ...state,
        'members': {
          ...state['members'] as Map<String, dynamic>,
          for (final m in lines)
            m: (state['members'] as Map<String, dynamic>)[m] ??
                {'section': null, 'up': [0.0, 1.0, 0.0], 'turn': 0.0, 'mirror': false, 'anchor': 5, 'shift': [0.0, 0.0]},
        },
      },
      'unsaved_up': unsavedUp.contains(id),
      'members': [...members.values],
      'joints': _joints(state, lines),
      'warnings': [
        ...warnings,
        for (final _ in lost)
          {'code': 'line_lost', 'message': 'Its line is gone, so this member is left out', 'member_ids': <String>[], 'ends': <Object>[]},
      ],
      'has_lost_reference': lost.isNotEmpty,
      'lost_references': lost,
      'reference_reasons': {for (final path in lost) path: 'line_missing'},
      'locked': false,
      'produces': 'body',
    };
  }

  /// Frames with a member whose `up` is not stored.
  Set<String> unsavedUp = {};

  List<Map<String, dynamic>> meshes({Set<String> without = const {}}) => [
        for (final id in frames.keys)
          if (!without.contains(id))
            for (final m in feature(id)['members'] as List)
              {
                'body_id': (m as Map)['body_id'],
                'source': 'computed',
                'name': FabricationState(frames[id]!).sectionByKey(m['section'] as String)!.choice.section.name,
                'mesh_key': m['body_id'],
                'mesh': boxMeshJson(),
              },
      ];

  /// Null when the request is not about fabrications or sections.
  Future<http.Response?> handle(http.Request request) async {
    final path = request.url.path;
    if (path == '/document/sections') return json(sections);
    if (path == '/document/sections/from-sketch' || path == '/document/sections/from-plan') {
      drawn.add((path.split('/').last, jsonDecode(request.body) as Map<String, dynamic>));
      if (noSection case final reason?) return json({'detail': {'type': 'invalid_section', 'reason': reason}}, 422);
      return json(ownSection['from_plan']);
    }
    if (path == '/document/sections/outline') {
      if ((jsonDecode(request.body) as Map<String, dynamic>)['shape'] == 'own') {
        drawn.add(('outline', jsonDecode(request.body) as Map<String, dynamic>));
        return json(ownOutline);
      }
      if ((jsonDecode(request.body) as Map<String, dynamic>)['shape'] == 'angle') return json(realFrames['angle_outline']);
      final dims = (jsonDecode(request.body) as Map<String, dynamic>)['dims'] as Map<String, dynamic>;
      if (dims['t'] is num && dims['h'] is num && (dims['t'] as num) * 2 >= (dims['h'] as num)) {
        return json({'detail': {'type': 'invalid_section', 'reason': 'The wall is too thick to leave a hole.'}}, 422);
      }
      return json(recorded['outline']);
    }
    if (_cutListPath.firstMatch(path) case final match?) {
      final asked = jsonDecode(request.body) as Map<String, dynamic>;
      listed.add(asked);
      if (await before?.call('cut-list') case final instead?) return instead;
      if (match.group(1) != null) return http.Response('Item;Quantity\r\n1;3\r\n', 200);
      return json(cutList((asked['stock_mm'] as num?)?.toDouble() ?? 6000));
    }
    final match = _path.firstMatch(path);
    if (match == null) return null;
    final id = match.group(1);
    if (match.group(2) == '/joint-options') {
      final ends = ((jsonDecode(request.body) as Map<String, dynamic>)['ends'] as List).cast<String>();
      if (await before?.call('options') case final instead?) return instead;
      final joints = feature(id!)['joints'] as List;
      final joint = joints.cast<Map<String, dynamic>>().where((j) => (j['ends'] as List).toSet().containsAll(ends)).firstOrNull;
      return json([
        if (joint != null)
          for (final kind in kinds)
            {
              'ends': ends,
              'kind': kind,
              'order': kind == 'through' ? joint['order'] ?? [for (final e in ends) memberOfEnd(e)] : null,
              'radius': null,
              'chosen': kind == joint['kind'],
              'warnings': <Object>[],
              'bodies': [for (final e in ends) {'member_id': memberOfEnd(e), 'mesh': boxMeshJson()}],
            },
        if (joint != null && mitresOfTwo && ends.length == 3)
          for (final e in ends)
            {
              'ends': [for (final other in ends) if (other != e) other],
              'kind': 'mitre',
              'order': null,
              'radius': null,
              'chosen': false,
              'warnings': <Object>[],
              'bodies': [for (final e in ends) {'member_id': memberOfEnd(e), 'mesh': boxMeshJson()}],
            },
      ]);
    }
    if (request.method == 'GET') return frames.containsKey(id) ? json(feature(id!)) : json({'detail': 'Unknown feature'}, 404);
    final state = (jsonDecode(request.body) as Map<String, dynamic>)['state'] as Map<String, dynamic>;
    final call = '${id == null ? 'create' : 'state'} ${(state['sources'] as List).length}';
    calls.add(call);
    if (await before?.call(call) case final instead?) return instead;
    for (final s in state['sections'] as List) {
      final section = (s as Map)['section'] as Map;
      if (['key', 'family', 'standard'].any((k) => section[k] == '')) return json({'detail': {'type': 'invalid_state', 'reason': "'' is not a name."}}, 422);
    }
    if (id == null && (state['sources'] as List).isEmpty) return json({'detail': {'type': 'no_lines'}}, 422);
    if (id != null && !frames.containsKey(id)) return json({'detail': 'Unknown feature'}, 404);
    final saved = id ?? 'frame-${++_made}';
    frames[saved] = state;
    unsavedUp.remove(saved);
    if (await after?.call(call) case final instead?) return instead;
    return json(feature(saved), id == null ? 201 : 200);
  }
}
