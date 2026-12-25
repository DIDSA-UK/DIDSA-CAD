import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:vector_math/vector_math_64.dart';

/// Two legs of 400 and a beam of 600, on the ground at the origin: `left`, `beam`, `right`. The feet are the origin and `d`.
Sketch3DState portal() => Sketch3DState(
      points: [
        Sketch3DPoint('b', Vector3(0, 400, 0)),
        Sketch3DPoint('c', Vector3(600, 400, 0)),
        Sketch3DPoint('d', Vector3(600, 0, 0)),
      ],
      lines: const [
        Sketch3DLine('left', originId, 'b'),
        Sketch3DLine('beam', 'b', 'c'),
        Sketch3DLine('right', 'c', 'd'),
      ],
      relations: [
        Sketch3DRelation(id: 'up1', kind: 'same', points: const [originId, 'b'], axes: 'xz', inferred: true),
        Sketch3DRelation(id: 'level', kind: 'same', points: const ['b', 'c'], axes: 'yz', inferred: true),
        Sketch3DRelation(id: 'up2', kind: 'same', points: const ['c', 'd'], axes: 'xz', inferred: true),
      ],
      sizes: const [
        Sketch3DSize(id: 'high', kind: 'length', lines: ['left'], value: 400),
        Sketch3DSize(id: 'span', kind: 'length', lines: ['beam'], value: 600),
      ],
    );
