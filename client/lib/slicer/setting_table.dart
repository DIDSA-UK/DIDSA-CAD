/// Every setting the app can show, in our own words: what it is called, what it does, and where it belongs. No drawing, no state.
///
/// The server says which of them a printer has, what each usually is and how far it goes (`SlicerDefaults`). One that the server does not
/// offer is not shown, and neither is one that is not here. The names are the API's (`docs/slicer-worker-briefs.md`).
library;

import 'slicer_api.dart' show SettingName;

enum SettingGroup {
  layers('Layers'),
  walls('Walls, top and bottom'),
  infill('Infill'),
  size('Fit and size'),
  speed('Speed'),
  heat('Heat and fan'),
  supports('Supports'),
  grip('Holding to the plate'),
  plastic('Plastic flow');

  const SettingGroup(this.label);

  final String label;
}

/// What a value set by hand was chosen for. When that changes, the value goes: a fan speed for PLA would spoil ABS.
enum SettingFor { part, quality, filament }

typedef SettingWord = ({String value, String label, String help});

class SettingAbout {
  const SettingAbout(this.name, this.label, this.group, this.help, {this.unit = '', this.whole = false, this.words = const [], this.follows, this.chosenFor = SettingFor.part, this.also = '', this.detail = ''});

  final String name;
  final String label;
  final SettingGroup group;
  final String help;

  /// What else to know, where there is room for it: when it is being set, and for an AI.
  final String detail;
  String get helpInFull => [help, detail].where((text) => text.isNotEmpty).join(' ');
  final String unit;
  final bool whole;

  /// Empty for a number.
  final List<SettingWord> words;

  /// The setting it changes in proportion to, for as long as it is not set by hand.
  final String? follows;
  final SettingFor chosenFor;

  /// Other words people search for.
  final String also;
}

const String _mm = 'mm', _speed = 'mm/s', _accel = 'mm/s²';
const SettingFor _quality = SettingFor.quality, _filament = SettingFor.filament;

const List<SettingWord> _offOn = [(value: 'off', label: 'Off', help: ''), (value: 'on', label: 'On', help: '')];

/// How wide a gap may be and still be filled. The notice about an object in pieces names it.
const String kClosedGap = 'closed_gap_mm';

