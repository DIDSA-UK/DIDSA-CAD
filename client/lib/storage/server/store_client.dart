/// The project store's HTTP API (`project-store/README.md`, `docs/shared-storage-scope.md` section 5), one method per endpoint, with
/// every status the store gives turned into a typed error so no caller has to read a status code:
///
/// * 401 [StoreAuthError], 412 [StorePreconditionFailed] (a single write whose version is out of date; `current` says what is),
///   409 on a commit [StoreCommitConflict] (every clash, nothing written), 413 [StoreTooLarge], 400 / 422 [StoreBadRequest]
///   (the store's own message), 428 [StorePreconditionRequired] (a client bug: this client always sends a precondition), 404
///   [StoreNotFound], any other status [StoreError];
/// * a connection that fails or times out is [StoreUnreachable]: the caller queues the save, never loses it.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException, HandshakeException;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Where the store is and who is calling it. Read from the server settings each time (`ApiConfig`), never kept in a root.
class StoreSettings {
  const StoreSettings({required this.url, required this.apiKey, required this.deviceName, String? name}) : _name = name;

  /// Where the store is reached.
  final String url;

  final String? _name;

  /// What the app calls the store: the address it was first known by (`ApiConfig.storeName`), which projects are filed under.
  String get name => _name ?? url;

  final String apiKey;

  /// Sent as `X-Device-Name`. Shown to other devices as "who changed it"; the store trusts it for nothing else.
  final String deviceName;

  bool get isConfigured => url.isNotEmpty && apiKey.isNotEmpty;
}

class StoreError implements Exception {
  StoreError(this.status, this.code, this.detail, {this.body = const {}});

  final int status;

  /// The store's `error` field ("precondition_failed", "too_large", ...), or '' when the answer was not the store's JSON.
  final String code;
  final String detail;
  final Map<String, dynamic> body;

  @override
  String toString() => 'StoreError($status${code.isEmpty ? '' : ' $code'}): $detail';
}

class StoreAuthError extends StoreError {
  StoreAuthError(String detail) : super(401, 'unauthorized', detail);
}

class StoreNotFound extends StoreError {
  StoreNotFound(String detail, {String code = 'not_found'}) : super(404, code, detail);
}

class StoreBadRequest extends StoreError {
  StoreBadRequest(super.status, super.code, super.detail, {super.body});
}

class StoreTooLarge extends StoreError {
  StoreTooLarge(String detail, {super.body}) : super(413, 'too_large', detail);

  /// The store's own JSON answered (its size limit); false for a 413 from something in front of it (a tunnel's HTML page).
  bool get fromStore => body['error'] != null;
}

class StorePreconditionRequired extends StoreError {
  StorePreconditionRequired(String detail) : super(428, 'precondition_required', detail);
}

/// 412: a single write's `If-Match` / `If-None-Match` did not hold. [current] is the store's description of what is current: the
/// live file (`version`, `sha256`, `modified_by`, `modified_at`), or `{deleted: true, version, moved_to?}`, or null (no such file).
class StorePreconditionFailed extends StoreError {
  StorePreconditionFailed(String detail, this.current, Map<String, dynamic> body) : super(412, 'precondition_failed', detail, body: body);

  final Map<String, dynamic>? current;
}

/// 409 on a commit: [conflicts] has every clash (`path`, `op`, `base_version`, `reason`, `current_version`, `current`).
class StoreCommitConflict extends StoreError {
  StoreCommitConflict(String detail, this.conflicts, Map<String, dynamic> body) : super(409, 'conflict', detail, body: body);

  final List<Map<String, dynamic>> conflicts;
}

/// Another store than the one the project is filed for answers at the address in use (`RemoteStorageService`): nothing is sent to it, and
/// nothing it said is kept.
class StoreIsAnother extends StoreError {
  StoreIsAnother(String detail) : super(0, 'another_store', detail);
}

/// The store could not be reached (no network, refused, timed out, TLS), or something in front of it answered instead of it. Not a store
/// answer.
class StoreUnreachable implements Exception {
  StoreUnreachable(this.cause);

  final Object cause;

  @override
  String toString() => 'StoreUnreachable: $cause';
}

class StoreFile {
  const StoreFile({
    required this.path,
    required this.version,
    required this.sha256,
    required this.size,
    this.modifiedAt,
    this.modifiedBy = '',
    this.partId,
  });

