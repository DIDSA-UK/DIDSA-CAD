/// Where the offline engine runs: a page of a hidden web view. Behind an interface, so tests can use a browser of their own.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_win_floating/webview_win_floating.dart';

abstract interface class EnginePage {
  /// Shows [html], which sends its messages to `DidsaSlicer`. May fail, or never say anything, where there is no web view.
  Future<void> open(String html, void Function(String message) onMessage);

  Future<void> run(String script);

  /// Ends whatever still runs in it. The page is not used again.
  Future<void> close();
}

/// The web view of the system this runs on.
EnginePage systemWebView() => Platform.isLinux ? GtkWebView() : HiddenWebView();

/// The system's own web view, never shown. It loads nothing but the text it is given: the page itself forbids all network, and every
/// attempt to go anywhere else is refused here. **Neither is enough:** WebView2 sends the request for a page before it asks, and a web view
/// opens connections ahead of time. So the whole browser behind it has no way out either: `windows/runner/main.cpp`, `OfflineEngineSeal.kt`,
/// and `linux/runner/offline_engine_view.cc` for the other one. iOS has no such lock (iOS 17 could have one).
class HiddenWebView implements EnginePage {
  late final WebViewController _view;
  bool _open = false;
  bool _closed = false;

  @override
  Future<void> open(String html, void Function(String message) onMessage) async {
    // Beside an app in "Program Files", where WebView2 would put its files by itself, nothing may be written.
    final params = Platform.isWindows
        ? WindowsWebViewControllerCreationParams(userDataFolder: '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}offline_slicer')
        : const PlatformWebViewControllerCreationParams();
    // Fails where it cannot be done, and then there is no offline slicer.
    if (Platform.isAndroid) await const MethodChannel('didsa/offline_engine').invokeMethod<void>('seal');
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
      // These are let go of when nothing refers to them any more, which can be much later. So the engine is ended by name, and then its page.
      // Not waited for: a page that never came up may not answer.
      unawaited(_view.runJavaScript('didsa.stop()').catchError((_) {}));
      await _view.loadHtmlString('<!doctype html><title>closed</title>');
    }
  }
}

/// Linux: a view of our own (`linux/runner/offline_engine_view.cc`). The package that serves Windows takes Flutter's own view out of its
/// window on Linux to put itself beside it, and the app then stops for good.
class GtkWebView implements EnginePage {
  static const MethodChannel _channel = MethodChannel('didsa/offline_engine');
  static final Map<int, void Function(String message)> _listening = {};
  static int _last = 0;

  final int _id = ++_last;

  static Future<void> _heard(MethodCall call) async {
    final said = call.arguments as Map;
    final listener = _listening[said['id']];
    if (listener == null) return;
    // Its process is gone: most likely it needed more memory than it may have.
    listener(call.method == 'message' ? said['text'] as String : '{"error":"gone"}');
  }

  @override
  Future<void> open(String html, void Function(String message) onMessage) async {
    _channel.setMethodCallHandler(_heard);
    _listening[_id] = onMessage;
    await _channel.invokeMethod<void>('open', {'id': _id, 'html': html});
  }

  @override
  Future<void> run(String script) => _channel.invokeMethod<void>('run', {'id': _id, 'script': script});

  @override
  Future<void> close() async {
    if (_listening.remove(_id) != null) await _channel.invokeMethod<void>('close', {'id': _id});
  }
}
