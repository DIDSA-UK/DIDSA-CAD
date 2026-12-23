// The page the offline engine runs in, in a headless Chromium instead of the system's web view.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/slicer/offline/engine_page.dart';

class Chromium {
  Chromium._(this._node);

  final Process _node;
  final Map<int, _Page> _pages = {};
  final Completer<void> _ready = Completer();
  int _last = 0;

  /// Every address a page asked for that is not one of its own pieces.
  final List<String> went = [];

  static Future<Chromium> start() async {
    final it = Chromium._(await Process.start('node', ['test/live/offline_page.mjs']));
    it._node.stderr.transform(utf8.decoder).listen(stderr.write);
    it._node.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(it._heard);
    await it._ready.future.timeout(const Duration(seconds: 30));
    return it;
  }

  Future<void> stop() async {
    await _node.stdin.close();
    await _node.exitCode.timeout(const Duration(seconds: 10), onTimeout: () => _node.kill() ? 0 : 0);
  }

  /// When every page that was opened has been closed.
  Future<void> allClosed() => Future.wait([for (final page in _pages.values) page.closed.future]);

  EnginePage page() => _Page(this, ++_last);

  void _heard(String line) {
    switch (jsonDecode(line)) {
      case {'ready': true}:
        _ready.complete();
      case {'id': final int id, 'said': final String text}:
        _pages[id]?.onMessage?.call(text);
      case {'went': final String address}:
        went.add(address);
      case {'id': final int id, 'done': final String? error}:
        final answer = _pages[id]!.answers.removeAt(0);
        error == null ? answer.complete() : answer.completeError(StateError(error));
    }
  }
}

class _Page implements EnginePage {
  _Page(this.browser, this.id) {
    browser._pages[id] = this;
  }

  final Chromium browser;
  final int id;
  void Function(String message)? onMessage;
  final List<Completer<void>> answers = [];
  final Completer<void> closed = Completer();

  Future<void> _ask(Map<String, Object> what) {
    final answer = Completer<void>();
    answers.add(answer);
    browser._node.stdin.writeln(jsonEncode({'id': id, ...what}));
    return answer.future;
  }

  @override
  Future<void> open(String html, void Function(String message) onMessage) {
    this.onMessage = onMessage;
    return _ask({'open': html});
  }

  @override
  Future<void> run(String script) => _ask({'run': script});

  @override
  Future<void> close() {
    onMessage = null;
    return _ask({'close': true}).whenComplete(closed.complete);
  }
}
