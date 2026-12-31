Name: Cover strip 30x20

I drew a 30 x 20 mm strip with a 5 mm round top right corner and a 6 mm hole. I assumed the hole is 10 mm from the left and bottom edges.

```json
{"version": 1, "steps": [
  {"local_id": "s", "kind": "sketch", "plane": "XY"},
  {"local_id": "p1", "kind": "sketch_point", "sketch_feature_id": "s", "x": -4, "y": -6},
  {"local_id": "p2", "kind": "sketch_point", "sketch_feature_id": "s", "x": 26, "y": -6},
  {"local_id": "p3", "kind": "sketch_point", "sketch_feature_id": "s", "x": 26, "y": 9},
  {"local_id": "p4", "kind": "sketch_point", "sketch_feature_id": "s", "x": 21, "y": 14},
  {"local_id": "p5", "kind": "sketch_point", "sketch_feature_id": "s", "x": -4, "y": 14},
  {"local_id": "c", "kind": "sketch_point", "sketch_feature_id": "s", "x": 21, "y": 9},
  {"local_id": "h", "kind": "sketch_point", "sketch_feature_id": "s", "x": 6, "y": 4},
  {"local_id": "l1", "kind": "sketch_line", "sketch_feature_id": "s", "start_point_id": "p1", "end_point_id": "p2"},
  {"local_id": "l2", "kind": "sketch_line", "sketch_feature_id": "s", "start_point_id": "p2", "end_point_id": "p3"},
  {"local_id": "a1", "kind": "sketch_arc", "sketch_feature_id": "s", "center_point_id": "c", "start_point_id": "p3", "end_point_id": "p4"},
  {"local_id": "l3", "kind": "sketch_line", "sketch_feature_id": "s", "start_point_id": "p4", "end_point_id": "p5"},
  {"local_id": "l4", "kind": "sketch_line", "sketch_feature_id": "s", "start_point_id": "p5", "end_point_id": "p1"},
  {"local_id": "o", "kind": "sketch_circle", "sketch_feature_id": "s", "center_point_id": "h", "radius": 3}
]}
```
