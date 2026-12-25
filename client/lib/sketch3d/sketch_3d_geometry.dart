import 'package:vector_math/vector_math.dart' as vm;
import 'package:vector_math/vector_math_64.dart';

import '../viewport3d/sketch_geometry_3d.dart';
import 'bends.dart';
import 'sketch_3d_state.dart';

vm.Vector3 _narrow(Vector3 v) => vm.Vector3(v.x, v.y, v.z);

/// [state] as the 3D view draws any sketch. A line still runs from corner to corner; one that ends in a bend is drawn round.
SketchGeometry3D sketch3DGeometry(Sketch3DState state) => SketchGeometry3D(
      lineSegments: [for (final l in state.lines) (_narrow(state.placeOf(l.a)!), _narrow(state.placeOf(l.b)!))],
      lineIds: [for (final l in state.lines) l.id],
      points: [for (final p in state.points) _narrow(p.at)],
      pointIds: [for (final p in state.points) p.id],
      circlePolygons: const [],
      circleIds: const [],
      lineCurves: {
        for (final e in bentLines(state, roundCorners(state)).entries) e.key: [...e.value.map(_narrow)],
      },
      constructionIds: {for (final l in state.lines) if (l.construction) l.id},
    );
