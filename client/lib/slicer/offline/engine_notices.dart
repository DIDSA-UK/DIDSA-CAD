/// The licences of everything inside the offline engine, for the app's licence page. `tools/offline_engine/build.mjs` writes them down as it
/// builds the engine, so none can be forgotten.
library;

import 'package:flutter/foundation.dart' show LicenseEntry, LicenseEntryWithLineBreaks, LicenseRegistry, TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart' show rootBundle;

bool _registered = false;

/// Once is enough, however often it is asked for.
void registerEngineNotices() {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    yield* Stream.fromIterable(readEngineNotices(await rootBundle.loadString('assets/offline_engine/NOTICES.txt', cache: false)));
    // Linked into the Windows app (`windows/runner/CMakeLists.txt`).
    if (defaultTargetPlatform == TargetPlatform.windows) yield const LicenseEntryWithLineBreaks(['Microsoft WebView2 SDK 1.0.1418.22'], _webView2);
  });
}

List<LicenseEntry> readEngineNotices(String text) => [
      for (final notice in text.split('\n\n${'-' * 80}\n\n')) LicenseEntryWithLineBreaks([notice.substring(0, notice.indexOf('\n'))], notice.substring(notice.indexOf('\n') + 1).trim()),
    ];

const String _webView2 = '''
Copyright (C) Microsoft Corporation. All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

   * Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.
   * Redistributions in binary form must reproduce the above
copyright notice, this list of conditions and the following disclaimer
in the documentation and/or other materials provided with the
distribution.
   * The name of Microsoft Corporation, or the names of its contributors
may not be used to endorse or promote products derived from this
software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.''';
