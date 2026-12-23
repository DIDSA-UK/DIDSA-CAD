#ifndef RUNNER_OFFLINE_ENGINE_VIEW_H_
#define RUNNER_OFFLINE_ENGINE_VIEW_H_

#include <flutter/binary_messenger.h>

// The hidden web view the offline slicer runs in: lib/slicer/offline/engine_page.dart. The same messages as on Linux.
void RegisterOfflineEngineView(flutter::BinaryMessenger* messenger);

// Ends every view that is still open. Before the engine it talks to is gone.
void CloseOfflineEngineViews();

#endif  // RUNNER_OFFLINE_ENGINE_VIEW_H_
