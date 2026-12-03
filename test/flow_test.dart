import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:verapass/verapass.dart';
import 'package:verapass/src/api/client_api.dart';
import 'package:verapass/testing.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// --- Fakes ----------------------------------------------------------------------------------

/// "follow": does what the screen says (after a human reaction time). "stuck": turns once
/// and stays turned. Others are fixed scenes.
enum Scene { follow, stuck, none, two, frozen }

class FakeCamera implements FrameSource {
  FakeCamera(this.log, {this.openError, this.openDelay = Duration.zero});
  final List<String> log;
  final Object? openError;

  /// How long opening takes, e.g. while the system permission prompt is up.
  final Duration openDelay;
  final _frames = StreamController<CameraFrame>.broadcast();
  Timer? _timer;
  bool closed = false;
  static final _frame = CameraFrame(width: 2, height: 2, format: FrameFormat.rgb888, planes: [FramePlane(Uint8List(12), bytesPerRow: 6, bytesPerPixel: 3)]);

  @override
  Future<void> open() async {
    log.add('open');
    await Future<void>.delayed(openDelay);
    if (openError != null) throw openError!;
    // A fresh frame object every 33 ms, like a 30 fps camera.
    _timer = Timer.periodic(const Duration(milliseconds: 33), (_) => _frames.add(CameraFrame(width: 2, height: 2, format: FrameFormat.rgb888, planes: _frame.planes)));
  }

  @override
  Stream<CameraFrame> get frames => _frames.stream;
  @override
  Widget buildPreview(BuildContext context) => const ColoredBox(color: Colors.black);
  @override
  bool get previewMirrored => true;
  @override
  double? get previewAspectRatio => 9 / 16;

  bool recording = false;

  @override
  Future<bool> startClip() async {
    log.add('startClip');
    return recording = true;
  }

  @override
  Future<Uint8List?> stopClip() async {
    if (!recording) return null;
    recording = false;
    log.add('stopClip');
    return Uint8List.fromList([0, 0, 0, 24, ...'ftypmp42'.codeUnits]);
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    log.add('close');
    _timer?.cancel();
    unawaited(_frames.close());
  }
}

/// A camera that also takes full-resolution photos, like the real one.
class FakeStillCamera extends FakeCamera implements StillCamera {
  FakeStillCamera(super.log);
  @override
  Future<Uint8List> takePhoto() async {
    log.add('photo');
    return Uint8List.fromList([9, 9, 9]);
  }
}

String _onScreen() => find.byType(Text).evaluate().map((e) => (e.widget as Text).data ?? '').join(' | ');

class FakeUser implements FaceDetector {
  FakeUser(this.scene);
  final Scene scene;
  String pose = 'frontal';
  String _seen = '';
  DateTime _since = DateTime(2000);

  ObservedFace _face(String p) {
    final yaw = switch (p) { 'left' => 0.4, 'right' => -0.4, _ => 0.0 };
    return ObservedFace(
      box: const NormalizedBox(0.3, 0.3, 0.4, 0.3),
      score: 0.95,
      eyeA: const NormalizedPoint(0.45, 0.4),
      eyeB: const NormalizedPoint(0.55, 0.4),
      nose: NormalizedPoint(0.5 + yaw * 0.1, 0.45),
    );
  }

  /// Takes the pose the screen asks for, ~300 ms after the instruction appears.
  void _react() {
    final text = _onScreen();
    final now = clock.now();
    if (text != _seen) {
      _seen = text;
      _since = now;
    }
    if (now.difference(_since) < const Duration(milliseconds: 300)) return;
    if (scene == Scene.stuck && pose != 'frontal') return;
    // Understands the English and Spanish instructions.
    if (RegExp(r'look (back|directly)|mira directamente|vuelve a mirar', caseSensitive: false).hasMatch(text)) pose = 'frontal';
    if (RegExp('to the left|hacia la izquierda').hasMatch(text)) pose = 'left';
    if (RegExp('to the right|hacia la derecha').hasMatch(text)) pose = 'right';
  }

  @override
  Future<List<ObservedFace>> detect(CameraFrame frame) async {
    switch (scene) {
      case Scene.none:
        return const [];
      case Scene.two:
        return [_face('frontal'), _face('frontal')];
      case Scene.frozen:
        return [_face('frontal')];
      case Scene.follow || Scene.stuck:
        _react();
        return [_face(pose)];
    }
  }

  @override
  void close() {}
}

/// A speech engine that never answers (seen on an Android emulator).
class HangingSpeaker extends FakeSpeaker {
  HangingSpeaker() : super(true);
  @override
  Future<void> say(String text, {bool instruction = false}) => Completer<void>().future;
  @override
  Future<void> stop() => Completer<void>().future;
}

class FakeSpeaker implements Speaker {
  FakeSpeaker(this.enabled);
  @override
  final bool enabled;
  final spoken = <String>[];
  int stops = 0;

  @override
  Future<void> say(String text, {bool instruction = false}) async {
    if (!enabled) return;
    spoken.add(text);
    await Future<void>.delayed(Duration(milliseconds: text.length * 40)); // speaking takes time
  }

