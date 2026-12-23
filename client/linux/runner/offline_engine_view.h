#ifndef RUNNER_OFFLINE_ENGINE_VIEW_H_
#define RUNNER_OFFLINE_ENGINE_VIEW_H_

#include <flutter_linux/flutter_linux.h>

// The web views the offline slicer runs in: in no window, never seen, each closed after one job.
//
// Channel "didsa/offline_engine". From the app: "open" {id, html}, "run" {id, script}, "close" {id}. To the app: "message" {id, text}, and
// "gone" {id} when the web process has ended by itself, as when it needs more memory than it may have.
void offline_engine_view_register(FlBinaryMessenger* messenger);

#endif  // RUNNER_OFFLINE_ENGINE_VIEW_H_