  factory StoreFile.fromJson(Map<String, dynamic> json) => StoreFile(
        path: json['path'] as String,
        version: json['version'] as int,
        sha256: (json['sha256'] as String?) ?? '',
        size: (json['size'] as int?) ?? 0,
        modifiedAt: DateTime.tryParse((json['modified_at'] as String?) ?? ''),
        modifiedBy: (json['modified_by'] as String?) ?? '',
        partId: json['part_id'] as String?,
      );

  final String path;
  final int version;
  final String sha256;
  final int size;
  final DateTime? modifiedAt;
  final String modifiedBy;
  final String? partId;

  Map<String, dynamic> toJson() => {
        'path': path,
        'version': version,
        'sha256': sha256,
        'size': size,
        'modified_at': modifiedAt?.toUtc().toIso8601String(),
        'modified_by': modifiedBy,
        'part_id': partId,
      };
}

class StoreProject {
  const StoreProject({required this.name, required this.fileCount, required this.totalSize, this.lastChange, this.lastDevice});

  factory StoreProject.fromJson(Map<String, dynamic> json) => StoreProject(
        name: json['name'] as String,
        fileCount: (json['file_count'] as int?) ?? 0,
        totalSize: (json['total_size'] as int?) ?? 0,
        lastChange: DateTime.tryParse((json['last_change'] as String?) ?? ''),
        lastDevice: json['last_device'] as String?,
      );

  final String name;
  final int fileCount;
  final int totalSize;
  final DateTime? lastChange;
  final String? lastDevice;
}

class StoreTree {
  const StoreTree({required this.files, required this.cursor});

  final List<StoreFile> files;
  final String cursor;
}

class StoreFetched {
  const StoreFetched({required this.bytes, required this.version, required this.sha256});

  final Uint8List bytes;
  final int version;
  final String sha256;
}

class StoreChange {
  const StoreChange({required this.path, required this.op, required this.version, required this.device, this.at, this.movedTo, this.movedFrom});

  final String path;

  /// `put`, `delete` or `move` (a move is a `delete` with [movedTo] and a `put` with [movedFrom] in the feed).
  final String op;
  final int version;
  final String device;
  final DateTime? at;
  final String? movedTo;
  final String? movedFrom;
}

class StoreChanges {
  const StoreChanges({required this.changes, required this.cursor, required this.more});

  final List<StoreChange> changes;
  final String cursor;
  final bool more;
}

/// A chunked upload as the store describes it (S4): how much it has, in order.
class StoreUploadSession {
  const StoreUploadSession({required this.id, required this.size, required this.received, required this.complete, required this.chunkSize});

  factory StoreUploadSession.fromJson(Map<String, dynamic> json) => StoreUploadSession(
        id: json['upload_id'] as String,
        size: (json['size'] as num?)?.toInt() ?? 0,
        received: (json['received'] as num?)?.toInt() ?? 0,
        complete: json['complete'] == true,
        chunkSize: (json['chunk_size'] as num?)?.toInt() ?? 0,
      );

  final String id;
  final int size;
  final int received;
  final bool complete;

  /// What the store advises per chunk (0: not said).
  final int chunkSize;
}

/// One change of a commit: a `put` (with the id of an upload) or a `delete` / `move`; [baseVersion] null means "create".
class StoreCommitChange {
  const StoreCommitChange.put({required this.path, required this.uploadId, this.baseVersion})
      : op = 'put',
        to = null;
  const StoreCommitChange.delete({required this.path, required int this.baseVersion})
      : op = 'delete',
        uploadId = null,
        to = null;
  const StoreCommitChange.move({required this.path, required String this.to, required int this.baseVersion})
      : op = 'move',
        uploadId = null;

  final String op;
  final String path;
  final String? to;
  final int? baseVersion;
  final String? uploadId;

  Map<String, dynamic> toJson() => {
        'op': op,
        'path': path,
        if (to != null) 'to': to,
        'base_version': baseVersion,
        if (uploadId != null) 'upload_id': uploadId,
      };
}

class StoreCommitResult {
  const StoreCommitResult({required this.files, required this.cursor});

  /// The new version of each written file (`path`, `version`, `sha256`, `size`, `op`, ...), as the store returned them.
  final List<Map<String, dynamic>> files;
  final String cursor;
}

/// What a store's `/health` says.
class StoreHealth {
  const StoreHealth({this.features = const [], this.identity});

  final List<String> features;

  /// Null for a store too old to say which one it is.
  final StoreIdentity? identity;
}