  @override
  Future<void> stop() async => stops++;
}

/// The client-token endpoints, in memory.
class FakeServer {
  FakeServer({this.challenge = const ['turn_left', 'turn_right'], this.referenceReady = true, this.checks});
  final List<String> challenge;
  final List<String>? checks; // null: an older server that doesn't report checks
  final bool referenceReady;
  String status = 'created';
  String verifyStatus = 'verification_passed';
  String? failureCode;
  int? verifyError;
  final posts = <(String token, List<String> fields)>[];
  bool recordVideo = false;
  int? expiresIn; // seconds left; null: an older server that only sends expires_at
  String? reportedClient; // what the SDK reported about itself
  final tokensSeen = <String>[];
  final reports = <Map<String, Object?>>[]; // error reports (POST .../events)
  bool documentReady = false;
  final documentErrors = <String>[]; // the next document uploads answer 422 document:<code>, in order
  String? documentStatus; // the session's status after the document (e.g. a document-only session)
  String? documentFailure;

  /// The reports without their `debug` details, to compare the labels exactly.
  List<Map<String, Object?>> get labels => [for (final r in reports) Map.of(r)..remove('debug')];

  Map<String, Object?> _session() => {
    'id': 'session-1',
    'status': status,
    'checks': ?checks,
    'challenge': challenge.isEmpty ? null : challenge,
    'expires_at': null,
    'expires_in': ?expiresIn,
    'completed_at': null,
    'reference_ready': referenceReady || documentReady,
    'document_ready': documentReady,
    'failure_code': failureCode,
    'failure_frame': null,
    'record_video': recordVideo,
  };

  http.Client client() => MockClient((request) async {
    final token = request.headers['X-Client-Token'] ?? '';
    tokensSeen.add(token);
    if (!token.startsWith('vpct_')) return http.Response('{"detail":"Invalid or missing client token"}', 401);
    if (request.url.path.endsWith('/events')) {
      reports.add(jsonDecode(request.body) as Map<String, Object?>);
      return http.Response('', 204);
    }
    if (request.method == 'POST') {
      final body = utf8.decode(request.bodyBytes, allowMalformed: true);
      final fields = RegExp(r'name="(\w+)"').allMatches(body).map((m) => m.group(1)!).where((f) => f != 'client').toList();
      reportedClient = RegExp(r'name="client"\r\n\r\n([^\r]*)').firstMatch(body)?.group(1);
      posts.add((token, fields));
      if (request.url.path.endsWith('/document')) {
        if (documentErrors.isNotEmpty) return http.Response('{"detail":"document:${documentErrors.removeAt(0)}"}', 422);
        documentReady = true;
        if (documentStatus != null) {
          status = documentStatus!;
          failureCode = documentFailure;
        }
        return http.Response(jsonEncode(_session()), 200);
      }
      if (verifyError != null) return http.Response('{"detail":"boom"}', verifyError!);
      status = verifyStatus;
    }
    return http.Response(jsonEncode(_session()), 200);
  });
}

class Harness {
  Harness({this.scene = Scene.follow, Object? cameraError, bool hangingSpeech = false, Duration cameraOpenDelay = Duration.zero, FakeServer? server, Future<FaceDetector?> Function()? detector, bool stills = false})
    : server = server ?? FakeServer() {
    user = FakeUser(scene);
    faceVerificationDependencies = FlowDependencies(
      frameSource: (cameraOptions) {
        lenses.add(cameraOptions.lens);
        final camera = stills && cameraOptions.resolution == FaceCameraResolution.max
            ? FakeStillCamera(cameraLog)
            : FakeCamera(cameraLog, openError: cameraError, openDelay: cameraOpenDelay);
        cameras.add(camera);
        return camera;
      },
      detector: detector ?? () async => user,
      speaker: (enabled, _) => speaker = hangingSpeech ? HangingSpeaker() : FakeSpeaker(enabled),
      encodeJpeg: (frame) async => Uint8List.fromList([1, 2, 3]),
      api: (url, token) => ClientApi(url, token, client: this.server.client()),
      prepareDocumentPhoto: (photo, {required outlineAspect, previewAspect}) async {
        prepared.add((photo: photo, outlineAspect: outlineAspect, previewAspect: previewAspect));
        return (jpeg: Uint8List.fromList([4, 5, 6]), problem: stillProblem);
      },
    );
  }

  final Scene scene;
  final FakeServer server;
  late final FakeUser user;
  late FakeSpeaker speaker;
  final cameraLog = <String>[];
  final lenses = <FaceCameraLens>[]; // which camera each open asked for
  final prepared = <({Uint8List photo, double outlineAspect, double? previewAspect})>[]; // full-resolution photos prepared
  String? stillProblem; // what the quick look at a prepared photo finds
  final cameras = <FakeCamera>[];
  final results = <FaceVerificationResult>[];
  final errors = <FaceVerificationException>[];
  FaceVerificationOutcome? outcome;