const List<SettingAbout> kSettingTable = [
  // Layers
  SettingAbout(SettingName.layerHeight, 'Layer height', SettingGroup.layers, 'Thin layers look better and take longer.', unit: _mm, chosenFor: _quality),
  SettingAbout('first_layer_height_mm', 'First layer height', SettingGroup.layers, 'A thicker first layer forgives a plate that is not quite flat.', unit: _mm, chosenFor: _quality),
  SettingAbout('seam', 'Seam', SettingGroup.layers, 'Every layer starts and ends somewhere, which leaves a small mark. This is where.', also: 'scar line', words: [
    (value: 'aligned', label: 'In a line', help: 'One neat line, in a corner if there is one.'),
    (value: 'aligned_back', label: 'In a line at the back', help: 'One neat line, kept to the back of the part.'),
    (value: 'back', label: 'Back', help: 'As far back as each layer goes.'),
    (value: 'nearest', label: 'Nearest', help: 'Wherever the nozzle happens to be. A little quicker.'),
    (value: 'random', label: 'Scattered', help: 'No line, but small marks all over.'),
  ]),
  // Walls, top and bottom
  SettingAbout(SettingName.walls, 'Wall thickness', SettingGroup.walls, 'How thick the outside of the part is. Thicker is stronger and slower.', also: 'perimeters loops shells'),
  SettingAbout('wall_order', 'Order of the walls', SettingGroup.walls, 'Which of the lines that make up a wall is printed first.', also: 'perimeters sequence', words: [
    (value: 'inner_first', label: 'Inside first', help: 'Best for parts that lean outwards.'),
    (value: 'outer_first', label: 'Outside first', help: 'Truest to size, but slopes come out worse.'),
    (value: 'inner_outer_inner', label: 'Inside, outside, inside', help: 'Close to true size, with a cleaner surface. Needs three walls or more.'),
  ]),
  SettingAbout('top_layers', 'Top layers', SettingGroup.walls, 'How many solid layers close the top. More if you can see the infill through it.', whole: true, follows: SettingName.layerHeight, also: 'shell roof'),
  SettingAbout('bottom_layers', 'Bottom layers', SettingGroup.walls, 'How many solid layers there are under the part.', whole: true, follows: SettingName.layerHeight, also: 'shell floor'),
  SettingAbout('top_smoothing', 'Smooth the top', SettingGroup.walls, 'Goes over flat tops again with a hot nozzle and very little plastic. Smoother, and slower.', also: 'ironing', words: [
    (value: 'off', label: 'Off', help: ''),
    (value: 'last', label: 'Only the very top', help: 'The highest flat face of the part.'),
    (value: 'top', label: 'Every top', help: 'All flat faces that look up.'),
    (value: 'all', label: 'Every solid layer', help: 'Also those inside, which nobody sees. Very slow.'),
  ]),
  SettingAbout('outer_wall_line_mm', 'Outside wall line width', SettingGroup.walls, 'How wide a line the nozzle lays for the outermost wall.', unit: _mm, chosenFor: _quality, also: 'extrusion'),
  SettingAbout('inner_wall_line_mm', 'Inside wall line width', SettingGroup.walls, 'How wide the lines of the other walls are.', unit: _mm, chosenFor: _quality, also: 'extrusion'),
  SettingAbout('top_line_mm', 'Top line width', SettingGroup.walls, 'How wide the lines are that you see on top. Narrow ones look finer.', unit: _mm, chosenFor: _quality, also: 'extrusion'),
  SettingAbout('first_layer_line_mm', 'First layer line width', SettingGroup.walls, 'Wide lines on the first layer hold on to the plate better.', unit: _mm, chosenFor: _quality, also: 'extrusion'),
  // Infill
  SettingAbout(SettingName.infill, 'Infill', SettingGroup.infill, 'How much of the inside is plastic. 15% suits most parts.', unit: '%', also: 'density'),
  SettingAbout('infill_pattern', 'Infill pattern', SettingGroup.infill, 'The shape of the lattice inside.', also: 'fill', words: [
    (value: 'grid', label: 'Grid', help: 'Simple and quick. Its lines cross, so the nozzle can catch on them.'),
    (value: 'gyroid', label: 'Gyroid', help: 'Curved, and about as strong every way. A good choice for most parts.'),
    (value: 'cubic', label: 'Cubic', help: 'Cubes standing on a corner. Strong every way.'),
    (value: 'adaptive_cubic', label: 'Cubic, open in the middle', help: 'Large cubes deep inside and small ones near the walls. Saves plastic in big parts.'),
    (value: 'crosshatch', label: 'Crosshatch', help: 'Quick, and its lines do not cross within a layer.'),
    (value: 'honeycomb', label: 'Honeycomb', help: 'Strong from above, but slow.'),
    (value: 'honeycomb_3d', label: '3D honeycomb', help: 'Strong every way, and slow.'),
    (value: 'triangles', label: 'Triangles', help: 'Stiff against bending sideways.'),
    (value: 'lines', label: 'Lines', help: 'The quickest to print, and not very strong.'),
    (value: 'rectilinear', label: 'Straight, crossing each layer', help: 'Straight lines, turned on every layer.'),
    (value: 'aligned_rectilinear', label: 'Straight, all one way', help: 'Straight lines that lie on top of each other. Strong one way only.'),
    (value: 'concentric', label: 'Rings', help: 'Follows the outline inwards. For parts that should bend.'),
    (value: 'lightning', label: 'Lightning', help: 'Only just enough to hold the top up. Very light, and not strong.'),
  ]),
  SettingAbout('infill_overlap_percent', 'Infill overlap', SettingGroup.infill, 'How far the infill runs into the walls. More holds better, but can show on the outside.', unit: '%'),
  SettingAbout('infill_line_mm', 'Infill line width', SettingGroup.infill, 'How wide the lines inside are.', unit: _mm, chosenFor: _quality, also: 'extrusion'),
  // Fit and size
  SettingAbout('hole_size_mm', 'Hole size', SettingGroup.size, 'Printed holes come out a little small. 0.2 makes every upright hole 0.2 mm wider across; a minus makes it narrower.', unit: _mm, also: 'tolerance clearance fit compensation screw'),
  SettingAbout('outer_size_mm', 'Outside size', SettingGroup.size, 'Makes the outside this much wider across, or narrower with a minus.', unit: _mm, also: 'tolerance fit compensation'),
  SettingAbout(
    kClosedGap,
    'Close gaps up to',
    SettingGroup.size,
    'Gaps between walls that are narrower than this are filled, on the whole plate. More joins parts that are a little apart, but also fills narrow slots, small holes and engraved letters. 0 keeps the gaps of the design.',
    unit: _mm,
    also: 'clearance tolerance fuse join closing radius hinge moving engraving',
    detail: 'It works sideways: whether a gap above another part stays open depends on the layer height. '
        'A larger outside size, or a rim under the first layer, can still join parts. '
        'An open gap is no promise that parts will move, because plastic spreads: about 0.3 mm all round is usual, and some printers need more.',
  ),
  SettingAbout('first_layer_shrink_mm', 'Draw in the first layer', SettingGroup.size, 'The first layer is pressed flat and spreads. This draws it in by so much on each side.', unit: _mm, also: "elephant's foot"),
  // Speed
  SettingAbout(SettingName.speed, 'Speed', SettingGroup.speed, 'How fast the inside is printed. The walls and the top go slower, in proportion.', unit: _speed, chosenFor: _quality),
  SettingAbout('outer_wall_speed_mm_s', 'Outside wall speed', SettingGroup.speed, 'Slower gives a cleaner surface.', unit: _speed, chosenFor: _quality, follows: SettingName.speed),
  SettingAbout('inner_wall_speed_mm_s', 'Inside wall speed', SettingGroup.speed, 'For the walls you do not see.', unit: _speed, chosenFor: _quality, follows: SettingName.speed),
  SettingAbout('solid_infill_speed_mm_s', 'Solid layer speed', SettingGroup.speed, 'For the solid layers inside, under the top and above the bottom.', unit: _speed, chosenFor: _quality, follows: SettingName.speed),
  SettingAbout('top_speed_mm_s', 'Top speed', SettingGroup.speed, 'For the surface you see from above.', unit: _speed, chosenFor: _quality, follows: SettingName.speed, also: 'surface'),
  SettingAbout('first_layer_speed_mm_s', 'First layer speed', SettingGroup.speed, 'Slow helps the part to stick.', unit: _speed, chosenFor: _quality),
  SettingAbout('support_speed_mm_s', 'Support speed', SettingGroup.speed, 'Supports need not look good, but they must not fall over.', unit: _speed, chosenFor: _quality),
  SettingAbout('bridge_speed_mm_s', 'Bridge speed', SettingGroup.speed, 'For lines that hang in the air between two sides. Slow keeps them from sagging.', unit: _speed, chosenFor: _quality),
  SettingAbout('travel_speed_mm_s', 'Travel speed', SettingGroup.speed, 'How fast the head moves when it is not printing.', unit: _speed, chosenFor: _quality),
  SettingAbout('acceleration_mm_s2', 'Acceleration', SettingGroup.speed, 'How quickly the head gets up to speed. Less shakes less, and takes longer. The walls and the top change along with it.', unit: _accel, chosenFor: _quality),
  SettingAbout('outer_wall_acceleration_mm_s2', 'Outside wall acceleration', SettingGroup.speed, 'Less gives fewer ripples beside corners.', unit: _accel, chosenFor: _quality, follows: 'acceleration_mm_s2', also: 'ringing ghosting'),
  SettingAbout('first_layer_acceleration_mm_s2', 'First layer acceleration', SettingGroup.speed, 'Gentle starts keep the first lines on the plate.', unit: _accel, chosenFor: _quality),
  // Heat and fan
  SettingAbout(SettingName.nozzle, 'Nozzle temperature', SettingGroup.heat, 'How hot the plastic is melted.', unit: '°C', chosenFor: _filament, also: 'hotend extruder'),
  SettingAbout(SettingName.bed, 'Plate temperature', SettingGroup.heat, 'How warm the plate is kept, so that the part sticks to it.', unit: '°C', chosenFor: _filament, also: 'bed'),
  SettingAbout('fan_percent', 'Fan', SettingGroup.heat, 'The most the fan blows, on layers that are printed quickly.', unit: '%', chosenFor: _filament, also: 'cooling'),
  SettingAbout('fan_low_percent', 'Fan on slow layers', SettingGroup.heat, 'How much it blows on layers that have time to cool by themselves.', unit: '%', chosenFor: _filament, also: 'cooling minimum'),
  SettingAbout('bridge_fan_percent', 'Fan on bridges', SettingGroup.heat, 'How much it blows where a line hangs in the air or leans far out.', unit: '%', chosenFor: _filament, also: 'cooling overhang'),
  SettingAbout('fan_off_layers', 'Layers without a fan', SettingGroup.heat, 'The fan stays off for so many layers from the plate, which helps them to stick.', whole: true, chosenFor: _filament, also: 'cooling'),
  SettingAbout('layer_time_s', 'Least time for a layer', SettingGroup.heat, 'Small layers are slowed down to take at least this long, so that each can set before the next.', unit: 's', chosenFor: _filament, also: 'cooling minimum'),
  // Supports
  SettingAbout(SettingName.supports, 'Supports', SettingGroup.supports, 'Prints pillars under anything that would hang in the air.', also: 'overhang'),
  SettingAbout('support_shape', 'Support shape', SettingGroup.supports, 'What the pillars look like.', also: 'type', words: [
    (value: 'tree', label: 'Branches', help: 'Thin trunks that spread out. Less plastic, and easy to break off.'),
    (value: 'normal', label: 'Blocks', help: 'Straight up from below. Steadier under large flat areas.'),
  ]),
  SettingAbout('support_from_plate_only', 'Only from the plate', SettingGroup.supports, 'No supports that stand on the part itself, so they leave no marks there. What cannot be reached then stays without.', words: _offOn),
  SettingAbout('support_angle_deg', 'Support below this angle', SettingGroup.supports, 'Slopes flatter than this, measured from the plate, get supports. More degrees, more supports.', unit: '°', whole: true, also: 'overhang threshold'),
  SettingAbout('support_gap_mm', 'Gap above supports', SettingGroup.supports, 'Between a support and what it holds up. A larger gap comes off more easily, and leaves the underside rougher.', unit: _mm),
  SettingAbout('support_gap_below_mm', 'Gap below supports', SettingGroup.supports, 'Between a support and the part it stands on.', unit: _mm),
  SettingAbout('support_side_gap_mm', 'Gap beside supports', SettingGroup.supports, 'Between a support and the walls next to it.', unit: _mm),
  // Holding to the plate
  SettingAbout(SettingName.bedGrip, 'Bed grip', SettingGroup.grip, 'A thin rim round the part that holds it down. You peel it off afterwards.', also: 'brim'),
  SettingAbout('brim_width_mm', 'Rim width', SettingGroup.grip, 'How wide that rim is. Only counts while bed grip is on: with Auto the slicer picks the width.', unit: _mm, also: 'brim'),
  SettingAbout('brim_gap_mm', 'Gap to the rim', SettingGroup.grip, 'Between the rim and the part. A small gap makes it easier to peel off.', unit: _mm, also: 'brim'),
  SettingAbout('skirt_loops', 'Lines round the print', SettingGroup.grip, 'Loops round everything before it starts, to get the plastic flowing. Left out where there is no room.', whole: true, also: 'skirt'),
  SettingAbout('skirt_distance_mm', 'Distance of those lines', SettingGroup.grip, 'How far they stay from the parts.', unit: _mm, also: 'skirt'),
  // Plastic flow
  SettingAbout('flow_percent', 'Flow', SettingGroup.plastic, 'How much plastic is pushed out, beside what was worked out. Less if tops bulge, more if there are gaps.', unit: '%', chosenFor: _filament, also: 'extrusion multiplier'),
  SettingAbout('retraction_mm', 'Pull back', SettingGroup.plastic, 'How far the plastic is pulled back before the head moves on, so that it does not leave strings.', unit: _mm, chosenFor: _filament, also: 'retraction stringing'),
  SettingAbout('retraction_speed_mm_s', 'Pull back speed', SettingGroup.plastic, 'How fast that is done, both ways.', unit: _speed, chosenFor: _filament, also: 'retraction'),
  SettingAbout('lift_mm', 'Lift between moves', SettingGroup.plastic, 'Raises the nozzle a little while it crosses the part, so that it does not scratch or knock it.', unit: _mm, chosenFor: _filament, also: 'z hop'),
];

final Map<String, SettingAbout> _byName = {for (final about in kSettingTable) about.name: about};

SettingAbout? aboutSetting(String name) => _byName[name];