/// Which store answered. **The same [instance] at two addresses proves they reach the same running store;** the same [id] alone does
/// not, because a copied data folder has it too.
class StoreIdentity {
  const StoreIdentity({required this.id, required this.instance});

  static final RegExp _value = RegExp(r'^[A-Za-z0-9_-]{8,128}$');

  static StoreIdentity? fromJson(Map<String, dynamic> json) {
    final (id, instance) = (json['store_id'], json['instance']);
    if (id is! String || instance is! String || !_value.hasMatch(id) || !_value.hasMatch(instance)) return null;
    return StoreIdentity(id: id, instance: instance);
  }

  final String id;
  final String instance;

  bool isSameStoreAs(StoreIdentity other) => id == other.id && instance == other.instance;
}

class StoreClient {
  StoreClient(this.settings, {http.Client? httpClient, this.timeout = const Duration(seconds: 30), this.uploadTimeout = const Duration(minutes: 10)})
      : _http = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  final StoreSettings settings;
  final Duration timeout;
  final Duration uploadTimeout;
  final http.Client _http;
  final bool _ownsClient;

  void close() {
    if (_ownsClient) _http.close();
  }

  String get _base => settings.url.endsWith('/') ? settings.url.substring(0, settings.url.length - 1) : settings.url;

  Map<String, String> _headers([Map<String, String>? extra]) => {
        'X-API-Key': settings.apiKey,
        if (settings.deviceName.isNotEmpty) 'X-Device-Name': asciiHeaderValue(settings.deviceName),
        ...?extra,
      };

  Uri _uri(String path, [Map<String, String>? query]) => Uri.parse('$_base$path').replace(queryParameters: query);

  static String _enc(String segment) => Uri.encodeComponent(segment);

  /// `/projects/<project>/files/<a>/<b>`: each segment percent-encoded, the slashes kept.
  static String _filePath(String project, String path) =>
      '/projects/${_enc(project)}/files/${path.split('/').map(_enc).join('/')}';

  /// A header value the HTTP stack accepts: printable ASCII only (a device name may have any characters).
  static String asciiHeaderValue(String value) {
    final cleaned = value.runes.map((r) => r >= 0x20 && r < 0x7f ? String.fromCharCode(r) : '?').join().trim();
    return cleaned.isEmpty ? 'device' : cleaned;
  }

  Future<http.Response> _send(Future<http.Response> Function() call, {Duration? limit}) async {
    try {
      return await call().timeout(limit ?? timeout);
    } on TimeoutException catch (error) {
      throw StoreUnreachable(error);
    } on SocketException catch (error) {
      throw StoreUnreachable(error);
    } on HandshakeException catch (error) {
      throw StoreUnreachable(error);
    } on http.ClientException catch (error) {
      throw StoreUnreachable(error);
    }
  }