  Widget view({String? token = 'vpct_token1', Future<String> Function()? provider, FaceVerificationOptions options = const FaceVerificationOptions()}) => MaterialApp(
    home: FaceVerificationView(
      apiUrl: Uri.parse('https://api.test'),
      clientToken: provider == null ? token : null,
      clientTokenProvider: provider,
      options: options,
      onResult: results.add,
      onError: errors.add,
      onClose: (o) => outcome = o,
    ),
  );
}

/// Shows the view and taps Start on the intro screen.
Future<void> open(WidgetTester tester, Widget view) async {
  await tester.pumpWidget(view);
  await tester.pump();
  await tester.tap(find.byType(FilledButton)); // Start, in any language
  await tester.pump();
}

/// Removes the view mid-flow and lets its last timers run out.
Future<void> unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 2));
}

Future<void> advance(WidgetTester tester, Duration total) async {
  const step = Duration(milliseconds: 50);
  for (var t = Duration.zero; t < total; t += step) {
    await tester.pump(step);
  }
}

// --- Tests ----------------------------------------------------------------------------------

void main() {
  tearDown(() => faceVerificationDependencies = null);

  group('ID document', () {
    const documentChecks = ['document', 'liveness', 'face_match'];
    FakeServer documentServer({List<String> checks = documentChecks}) =>
        FakeServer(checks: checks, referenceReady: false, challenge: checks.contains('liveness') ? const ['turn_left', 'turn_right'] : const []);

    Future<void> tap(WidgetTester tester, String text) async {
      await tester.tap(find.text(text));
      await advance(tester, const Duration(milliseconds: 300));
    }

    /// Shutter, then "Use this photo".
    Future<void> photograph(WidgetTester tester) async {
      await tap(tester, 'Take photo');
      await tap(tester, 'Use this photo');
    }

    testWidgets('passport: choose it, photograph the photo page with the back camera, then the face', (tester) async {
      final h = Harness(server: documentServer());
      await open(tester, h.view());
      await advance(tester, const Duration(milliseconds: 300));

      expect(find.text('Which document will you use?'), findsOneWidget);
      await tap(tester, 'Passport');
      expect(find.text('Photo page of your passport'), findsOneWidget);
      await tap(tester, 'Take photo');
      expect(find.text('Is all the text sharp and readable, with no glare?'), findsOneWidget);
      await tap(tester, 'Use this photo');
      await advance(tester, const Duration(seconds: 15));

      expect(find.text('Verification complete'), findsOneWidget);
      expect(h.server.posts.map((p) => p.$2), [
        ['front'],
        ['frames', 'frames', 'frames'],
      ]);
      // the face camera opened while the session loaded, the back camera for the document, then the face
      expect(h.lenses, [FaceCameraLens.front, FaceCameraLens.back, FaceCameraLens.front]);
      expect(h.cameras.every((c) => c.closed), isTrue);
      expect(h.results.single.checks, {FaceCheck.document, FaceCheck.liveness, FaceCheck.faceMatch});
    });

    testWidgets('ID card only: no choice, front then back, sent together', (tester) async {
      final h = Harness(server: documentServer());
      await open(tester, h.view(options: const FaceVerificationOptions(documentKinds: {FaceDocumentKind.idCard})));
      await advance(tester, const Duration(milliseconds: 300));

      expect(find.text('Which document will you use?'), findsNothing);
      expect(find.text('Front of your ID'), findsOneWidget);
      await photograph(tester);
      expect(find.text('Back of your ID'), findsOneWidget);
      expect(find.text('Now the back. Fill the outline, hold still, and avoid glare.'), findsOneWidget);
      await photograph(tester);
      await advance(tester, const Duration(seconds: 15));

      expect(find.text('Verification complete'), findsOneWidget);
      expect(h.server.posts.first.$2, ['front', 'back']);
    });

    testWidgets('Retake: a photo the person does not like is taken again before anything is sent', (tester) async {
      final h = Harness(server: documentServer(checks: const ['document'])..documentStatus = 'verification_passed');
      await open(tester, h.view(options: const FaceVerificationOptions(documentKinds: {FaceDocumentKind.passport})));
      await advance(tester, const Duration(milliseconds: 300));

      await tap(tester, 'Take photo');
      await tap(tester, 'Retake');
      expect(find.text('Photo page of your passport'), findsOneWidget);
      expect(find.text('Take photo'), findsOneWidget);
      expect(h.server.posts, isEmpty);
      await photograph(tester);
      await advance(tester, const Duration(seconds: 1));

      expect(h.server.posts.single.$2, ['front']);
    });

    testWidgets('a photo the server cannot use: retaken with its reason, reported, then accepted', (tester) async {
      final h = Harness(server: documentServer()..documentErrors.add('glare'));
      await open(tester, h.view(options: const FaceVerificationOptions(documentKinds: {FaceDocumentKind.passport})));
      await advance(tester, const Duration(milliseconds: 300));

      await photograph(tester);
      await advance(tester, const Duration(milliseconds: 500));
      expect(find.text('There was glare on the document. Tilt it away from the light.'), findsOneWidget);
      expect(find.text('Take photo'), findsOneWidget);
      expect(h.errors, isEmpty); // not an error: the person retakes it

      await photograph(tester);
      await advance(tester, const Duration(seconds: 15));
      expect(find.text('Verification complete'), findsOneWidget);
      expect(h.server.posts.map((p) => p.$2.first), ['front', 'front', 'frames']);
      expect(h.server.labels, [
        {'code': 'document_retake', 'phase': 'submitting', 'cause': 'glare', 'client': clientLabel()},
      ]);
    });

    testWidgets('a refused document ends the session: said plainly, no face capture', (tester) async {
      final h = Harness(
        server: documentServer()
          ..documentStatus = 'verification_failed'
          ..documentFailure = 'document_rejected',
      );
      await open(tester, h.view(options: const FaceVerificationOptions(documentKinds: {FaceDocumentKind.passport})));
      await advance(tester, const Duration(milliseconds: 300));
      await photograph(tester);
      await advance(tester, const Duration(seconds: 1));

      expect(find.text("We couldn't accept this document. It may be expired or unreadable."), findsOneWidget);
      expect(h.results.single.failureCode, FaceFailureCode.documentRejected);
      expect(h.server.posts.single.$2, ['front']);
      expect(h.cameras.every((c) => c.closed), isTrue);
    });

    testWidgets('document-only session: done after the document', (tester) async {
      final h = Harness(server: documentServer(checks: const ['document'])..documentStatus = 'verification_passed');
      await open(tester, h.view(options: const FaceVerificationOptions(documentKinds: {FaceDocumentKind.passport})));
      await advance(tester, const Duration(milliseconds: 300));
      await photograph(tester);
      await advance(tester, const Duration(seconds: 1));

      expect(find.text('Verification complete'), findsOneWidget);
      expect(h.server.posts.single.$2, ['front']);
    });

    testWidgets('backgrounded at the document camera: released, then the same side again', (tester) async {
      final h = Harness(server: documentServer());
      await open(tester, h.view(options: const FaceVerificationOptions(documentKinds: {FaceDocumentKind.idCard})));
      await advance(tester, const Duration(milliseconds: 300));
      await photograph(tester); // the front
      expect(find.text('Back of your ID'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive); // frames still drawn
      await advance(tester, const Duration(milliseconds: 300));
      expect(find.text('Paused. Return to the app to continue.'), findsOneWidget);
      expect(h.cameras.every((c) => c.closed), isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await advance(tester, const Duration(milliseconds: 300));
      expect(find.text('Which document will you use?'), findsNothing); // the choice is kept
      expect(find.text('Front of your ID'), findsOneWidget); // both sides again: one upload holds both
      await photograph(tester);
      await photograph(tester);
      await advance(tester, const Duration(seconds: 15));
      expect(find.text('Verification complete'), findsOneWidget);
      expect(h.server.posts.first.$2, ['front', 'back']);
    });

    testWidgets('a camera that takes full-resolution photos: each side is a photo, cropped to the outline', (tester) async {
      final h = Harness(server: documentServer(), stills: true)..stillProblem = 'glare';
      await open(tester, h.view(options: const FaceVerificationOptions(documentKinds: {FaceDocumentKind.idCard})));
      await advance(tester, const Duration(milliseconds: 300));
      await tap(tester, 'Take photo');
      // the quick look's hint, under the photo
      expect(find.text('There was glare on the document. Tilt it away from the light.'), findsOneWidget);
      await tap(tester, 'Use this photo');
      await photograph(tester);
      await advance(tester, const Duration(seconds: 15));

      expect(find.text('Verification complete'), findsOneWidget);
      expect(h.cameraLog.where((e) => e == 'photo'), hasLength(2));
      expect(h.prepared.map((p) => (p.outlineAspect, p.previewAspect)), [(1.586, 9 / 16), (1.586, 9 / 16)]);
      expect(h.server.posts.first.$2, ['front', 'back']);
    });

    testWidgets('retry after a lost answer: a document already read is not asked again', (tester) async {
      final h = Harness(server: documentServer()..documentReady = true);
      await open(tester, h.view());
      await advance(tester, const Duration(seconds: 15));

      expect(find.text('Which document will you use?'), findsNothing);
      expect(find.text('Verification complete'), findsOneWidget);
      expect(h.server.posts.single.$2, ['frames', 'frames', 'frames']);
    });

    testWidgets('Spanish document screens', (tester) async {
      final h = Harness(server: documentServer());
      await open(tester, h.view(options: const FaceVerificationOptions(language: 'es')));
      await advance(tester, const Duration(milliseconds: 300));
      expect(find.text('¿Qué documento usarás?'), findsOneWidget);
      await tap(tester, 'Documento de identidad o licencia de conducir');
      expect(find.text('Frente de tu documento'), findsOneWidget);
      await unmount(tester);
    });
  });

  testWidgets('success: guides through each step, submits the photos in order, cleans up', (tester) async {
    final h = Harness();
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 15));

    expect(find.text('Verification complete'), findsOneWidget);
    expect(h.server.posts.single.$2, ['frames', 'frames', 'frames']);
    expect(h.cameraLog, ['open', 'close']); // camera released before submitting
    expect(h.results.single.passed, isTrue);
    expect(h.server.reports, isEmpty); // nothing went wrong, nothing reported

    await tester.tap(find.text('Done'));
    await tester.pump();
    expect(h.outcome!.result!.passed, isTrue);
  });

  testWidgets('records a liveness clip only when the session asks for one', (tester) async {
    final h = Harness(server: FakeServer()..recordVideo = true);
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 15));

    expect(find.text('Verification complete'), findsOneWidget);
    expect(h.server.posts.single.$2, ['frames', 'frames', 'frames', 'video']);
    expect(h.cameraLog, ['open', 'startClip', 'stopClip', 'close']); // clip finished before the camera closes
  });

  testWidgets('tells the server which SDK completed the session', (tester) async {
    final h = Harness();
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 15));

    expect(h.server.reportedClient, startsWith('flutter/$sdkVersion'));
  });

  testWidgets('one probe photo for sessions without a liveness challenge', (tester) async {
    final h = Harness(server: FakeServer(challenge: const []));
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 8));

    expect(h.server.posts.single.$2, ['probe']);
  });

  testWidgets('face_match only: one probe photo, reported in the result', (tester) async {
    final h = Harness(server: FakeServer(checks: const ['face_match'], challenge: const []));
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 8));

    expect(h.server.posts.single.$2, ['probe']);
    expect(h.results.single.checks, {FaceCheck.faceMatch});
  });

  testWidgets('liveness only: head-turn photos, no reference needed', (tester) async {
    final h = Harness(server: FakeServer(checks: const ['liveness'], referenceReady: false));
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 15));

    expect(find.text('Verification complete'), findsOneWidget);
    expect(h.server.posts.single.$2, ['frames', 'frames', 'frames']);
    expect(h.results.single.checks, {FaceCheck.liveness});
  });

  testWidgets('face_match sessions still need the reference', (tester) async {
    final h = Harness(server: FakeServer(checks: const ['liveness', 'face_match'], referenceReady: false));
    await open(tester, h.view());
    await advance(tester, const Duration(milliseconds: 500));

    expect(find.textContaining("isn't ready yet"), findsOneWidget);
    expect(h.server.posts, isEmpty);
  });

  testWidgets('refuses a session that skips a check the app expects', (tester) async {
    final h = Harness(server: FakeServer(checks: const ['face_match'], challenge: const []));
    await open(tester, h.view(options: const FaceVerificationOptions(checks: {FaceCheck.liveness, FaceCheck.faceMatch})));
    await advance(tester, const Duration(milliseconds: 500));

    expect(find.textContaining("isn't set up correctly"), findsOneWidget);
    expect(h.server.posts, isEmpty);
    expect(h.cameras.every((c) => c.closed), isTrue);
  });

  testWidgets('intro screen first when instructions are on', (tester) async {
    final h = Harness();
    await tester.pumpWidget(h.view(options: const FaceVerificationOptions()));
    await tester.pump();
    expect(find.text('Verify your identity'), findsWidgets);
    expect(find.text('Be the only person in view'), findsOneWidget);
    expect(h.cameraLog, isEmpty);

    await tester.tap(find.text('Start'));
    await advance(tester, const Duration(seconds: 15));
    expect(find.text('Verification complete'), findsOneWidget);
  });

  group('time limit', () {
    testWidgets('the intro says how long the person has', (tester) async {
      final h = Harness(server: FakeServer()..expiresIn = 540);
      await tester.pumpWidget(h.view());
      await tester.pump();
      await tester.pump();
      expect(find.text('You have 9 minutes to finish.'), findsOneWidget);
    });

    testWidgets('an already-expired session says so on the intro; the camera stays closed', (tester) async {
      final h = Harness(server: FakeServer()..expiresIn = 0);
      await tester.pumpWidget(h.view());
      await tester.pump();
      await tester.pump();
      expect(find.text('This verification has expired.'), findsOneWidget);
      expect(h.cameraLog, isEmpty);
    });

    testWidgets('a token callback may create the session: nothing is fetched before Start', (tester) async {
      final h = Harness(server: FakeServer()..expiresIn = 540);
      await tester.pumpWidget(h.view(provider: () async => 'vpct_token1'));
      await tester.pump();
      expect(h.server.tokensSeen, isEmpty);
      expect(find.textContaining('to finish'), findsNothing);
    });

    testWidgets('refuses to capture when the session has already expired', (tester) async {
      final h = Harness(server: FakeServer()..expiresIn = 0);
      await tester.pumpWidget(h.view(options: const FaceVerificationOptions(instructions: false)));
      await advance(tester, const Duration(seconds: 1));
      expect(find.text('This verification has expired.'), findsOneWidget);
      expect(h.server.posts, isEmpty);
      expect(h.cameras.every((c) => c.closed), isTrue);
    });

    testWidgets('a countdown appears only in the last 2 minutes', (tester) async {
      final h = Harness(scene: Scene.none, server: FakeServer()..expiresIn = 125);
      await open(tester, h.view());
      await advance(tester, const Duration(seconds: 1));
      expect(find.textContaining('Time left'), findsNothing);
      await advance(tester, const Duration(seconds: 5));
      expect(find.textContaining(RegExp(r'^Time left: 1:5\d$')), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('time running out ends the attempt with the expired message', (tester) async {
      final h = Harness(scene: Scene.none, server: FakeServer()..expiresIn = 3);
      await open(tester, h.view());
      await advance(tester, const Duration(seconds: 4));
      expect(find.text('This verification has expired.'), findsOneWidget);
      expect(h.server.posts, isEmpty);
      expect(h.cameras.every((c) => c.closed), isTrue);
    });

    testWidgets('timeLimit: false hides the time limit and the countdown', (tester) async {
      final h = Harness(scene: Scene.none, server: FakeServer()..expiresIn = 100);
      await tester.pumpWidget(h.view(options: const FaceVerificationOptions(timeLimit: false)));
      await tester.pump();
      expect(find.textContaining('to finish'), findsNothing);
      expect(h.server.tokensSeen, isEmpty);
      await tester.tap(find.text('Start'));
      await advance(tester, const Duration(seconds: 3));
      expect(find.textContaining('Time left'), findsNothing);
      await unmount(tester);
    });
  });

  testWidgets('instructions off: no intro, no on-screen hints, screen readers still get them', (tester) async {
    final handle = tester.ensureSemantics();
    final h = Harness(scene: Scene.none);
    await tester.pumpWidget(h.view(options: const FaceVerificationOptions(instructions: false)));
    await advance(tester, const Duration(seconds: 3));

    expect(find.text('Start'), findsNothing);
    expect(find.text('Position your face in the oval.'), findsNothing);
    expect(find.bySemanticsLabel('Position your face in the oval.'), findsOneWidget);
    handle.dispose();
    await unmount(tester);
  });

  testWidgets('permission denied: explains, retry works once allowed', (tester) async {
    final h = Harness(cameraError: const FaceVerificationException(FaceVerificationErrorCode.cameraDenied, 'denied'));
    await open(tester, h.view());
    await advance(tester, const Duration(milliseconds: 500));

    expect(find.textContaining('Camera access is off'), findsOneWidget);
    expect(h.errors.single.code, FaceVerificationErrorCode.cameraDenied);

    await tester.tap(find.text('Close'));
    await tester.pump();
    expect(h.outcome!.error!.code, FaceVerificationErrorCode.cameraDenied);
    // veraPass hears why, once (closing after an error adds nothing)
    expect(h.server.labels, [
      {'code': 'camera_denied', 'phase': 'starting', 'retryable': true, 'client': clientLabel()},
    ]);
  });

  testWidgets('an unexpected camera error is reported with what it was', (tester) async {
    final h = Harness(cameraError: StateError('Bad state: /private/var/x'));
    await open(tester, h.view());
    await advance(tester, const Duration(milliseconds: 500));

    expect(h.errors.single.code, FaceVerificationErrorCode.serviceUnavailable);
    expect(h.server.labels.single, {
      'code': 'service_unavailable', 'phase': 'starting', 'retryable': true, 'cause': 'state_error', 'client': clientLabel(),
    });
  });

  testWidgets('face detection that cannot load falls back to timed capture and is reported', (tester) async {
    // Typed like the real factory (Future<TfliteFaceDetector>), which once made the
    // fallback itself throw an ArgumentError at start.
    Future<FakeUser> failingLoad() async => throw StateError('model failed to load');
    final h = Harness(detector: failingLoad);
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 20));

    expect(h.errors, isEmpty);
    expect(find.text('Verification complete'), findsOneWidget);
    expect(h.server.posts.single.$2, ['frames', 'frames', 'frames']);
    expect(h.server.labels, [
      {'code': 'detector_unavailable', 'phase': 'starting', 'cause': 'state_error', 'client': clientLabel()},
    ]);
    expect((h.server.reports.single['debug']! as Map)['error'], contains('model failed to load'));
  });

  group('error details', () {
    testWidgets('errors carry the message, what it wrapped, and the stack', (tester) async {
      final h = Harness(cameraError: StateError('camera exploded'));
      await open(tester, h.view());
      await advance(tester, const Duration(milliseconds: 500));

      final debug = h.server.reports.single['debug']! as Map<String, Object?>;
      expect(debug['cause'], contains('camera exploded'));
      expect(debug['stack'], isA<List<Object?>>().having((l) => l, 'lines', isNotEmpty));
      expect((debug['stack']! as List).every((l) => (l as String).length <= 300), isTrue);
    });

    testWidgets('file paths on the device are never sent; URLs and package names stay', (tester) async {
      final h = Harness(
        cameraError: StateError('open /var/mobile/Containers/Data/Application/ABC/tmp/x.mp4 and file:///private/var/y.jpg '
            'via https://api.test/v1/client at package:verapass/src/x.dart'),
      );
      await open(tester, h.view());
      await advance(tester, const Duration(milliseconds: 500));

      final cause = (h.server.reports.single['debug']! as Map)['cause']! as String;
      expect(cause, isNot(contains('/var/mobile')));
      expect(cause, isNot(contains('/private/var')));
      expect(cause, contains('open [path] and [path] via https://api.test/v1/client at package:verapass/src/x.dart'));
    });

    testWidgets('a rejected check sends what was captured', (tester) async {
      Future<FakeUser> failingLoad() async => throw StateError('model failed to load');
      final h = Harness(detector: failingLoad, server: FakeServer()..verifyStatus = 'liveness_failed');
      await open(tester, h.view());
      await advance(tester, const Duration(seconds: 20));

      expect(h.server.reports.map((r) => r['code']), ['detector_unavailable', 'debug_snapshot']);
      final snapshot = (h.server.reports.last['debug']! as Map)['snapshot']! as Map;
      expect(snapshot['detector'], 'unavailable');
      expect(snapshot['video'], 'not_requested');
      expect(snapshot['preview_aspect'], '0.563');
      expect(snapshot['preview_mirrored'], isTrue);
      final photos = snapshot['photos']! as List;
      expect(photos, hasLength(3));
      expect(photos.first, {
        'pose': 'frontal', 'mode': 'timed', 'width': 2, 'height': 2, 'format': 'rgb888', 'rotation': 0,
        'mirrored': false, 'planes': ['12/6/3'], 'brightness': 0, 'jpeg_bytes': 3,
      });
    });

    testWidgets('a failed submit sends the error, then what was captured', (tester) async {
      final h = Harness(server: FakeServer()..verifyError = 500);
      await open(tester, h.view());
      await advance(tester, const Duration(seconds: 15));

      expect(h.server.reports.map((r) => r['code']), [isNot('debug_snapshot'), 'debug_snapshot']);
    });
  });

  testWidgets('no face: asks to position the face, times out, submits nothing', (tester) async {
    final h = Harness(scene: Scene.none);
    await open(tester, h.view(options: const FaceVerificationOptions(stepTimeout: Duration(seconds: 6))));
    await advance(tester, const Duration(seconds: 3));
    expect(find.text('Position your face in the oval.'), findsOneWidget);

    await advance(tester, const Duration(seconds: 5));
    expect(find.textContaining('That took too long'), findsOneWidget);
    expect(h.server.posts, isEmpty);
    expect(h.server.labels.single, {
      'code': 'step_timeout', 'phase': 'capturing', 'step': 0, 'pose': 'frontal', 'retryable': true, 'client': clientLabel(),
    });
  });

  testWidgets('multiple faces: asks for only one person, captures nothing', (tester) async {
    final h = Harness(scene: Scene.two);
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 3));

    expect(find.text('Make sure only you are in view.'), findsOneWidget);
    expect(h.server.posts, isEmpty);
    await unmount(tester);
  });

  testWidgets('liveness: a face that never turns cannot pass the turn step', (tester) async {
    final h = Harness(scene: Scene.frozen);
    await open(tester, h.view(options: const FaceVerificationOptions(stepTimeout: Duration(seconds: 8))));
    await advance(tester, const Duration(seconds: 5));
    expect(find.text('Turn your head to the left.'), findsOneWidget);

    await advance(tester, const Duration(seconds: 8));
    expect(find.textContaining('That took too long'), findsOneWidget);
    expect(h.server.posts, isEmpty);
  });

  testWidgets('liveness failure from the server: shown, no retry with a single token', (tester) async {
    final h = Harness();
    h.server
      ..verifyStatus = 'liveness_failed'
      ..failureCode = 'liveness_failed';
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 15));

    expect(find.text("We couldn't confirm a live person was present."), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(h.results.single.status, FaceSessionStatus.livenessFailed);
  });

  testWidgets('verification failure: retry asks the provider for a fresh session', (tester) async {
    final h = Harness();
    h.server
      ..verifyStatus = 'verification_failed'
      ..failureCode = 'not_matched';
    final tokens = ['vpct_first', 'vpct_second'];
    await open(tester, h.view(provider: () async => tokens.removeAt(0)));
    await advance(tester, const Duration(seconds: 15));
    expect(find.text("Your face didn't match our records."), findsOneWidget);

    h.server
      ..status = 'created'
      ..verifyStatus = 'verification_passed'
      ..failureCode = null;
    await tester.tap(find.text('Try again'));
    await advance(tester, const Duration(seconds: 15));

    expect(find.text('Verification complete'), findsOneWidget);
    expect(h.server.posts.map((p) => p.$1), ['vpct_first', 'vpct_second']);
  });

  testWidgets('two turns the same way need a look back in between; a stuck user cannot pass', (tester) async {
    final h = Harness(scene: Scene.stuck, server: FakeServer(challenge: const ['turn_left', 'turn_left']));
    await open(tester, h.view(options: const FaceVerificationOptions(stepTimeout: Duration(seconds: 10))));
    await advance(tester, const Duration(seconds: 8));

    expect(find.text('Now look back at the camera.'), findsOneWidget);
    await advance(tester, const Duration(seconds: 10));
    expect(h.server.posts, isEmpty);
  });

  testWidgets('voice on: speaks each instruction and the result', (tester) async {
    final h = Harness();
    await open(tester, h.view(options: const FaceVerificationOptions(voice: true)));
    await advance(tester, const Duration(seconds: 25));

    expect(h.speaker.spoken, containsAll(['Look directly at the camera.', 'Turn your head to the left.', 'Now look back at the camera.', 'Turn your head to the right.', 'Verification complete']));
  });

  testWidgets('a speech engine that never answers cannot block the verification', (tester) async {
    final h = Harness(hangingSpeech: true);
    await open(tester, h.view(options: const FaceVerificationOptions(voice: true)));
    await advance(tester, const Duration(seconds: 60));

    expect(find.text('Verification complete'), findsOneWidget);
    await unmount(tester);
    await tester.pump(const Duration(seconds: 10)); // the speech backstop timers run out
  });

  testWidgets('voice off: never speaks', (tester) async {
    final h = Harness();
    await open(tester, h.view(options: const FaceVerificationOptions(voice: false)));
    await advance(tester, const Duration(seconds: 15));

    expect(find.text('Verification complete'), findsOneWidget);
    expect(h.speaker.spoken, isEmpty);
  });

  testWidgets('Spanish: text and voice', (tester) async {
    final h = Harness();
    await open(tester, h.view(options: const FaceVerificationOptions(voice: true, language: 'es-MX')));
    await advance(tester, const Duration(seconds: 25));

    expect(find.text('Verificación completada'), findsOneWidget);
    expect(h.speaker.spoken, contains('Mira directamente a la cámara.'));
  });

  testWidgets('lifecycle: backgrounding releases the camera; returning redoes only the interrupted step', (tester) async {
    final h = Harness();
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 4)); // first photo taken, on the second step
    expect(find.text('Step 2 of 3'), findsOneWidget);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await advance(tester, const Duration(milliseconds: 300));
    expect(h.cameraLog, ['open', 'close']);
    expect(find.text('Paused. Return to the app to continue.'), findsOneWidget);
    expect(h.speaker.stops, greaterThan(0));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await advance(tester, const Duration(seconds: 15));

    expect(h.cameraLog, ['open', 'close', 'open', 'close']);
    expect(find.text('Verification complete'), findsOneWidget);
    expect(h.server.posts.single.$2, hasLength(3)); // the first photo was kept, nothing doubled
  });

  testWidgets('a permission prompt (app inactive while the camera opens) does not interrupt', (tester) async {
    final h = Harness(cameraOpenDelay: const Duration(seconds: 2)); // the prompt is up for 2 s
    await open(tester, h.view());
    // The system prompt appears while the camera is opening, then the user answers.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(milliseconds: 1500));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await advance(tester, const Duration(seconds: 15));

    expect(h.cameraLog, ['open', 'close']); // opened once, never re-requested
    expect(find.text('Verification complete'), findsOneWidget);
  });

  testWidgets('cleanup: closing mid-capture releases the camera and speech, submits nothing', (tester) async {
    final h = Harness(scene: Scene.frozen);
    await open(tester, h.view(options: const FaceVerificationOptions(voice: true)));
    await advance(tester, const Duration(seconds: 3));

    await tester.tap(find.byTooltip('Close'));
    await advance(tester, const Duration(seconds: 10));

    expect(h.cameras.every((c) => c.closed), isTrue);
    expect(h.speaker.stops, greaterThan(0));
    expect(h.outcome!.error!.code, FaceVerificationErrorCode.cancelled);
    expect(h.server.posts, isEmpty);
    expect(h.server.reports.single, containsPair('code', 'cancelled'));
    expect(h.server.reports.single, containsPair('phase', 'capturing'));
  });

  testWidgets('a lost response: retry shows the stored result instead of capturing again', (tester) async {
    final h = Harness();
    h.server.verifyError = 503;
    await open(tester, h.view());
    await advance(tester, const Duration(seconds: 15));
    expect(find.textContaining('temporarily unavailable'), findsOneWidget);

    h.server
      ..verifyError = null
      ..status = 'verification_passed'; // it did finish on the server
    await tester.tap(find.text('Try again'));
    await advance(tester, const Duration(seconds: 2));

    expect(find.text('Verification complete'), findsOneWidget);
    expect(h.cameraLog.where((e) => e == 'open'), hasLength(2)); // opened, then released at once
  });

  testWidgets('session without a reference: reported, camera released', (tester) async {
    final h = Harness(server: FakeServer(referenceReady: false));
    await open(tester, h.view());
    await advance(tester, const Duration(milliseconds: 500));

    expect(find.textContaining("isn't ready yet"), findsOneWidget);
    expect(h.cameras.every((c) => c.closed), isTrue);
  });

  testWidgets('an API key instead of a client token is refused, never sent', (tester) async {
    final h = Harness();
    await open(tester, h.view(token: 'vp_live_abcdefgh_secret'));
    await advance(tester, const Duration(milliseconds: 300));

    expect(find.textContaining("isn't set up correctly"), findsOneWidget);
    expect(h.server.tokensSeen, isEmpty);
  });

  test('FaceVerification.start refuses API keys before opening anything', () {
    expect(
      () => FaceVerification.start(_NoContext(), apiUrl: Uri.parse('https://a'), clientToken: 'vp_live_x_y'),
      throwsA(isA<FaceVerificationException>().having((e) => e.code, 'code', FaceVerificationErrorCode.configurationError)),
    );
  });
}

class _NoContext extends Fake implements BuildContext {}
