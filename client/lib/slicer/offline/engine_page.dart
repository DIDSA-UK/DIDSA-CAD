/// Where the offline engine runs: a page of a hidden web view. Behind an interface, so tests can use a browser of their own.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

abstract interface class EnginePage {
  /// Shows [html], which sends its messages to `DidsaSlicer`. May fail, or never say anything, where there is no web view.
  Future<void> open(String html, void Function(String message) onMessage);

  Future<void> run(String script);

  /// Ends whatever still runs in it. The page is not used again.
  Future<void> close();
}

/// The web view of the system this runs on, never shown. It loads nothing but the text it is given: the page itself forbids all network, and
/// every attempt to go anywhere else is refused. **That is not enough:** a web view also opens connections ahead of time, and one package's
/// refusal did not keep a request from going out. So the whole browser behind it has no way out either.
EnginePage systemWebView() => Platform.isLinux || Platform.isWindows ? RunnerWebView() : HiddenWebView();

const MethodChannel _channel = MethodChannel('didsa/offline_engine');

/// Who hears what the system says of each page, by the page's number.
final Map<int, void Function(String message)> _listening = {};
int _last = 0;

Future<void> _heard(MethodCall call) async {
  final said = call.arguments as Map;
  _listening[said['id']]?.call(call.method == 'message' ? said['text'] as String : kPageGone);
}

/// Its process is gone: most likely it needed more memory than it may have. Said by the system, in the page's place.
const String kPageGone = '{"error":"gone"}';

/// Android, where `OfflineEngineSeal.kt` closes the network, and iOS, which has no such lock here (iOS 17 could have one).
class HiddenWebView implements EnginePage {
  final int _id = ++_last;
  late final WebViewController _view;
  @visibleForTesting
  WebViewController get view => _view;
  bool _open = false;
  bool _closed = false;

  @override
  Future<void> open(String html, void Function(String message) onMessage) async {
    // Fails where it cannot be done, and then there is no offline slicer.
    if (Platform.isAndroid) await _channel.invokeMethod<void>('seal');
    if (_closed) return;
    _view = WebViewController();
    _open = true;
    final platform = _view.platform;
    if (platform is AndroidWebViewController) {
      await platform.setAllowFileAccess(false);
      await platform.setAllowContentAccess(false);
    }
    await _view.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _view.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (request) => request.url == 'about:blank' ? NavigationDecision.navigate : NavigationDecision.prevent,
      // An iPhone's way to say what Android says to `guard`.
      onWebResourceError: (error) {
        if (error.errorType == WebResourceErrorType.webContentProcessTerminated && !_closed) onMessage(kPageGone);
      },
    ));
    // Each of these takes a moment, in which it may be closed: nothing would ever let go of it, or end its engine, after that.
    if (_closed) return;
    if (platform is AndroidWebViewController) {
      _channel.setMethodCallHandler(_heard);
      _listening[_id] = onMessage;
      await _channel.invokeMethod<void>('guard', {'id': _id, 'view': platform.webViewIdentifier});
    }
    await _view.addJavaScriptChannel('DidsaSlicer', onMessageReceived: (message) {
      if (!_closed) onMessage(message.message);
    });
    if (_closed) return;
    await _view.loadHtmlString(html);
  }

  @override
  Future<void> run(String script) => _view.runJavaScript(script);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _listening.remove(_id);
    if (!_open) return;
    // These are let go of when nothing refers to them any more, which can be much later. So the engine is ended by name, and then its page.
    // Not waited for: a page that never came up may not answer.
    unawaited(_view.runJavaScript('didsa.stop()').catchError((_) {}));
    await _view.loadHtmlString('<!doctype html><title>closed</title>');
  }
}

/// Windows and Linux: views of our own, in `windows/runner/offline_engine_view.cpp` and `linux/runner/offline_engine_view.cc`. The one package
/// for both gives no way to close the network on Windows, and on Linux it takes Flutter's own view out of its window, which stops the app.
class RunnerWebView implements EnginePage {
  final int _id = ++_last;

  @override
  Future<void> open(String html, void Function(String message) onMessage) async {
    _channel.setMethodCallHandler(_heard);
    _listening[_id] = onMessage;
    // Beside an app in "Program Files", where WebView2 would put its files by itself, nothing may be written.
    final folder = Platform.isWindows ? '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}offline_slicer' : null;
    if (!_listening.containsKey(_id)) return;
    await _channel.invokeMethod<void>('open', {'id': _id, 'html': html, if (folder != null) 'folder': folder});
  }

  @override
  Future<void> run(String script) => _channel.invokeMethod<void>('run', {'id': _id, 'script': script});

  @override
  Future<void> close() async {
    if (_listening.remove(_id) != null) await _channel.invokeMethod<void>('close', {'id': _id});
  }
}
