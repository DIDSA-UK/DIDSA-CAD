/// Whether this device runs on mains power: only then does the offline slicer work on what nobody has asked for yet.
library;

import 'dart:ffi';
import 'dart:io';

/// A PC that can say so. A phone counts as one on its battery: nothing here asks it.
bool onMainsPower() {
  try {
    if (Platform.isLinux) return linuxOnMains(Directory('/sys/class/power_supply'));
    if (Platform.isWindows) return _windowsOnMains();
  } catch (_) {
    // It does not say.
  }
  return false;
}

/// [supplies] has a folder for each battery and each charger. A mouse's battery says that it is a device's.
bool linuxOnMains(Directory supplies) {
  String? read(Directory of, String name) {
    final file = File('${of.path}/$name');
    return file.existsSync() ? file.readAsStringSync().trim() : null;
  }

  if (!supplies.existsSync()) return false;
  for (final one in supplies.listSync().map((e) => Directory(e.path))) {
    if (read(one, 'type') == 'Battery' && read(one, 'scope') != 'Device' && read(one, 'status') == 'Discharging') return false;
  }
  return true;
}

bool _windowsOnMains() {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final allocate = kernel.lookupFunction<Pointer<Uint8> Function(Uint32, Size), Pointer<Uint8> Function(int, int)>('LocalAlloc');
  final free = kernel.lookupFunction<Pointer<Uint8> Function(Pointer<Uint8>), Pointer<Uint8> Function(Pointer<Uint8>)>('LocalFree');
  final ask = kernel.lookupFunction<Int32 Function(Pointer<Uint8>), int Function(Pointer<Uint8>)>('GetSystemPowerStatus');
  final status = allocate(0x40, 12); // SYSTEM_POWER_STATUS, all zeros
  if (status == nullptr) return false;
  try {
    return ask(status) != 0 && status.value == 1; // its first byte: 1 for mains, 0 for battery, 255 for not known
  } finally {
    free(status);
  }
}
