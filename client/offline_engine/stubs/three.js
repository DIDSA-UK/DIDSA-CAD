// The few parts of three.js the engine uses. The whole library would be most of the size of the app's engine file.
import { Box2 } from 'three/src/math/Box2.js';
import { Box3 } from 'three/src/math/Box3.js';
import { BufferGeometry } from 'three/src/core/BufferGeometry.js';
import { Euler } from 'three/src/math/Euler.js';
import { Matrix3 } from 'three/src/math/Matrix3.js';
import { Matrix4 } from 'three/src/math/Matrix4.js';
import { Mesh } from 'three/src/objects/Mesh.js';
import { Object3D } from 'three/src/core/Object3D.js';
import { Plane } from 'three/src/math/Plane.js';
import { Quaternion } from 'three/src/math/Quaternion.js';
import { Vector2 } from 'three/src/math/Vector2.js';
import { Vector3 } from 'three/src/math/Vector3.js';
import { BufferAttribute, Float32BufferAttribute } from 'three/src/core/BufferAttribute.js';

// The model has a look in Kiri; nobody sees it here.
class MeshPhongMaterial {}

export const THREE = {
    MeshPhongMaterial,
    DoubleSide: 2,
    Group: Object3D,
    Box2, Box3, BufferAttribute, BufferGeometry, Euler, Float32BufferAttribute, Matrix3, Matrix4, Mesh, Object3D, Plane, Quaternion, Vector2, Vector3,
};

// Only for drawing.
const none = {};
export {
    none as BufferGeometryUtils, none as Line2, none as LineGeometry, none as LineMaterial, none as LineSegments2, none as LineSegmentsGeometry,
    none as MeshBVHLib, none as SVGLoader,
};