  /// The answer's JSON. A success that is not JSON never came from the store (a sign-in page of a hotel's Wi-Fi, say): no answer.
  Map<String, dynamic> _json(http.Response response) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      // Not JSON: a proxy's own error page, say.
    }
    if (response.statusCode < 300 && response.bodyBytes.isNotEmpty) throw StoreUnreachable('an answer that is not the store\'s');
    return const {};
  }

  /// Whether something in front of the store answered in its place, because the store is stopped, starting or switched off: the server's
  /// front door (502, or 404 with a line of text), or a tunnel (Cloudflare's 520 to 530). The store never says any of these itself, and its
  /// 404 always is JSON that says what was not found.
  static bool _isNotTheStores(int status, Map<String, dynamic> body) =>
      const {502, 503, 504}.contains(status) || (status >= 520 && status <= 530) || (status == 404 && body['error'] == null && body['detail'] == null);

  /// Throws the typed error for a non-2xx answer. [commit] is true for the commit call (its 409 lists clashes).
  Never _fail(http.Response response, {bool commit = false}) {
    final body = _json(response);
    if (_isNotTheStores(response.statusCode, body)) throw StoreUnreachable('HTTP ${response.statusCode} from something in front of the store');
    final code = (body['error'] as String?) ?? '';
    var detail = (body['detail'] as String?) ?? '';
    final status = response.statusCode;
    if (detail.isEmpty) {
      detail = status == 413
          ? 'The server refused the upload as too large'
          : (response.reasonPhrase?.isNotEmpty ?? false) ? response.reasonPhrase! : 'HTTP $status';
    }
    switch (status) {
      case 401:
        throw StoreAuthError(detail.isEmpty ? 'The store refused the key' : detail);
      case 404:
        throw StoreNotFound(detail, code: code.isEmpty ? 'not_found' : code);
      case 412:
        final current = body['current'];
        throw StorePreconditionFailed(detail, current is Map<String, dynamic> ? current : null, body);
      case 413:
        throw StoreTooLarge(detail, body: body);
      case 428:
        throw StorePreconditionRequired(detail);
      case 400:
      case 422:
        throw StoreBadRequest(status, code, detail, body: body);
      case 409:
        final conflicts = body['conflicts'];
        if (commit && conflicts is List) {
          throw StoreCommitConflict(detail, [for (final c in conflicts) if (c is Map<String, dynamic>) c], body);
        }
        throw StoreError(409, code, detail, body: body);
    }
    throw StoreError(status, code, detail, body: body);
  }

  Future<StoreHealth> health() async {
    final response = await _send(() => _http.get(_uri('/health'), headers: _headers()));
    if (response.statusCode != 200) _fail(response);
    final body = _json(response);
    final features = body['api_features'];
    return StoreHealth(
      features: [if (features is List) for (final f in features) f.toString()],
      identity: StoreIdentity.fromJson(body),
    );
  }

  Future<List<StoreProject>> listProjects() async {
    final response = await _send(() => _http.get(_uri('/projects'), headers: _headers()));
    if (response.statusCode != 200) _fail(response);
    final projects = _json(response)['projects'];
    return [if (projects is List) for (final p in projects) if (p is Map<String, dynamic>) StoreProject.fromJson(p)];
  }

  Future<StoreProject> createProject(String name) async {
    final response = await _send(
      () => _http.post(_uri('/projects'), headers: _headers({'Content-Type': 'application/json'}), body: jsonEncode({'name': name})),
    );
    if (response.statusCode != 201 && response.statusCode != 200) _fail(response);
    return StoreProject.fromJson(_json(response));
  }

  Future<StoreTree> tree(String project) async {
    final response = await _send(() => _http.get(_uri('/projects/${_enc(project)}/tree'), headers: _headers()));
    if (response.statusCode != 200) _fail(response);
    final body = _json(response);
    return StoreTree(
      files: [for (final f in (body['files'] as List? ?? const [])) if (f is Map<String, dynamic>) StoreFile.fromJson(f)],
      cursor: (body['cursor'] ?? '0').toString(),
    );
  }

  Future<StoreFetched> getFile(String project, String path) async {
    final response = await _send(() => _http.get(_uri(_filePath(project, path)), headers: _headers()), limit: uploadTimeout);
    if (response.statusCode != 200) _fail(response);
    final etag = (response.headers['etag'] ?? '').replaceAll('"', '');
    return StoreFetched(
      bytes: response.bodyBytes,
      version: int.tryParse(etag) ?? 0,
      sha256: response.headers['x-sha256'] ?? '',
    );
  }

  /// One file's write. [ifMatch] replaces that version; null means create only (`If-None-Match: *`). Always one of the two:
  /// a write with neither is refused by the store (428).
  Future<StoreFile> putFile(String project, String path, Uint8List bytes, {int? ifMatch}) async {
    final response = await _send(
      () => _http.put(
        _uri(_filePath(project, path)),
        headers: _headers({
          'Content-Type': 'application/octet-stream',
          if (ifMatch == null) 'If-None-Match': '*' else 'If-Match': '"$ifMatch"',
        }),
        body: bytes,
      ),
      limit: uploadTimeout,
    );
    if (response.statusCode != 200 && response.statusCode != 201) _fail(response);
    return StoreFile.fromJson(_json(response));
  }

  /// The bytes of one file of a later commit; returns the upload id.
  Future<String> upload(String project, Uint8List bytes) async {
    final response = await _send(
      () => _http.post(_uri('/projects/${_enc(project)}/uploads'), headers: _headers({'Content-Type': 'application/octet-stream'}), body: bytes),
      limit: uploadTimeout,
    );
    if (response.statusCode != 201 && response.statusCode != 200) _fail(response);
    return _json(response)['upload_id'] as String;
  }

  // Chunked upload (S4; the store lists `uploads.chunked` in /health): a file too big for one request, which a Cloudflare tunnel refuses over 100 MB.

  /// Opens a chunked upload; the store checks the whole file against [sha256] when it is completed.
  Future<StoreUploadSession> startUploadSession(String project, int size, String sha256) async {
    final response = await _send(
      () => _http.post(
        _uri('/projects/${_enc(project)}/uploads/sessions'),
        headers: _headers({'Content-Type': 'application/json'}),
        body: jsonEncode({'size': size, 'sha256': sha256}),
      ),
    );
    if (response.statusCode != 201 && response.statusCode != 200) _fail(response);
    return StoreUploadSession.fromJson(_json(response));
  }

  /// How far the store got (`received`, in order). [StoreNotFound] (code `unknown_upload`) once it has expired.
  Future<StoreUploadSession> uploadStatus(String project, String uploadId) async {
    final response = await _send(() => _http.get(_uri('/projects/${_enc(project)}/uploads/${_enc(uploadId)}'), headers: _headers()));
    if (response.statusCode != 200) _fail(response);
    return StoreUploadSession.fromJson(_json(response));
  }

  /// Appends [chunk] at [offset], which must be what the store has received so far; otherwise [StoreError] 409 `wrong_offset` whose
  /// body says `received`.
  Future<StoreUploadSession> uploadChunk(String project, String uploadId, int offset, Uint8List chunk) async {
    final response = await _send(
      () => _http.put(
        _uri('/projects/${_enc(project)}/uploads/${_enc(uploadId)}', {'offset': '$offset'}),
        headers: _headers({'Content-Type': 'application/octet-stream'}),
        body: chunk,
      ),
      limit: uploadTimeout,
    );
    if (response.statusCode != 200) _fail(response);
    return StoreUploadSession.fromJson(_json(response));
  }

  /// Throws away an unfinished chunked upload (best effort; the store also sweeps one nobody touches for an hour).
  Future<void> cancelUpload(String project, String uploadId) async {
    try {
      await _send(() => _http.delete(_uri('/projects/${_enc(project)}/uploads/${_enc(uploadId)}'), headers: _headers()));
    } on StoreUnreachable {
      // Nothing to do: it expires.
    }
  }

  /// All bytes in: the store checks the size and the declared SHA-256 and the id can go into a commit. A mismatch is a 400
  /// (`checksum_mismatch`) and the upload is gone.
  Future<String> completeUpload(String project, String uploadId) async {
    final response = await _send(
      () => _http.post(_uri('/projects/${_enc(project)}/uploads/${_enc(uploadId)}/complete'), headers: _headers()),
      limit: uploadTimeout,
    );
    if (response.statusCode != 200) _fail(response);
    return _json(response)['upload_id'] as String;
  }

  Future<StoreCommitResult> commit(String project, List<StoreCommitChange> changes, {String? message}) async {
    final response = await _send(
      () => _http.post(
        _uri('/projects/${_enc(project)}/commit'),
        headers: _headers({'Content-Type': 'application/json'}),
        body: jsonEncode({if (message != null) 'message': message, 'changes': [for (final c in changes) c.toJson()]}),
      ),
    );
    if (response.statusCode != 200) _fail(response, commit: true);
    final body = _json(response);
    return StoreCommitResult(
      files: [for (final f in (body['files'] as List? ?? const [])) if (f is Map<String, dynamic>) f],
      cursor: (body['cursor'] ?? '').toString(),
    );
  }

  Future<StoreChanges> changes(String project, String since) async {
    final response = await _send(() => _http.get(_uri('/projects/${_enc(project)}/changes', {'since': since}), headers: _headers()));
    if (response.statusCode != 200) _fail(response);
    final body = _json(response);
    return StoreChanges(
      changes: [
        for (final c in (body['changes'] as List? ?? const []))
          if (c is Map<String, dynamic>)
            StoreChange(
              path: c['path'] as String,
              op: c['op'] as String,
              version: c['version'] as int,
              device: (c['device'] as String?) ?? '',
              at: DateTime.tryParse((c['at'] as String?) ?? ''),
              movedTo: c['moved_to'] as String?,
              movedFrom: c['moved_from'] as String?,
            ),
      ],
      cursor: (body['cursor'] ?? since).toString(),
      more: body['more'] == true,
    );
  }

  /// `GET .../parts/{part_id}`: the live files whose root Part id this is (an empty list when none; the store answers 200 for an
  /// unknown id).
  Future<List<StoreFile>> parts(String project, String partId) async {
    final response = await _send(() => _http.get(_uri('/projects/${_enc(project)}/parts/${_enc(partId)}'), headers: _headers()));
    if (response.statusCode != 200) _fail(response);
    final files = _json(response)['files'];
    return [if (files is List) for (final f in files) if (f is Map<String, dynamic>) StoreFile.fromJson(f)];
  }
}
