import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../errors.dart';
import '../platform/device_label.dart';
import '../result.dart';

/// A session as the client endpoints return it: no scores, nothing internal.
class ClientSession {
  const ClientSession({
    required this.id,
    required this.status,
    required this.challenge,
    required this.referenceReady,
    this.documentReady = false,
    this.checks = const {FaceCheck.liveness, FaceCheck.faceMatch},
    this.failureCode,
    this.failureFrame,
    this.recordVideo = false,
    this.expiresIn,
    this.expiresAt,
  });

  factory ClientSession.fromJson(Map<String, Object?> json) => ClientSession(
    id: json['id']! as String,
    status: FaceSessionStatus.parse(json['status']! as String),
    challenge: (json['challenge'] as List<Object?>?)?.cast<String>() ?? const [],
    checks: _parseChecks(json),
    referenceReady: json['reference_ready'] as bool? ?? false,
    documentReady: json['document_ready'] as bool? ?? false,
    failureCode: FaceFailureCode.parse(json['failure_code'] as String?),
    failureFrame: json['failure_frame'] as int?,
    recordVideo: json['record_video'] as bool? ?? false,
    expiresIn: (json['expires_in'] as num?)?.toInt(),
    expiresAt: DateTime.tryParse(json['expires_at'] as String? ?? ''),
  );

  /// Seconds left, by the server's clock (missing from older servers).
  final int? expiresIn;
  final DateTime? expiresAt;

  final String id;
  final FaceSessionStatus status;
  final List<String> challenge;

  /// What the session verifies; decides what is captured.
  final Set<FaceCheck> checks;
  final bool referenceReady;

  /// The ID document has been read (sessions that check [FaceCheck.document]).
  final bool documentReady;

  /// Record a short clip of the liveness step and send it with the frames (the project
  /// keeps media for review). Never affects the result.
  final bool recordVideo;

  bool get checksDocument => checks.contains(FaceCheck.document);
  bool get checksLiveness => checks.contains(FaceCheck.liveness);
  bool get checksFaceMatch => checks.contains(FaceCheck.faceMatch);

  /// Servers that predate checks always matched faces, with liveness iff a challenge.
  static Set<FaceCheck> _parseChecks(Map<String, Object?> json) {
    final raw = (json['checks'] as List<Object?>?)?.cast<String>();
    if (raw != null && raw.isNotEmpty) return raw.map(FaceCheck.parse).whereType<FaceCheck>().toSet();
    final challenge = json['challenge'] as List<Object?>?;
    return challenge != null && challenge.isNotEmpty ? const {FaceCheck.liveness, FaceCheck.faceMatch} : const {FaceCheck.faceMatch};
  }

  final FaceFailureCode? failureCode;
  final int? failureFrame;

  FaceVerificationResult toResult() => FaceVerificationResult(
    sessionId: id,
    status: status,
    checks: checks,
    failureCode: status == FaceSessionStatus.verificationPassed ? null : (failureCode ?? (status == FaceSessionStatus.expired ? FaceFailureCode.expired : null)),
    failureFrame: failureFrame,
  );
}

// 'fpct_' tokens were issued before the rename to 'vpct_'; the server still accepts them.
const clientTokenPrefixes = ['vpct_', 'fpct_'];

bool isClientToken(String token) => clientTokenPrefixes.any(token.startsWith);

/// Keep in step with pubspec.yaml. Sent with each verify so the server can record which SDK
/// (and platform) completed the session.
const sdkVersion = '0.5.0';

String clientLabel() {
  final os = Platform.isIOS ? 'ios' : Platform.isAndroid ? 'android' : null;
  return 'flutter/$sdkVersion${os == null ? '' : '; $os'}';
}

/// Talks only to the client-token endpoints. Never sees or sends an API key.
class ClientApi {
  ClientApi(Uri apiUrl, this._token, {http.Client? client, this.timeout = const Duration(seconds: 60)})
    : _base = apiUrl.replace(path: '${apiUrl.path.replaceAll(RegExp(r'/+$'), '')}/api/v1/client/session'),
      _client = client ?? http.Client() {
    if (!isClientToken(_token)) {
      throw const FaceVerificationException(FaceVerificationErrorCode.configurationError, 'clientToken must be a session client token (vpct_...)');
    }
  }

  final Uri _base;
  final String _token;
  final http.Client _client;
  final Duration timeout;

  Future<ClientSession> getSession() => _send(http.Request('GET', _base));

  /// Submits photos in order: facing the camera, then one per challenge action
  /// (field "frames"), or a single "probe" for sessions that don't check liveness.
  /// [video] is the optional liveness clip (MP4/MOV), kept for review.
  Future<ClientSession> verify(List<Uint8List> photos, {required bool liveness, Uint8List? video}) {
    final request = http.MultipartRequest('POST', _base.replace(path: '${_base.path}/verify'));
    final field = liveness ? 'frames' : 'probe';
    for (final (i, photo) in photos.indexed) {
      request.files.add(http.MultipartFile.fromBytes(field, photo, filename: '$field-$i.jpg'));
    }
    if (video != null) request.files.add(http.MultipartFile.fromBytes('video', video, filename: 'liveness.mp4'));
    request.fields['client'] = clientLabel();
    return _send(request);
  }

