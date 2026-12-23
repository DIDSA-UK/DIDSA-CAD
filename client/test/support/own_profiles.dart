// A made-up printer and filament of the user's own, for the slicer tests.
import 'package:didsa_cad_client/slicer/my_profiles.dart';

MyPrinter ownPrinter({String id = 'my-a', String name = 'Shed printer', String base = 'tested', double width = 300, double depth = 300, double nozzleC = 260, double speed = 150, bool confirmed = true}) => MyPrinter(
      id: id,
      name: name,
      base: base,
      baseName: 'Creality Ender-3 V2 Neo 0.4 nozzle',
      confirmed: confirmed,
      numbers: {
        'width_mm': width,
        'depth_mm': depth,
        'height_mm': 300,
        'nozzle_mm': 0.4,
        'max_nozzle_c': nozzleC,
        'max_bed_c': 100,
        'max_speed_mm_s': speed,
        'max_acceleration_mm_s2': 1000,
      },
    );

MyFilament ownFilament({String id = 'my-f', String name = 'Shed PLA', String base = 'pla', double nozzle = 205}) =>
    MyFilament(id: id, name: name, base: base, baseName: 'Creality Generic PLA', numbers: {'nozzle_c': nozzle, 'bed_c': 50});
