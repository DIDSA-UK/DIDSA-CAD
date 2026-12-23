/// Where the offline engine runs: a page of a hidden web view. Behind an interface, so tests can use a browser of their own.
library;

import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_win_floating/webview_win_floating.dart';

abstract interface class EnginePage {
  /// Shows [html], which sends its messages to `window.DidsaSlicer`. May fail, or never say anything, where there is no web view.
  Future<void> open(String html, void Function(String message) onMessage);

  Future<void> run(String script);

  /// Ends whatever still runs in it. The page is not used again.
  Future<void> close();
}

/// The system's own web view, never shown. It loads nothing but the text it is given: the page itself forbids all network, and every
/// attempt to go anywhere else is refused here.
class HiddenWebView implements EnginePage {
  late final WebViewController _view;
  bool _open = false;
  bool _closed = false;

  @override
  Future<void> open(String html, void Function(String message) onMessage) async {
    // Beside an app in "Program Files", where WebView2 would put its files by itself, nothing may be written.
    final params = Platform.isWindows || Platform.isLinux
        ? WindowsWebViewControllerCreationParams(userDataFolder: '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}offline_slicer')
        : const PlatformWebViewControllerCreationParams();
    if (_closed) return;
    _view = WebViewController.fromPlatformCreationParams(params);
    _open = true;
    final platform = _view.platform;
    if (platform is AndroidWebViewController) {
      await platform.setAllowFileAccess(false);
      await platform.setAllowContentAccess(false);
    }
    if (platform is WindowsPlatformWebViewController) unawaited(platform.controller.setVisibility(false).catchError((_) {}));
    await _view.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _view.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (request) => request.url == 'about:blank' ? NavigationDecision.navigate : NavigationDecision.prevent,
    ));
    await _view.addJavaScriptChannel('DidsaSlicer', onMessageReceived: (message) {
      if (!_closed) onMessage(message.message);
    });
    await _view.loadHtmlString(html);
  }

  @override
  Future<void> run(String script) => _view.runJavaScript(script);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_open) return;
    final platform = _view.platform;
    if (platform is WindowsPlatformWebViewController) {
      await platform.controller.dispose();
    } else {
      // These are let go of when nothing refers to them any more, which can be much later. An empty page has nothing left running in it.
      await _view.loadHtmlString('');
    }
  }
}