  /// Uploads photos of the ID document: the [front] (a passport's photo page) and, for ID
  /// cards, the [back]. An unusable photo is refused with [documentProblemCode] (retake it);
  /// what was read stays on the server.
  Future<ClientSession> uploadDocument(Uint8List front, {Uint8List? back}) {
    final request = http.MultipartRequest('POST', _base.replace(path: '${_base.path}/document'))
      ..files.add(http.MultipartFile.fromBytes('front', front, filename: 'front.jpg'));
    if (back != null) request.files.add(http.MultipartFile.fromBytes('back', back, filename: 'back.jpg'));
    request.fields['client'] = clientLabel();
    return _send(request);
  }

  final Set<Future<void>> _reports = {};
  bool _closed = false;

  /// Tells veraPass what the person ran into ([code], e.g. `step_timeout`), so a session that
  /// ends with nothing submitted shows why in its request log. Short labels only, never
  /// messages, except [debug]: full error details, sent only when the app turns on
  /// `FaceVerificationOptions.debugReports`. Runs in the background, never throws and never
  /// delays the flow.
  void reportEvent(String code, {String? phase, int? step, String? pose, bool? retryable, String? cause, Map<String, Object?>? debug}) {
    if (_closed) return;
    final request = http.Request('POST', _base.replace(path: '${_base.path}/events'))
      ..headers['X-Client-Token'] = _token
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode({
        'code': code,
        'phase': ?phase,
        'step': ?step,
        'pose': ?pose,
        'retryable': ?retryable,
        'cause': ?cause,
        'client': clientLabel(),
        'device': ?deviceLabel(),
        'debug': ?debug,
      });
    late final Future<void> sent;
    sent = _client
        .send(request)
        .timeout(const Duration(seconds: 10))
        .then((response) => response.stream.drain<void>())
        .then<void>((_) {}, onError: (Object _) {}) // diagnostics only: a failed report is dropped
        .whenComplete(() => _reports.remove(sent));
    _reports.add(sent);
  }

  Future<ClientSession> _send(http.BaseRequest request) async {
    request.headers['X-Client-Token'] = _token;
    http.Response response;
    try {
      response = await http.Response.fromStream(await _client.send(request).timeout(timeout));
    } on TimeoutException catch (e) {
      throw FaceVerificationException(FaceVerificationErrorCode.networkError, 'The API did not answer in time', e);
    } on SocketException catch (e) {
      throw FaceVerificationException(FaceVerificationErrorCode.networkError, 'Could not reach the API', e);
    } on http.ClientException catch (e) {
      throw FaceVerificationException(FaceVerificationErrorCode.networkError, 'Could not reach the API', e);
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return ClientSession.fromJson(jsonDecode(response.body) as Map<String, Object?>);
    }
    var detail = '';
    try {
      final body = jsonDecode(response.body);
      if (body is Map && body['detail'] is String) detail = body['detail'] as String;
    } on FormatException {
      // not JSON
    }
    throw httpError(response.statusCode, detail);
  }

  /// Releases the connection, once any error reports still being sent have gone.
  void close() {
    if (_closed) return;
    _closed = true;
    if (_reports.isEmpty) {
      _client.close();
    } else {
      unawaited(Future.wait(List.of(_reports)).whenComplete(_client.close));
    }
  }
}

/// Why the server refused a document photo (`blurry`, `glare`, `too_small`, `unreadable`,
/// `no_portrait`): it answers 422 `document:<code>`, and the photo should be retaken. Null
/// for any other failure.
String? documentProblemCode(FaceVerificationException e) {
  if (e.code != FaceVerificationErrorCode.requestRejected || !e.message.startsWith('document:')) return null;
  final code = e.message.substring('document:'.length).trim();
  return RegExp(r'^[a-z_]{1,40}$').hasMatch(code) ? code : null;
}

FaceVerificationException httpError(int status, String detail) {
  final message = detail.isEmpty ? 'HTTP $status' : detail;
  return switch (status) {
    401 => FaceVerificationException(FaceVerificationErrorCode.invalidToken, message),
    409 => FaceVerificationException(FaceVerificationErrorCode.sessionUsed, message),
    410 => FaceVerificationException(FaceVerificationErrorCode.sessionExpired, message),
    422 when detail.toLowerCase().contains('reference') => FaceVerificationException(FaceVerificationErrorCode.referenceMissing, message),
    >= 500 => FaceVerificationException(FaceVerificationErrorCode.serviceUnavailable, message),
    _ => FaceVerificationException(FaceVerificationErrorCode.requestRejected, message),
  };
}
