/// The licences of everything inside the offline engine, for the app's licence page. `tools/offline_engine/build.mjs` writes them down as it
/// builds the engine, so none can be forgotten.
library;

import 'package:flutter/foundation.dart' show LicenseEntry, LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/services.dart' show rootBundle;

bool _registered = false;

/// Once is enough, however often it is asked for.
void registerEngineNotices() {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    yield* Stream.fromIterable(readEngineNotices(await rootBundle.loadString('assets/offline_engine/NOTICES.txt', cache: false)));
  });
}

List<LicenseEntry> readEngineNotices(String text) => [
      for (final notice in text.split('\n\n${'-' * 80}\n\n')) LicenseEntryWithLineBreaks([notice.substring(0, notice.indexOf('\n'))], notice.substring(notice.indexOf('\n') + 1).trim()),
    ];
