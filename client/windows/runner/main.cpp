#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

// The app's only web view is the one the offline slicer runs in (lib/slicer/offline/engine_page.dart), and it needs no network. Its page's own
// rules do not stop everything: WebView2 sends the request for a page before it asks whether it may go there. So its whole browser has no way
// out: no names are looked up, all traffic goes to a proxy that is not there, this computer's own addresses too, and nothing goes round it.
// A web view that does need the network would need an environment of its own.
constexpr wchar_t kNoNetwork[] =
    L"--host-resolver-rules=\"MAP * ~NOTFOUND\" --proxy-server=http://127.0.0.1:1 --proxy-bypass-list=<-loopback> "
    L"--force-webrtc-ip-handling-policy=disable_non_proxied_udp --disable-background-networking --disable-component-update";

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  ::SetEnvironmentVariableW(L"WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS", kNoNetwork);

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"didsa_cad_client", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
