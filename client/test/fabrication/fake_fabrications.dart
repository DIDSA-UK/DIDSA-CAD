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

  /// Lines that are not in their sketch any more: `<sketch>/<line>`.
  Set<String> gone = {};

  /// Members with no material: their mass is not known.
  Set<String> withoutMaterial = {};

  /// Stands in for the server: null does as usual.
  Future<http.Response?> Function(String call)? before;

  /// Called when a change is saved and before it is answered.
  Future<http.Response?> Function(String call)? after;

  static final RegExp _path = RegExp(r'^/document/parts/[^/]+/fabrication-features(?:/([^/]+)(/state)?)?$');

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
    return {
      'type': 'fabrication',
      'id': id,
      'state': {
        ...state,
        'members': {
          ...state['members'] as Map<String, dynamic>,
          for (final m in members.keys)
            m: (state['members'] as Map<String, dynamic>)[m] ??
                {'section': null, 'up': [0.0, 1.0, 0.0], 'turn': 0.0, 'mirror': false, 'anchor': 5, 'shift': [0.0, 0.0]},
        },
      },
      'unsaved_up': unsavedUp.contains(id),
      'members': [...members.values],
      'joints': <Object>[],
      'warnings': [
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
    if (path == '/document/sections/outline') {
      final dims = (jsonDecode(request.body) as Map<String, dynamic>)['dims'] as Map<String, dynamic>;
      if (dims['t'] is num && dims['h'] is num && (dims['t'] as num) * 2 >= (dims['h'] as num)) {
        return json({'detail': {'type': 'invalid_section', 'reason': 'The wall is too thick to leave a hole.'}}, 422);
      }
      return json(recorded['outline']);
    }
    final match = _path.firstMatch(path);
    if (match == null) return null;
    final id = match.group(1);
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
