import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../api/client_api.dart';
import '../detection/face.dart';
import '../detection/frame.dart';
import '../errors.dart';
import '../guidance/pose.dart';
import '../l10n/messages.dart';
import '../options.dart';
import '../result.dart';
import 'cause_label.dart';
import 'deadline.dart';
import 'ports.dart';

const _holdTime = Duration(milliseconds: 700); // a pose must be held this long before capture
const _recenterHoldTime = Duration(milliseconds: 400); // facing the camera again between turns
const _instructionMinTime = Duration(milliseconds: 1200); // an instruction shows this long before capture can start
const _confirmTime = Duration(milliseconds: 900); // "Got it" pause after each capture
const _guidanceSettle = Duration(milliseconds: 250); // a new hint must persist this long to replace the old one
const _detectInterval = Duration(milliseconds: 60);
const _countdownSeconds = 3; // per step, when on-device detection is unavailable

enum FlowPhase { intro, starting, documentChoice, documentCapture, documentReview, capturing, paused, submitting, result, error, closed }

/// Which side of the ID document is being photographed.
enum DocumentSide { front, back }

/// The camera for ID documents: the back camera, at the highest preset (small print).
const documentCamera = FaceCameraOptions(lens: FaceCameraLens.back, resolution: FaceCameraResolution.max);

/// Which side of the screen the turn arrow points to.
enum ArrowSide { left, right }

/// Runs one verification: session, camera, guided capture, submission, result. The view
/// renders its state; it never talks to the camera or API itself.
class VerificationController extends ChangeNotifier {
  VerificationController({
    required this.apiUrl,
    required this.options,
    required this.dependencies,
    String? clientToken,
    Future<String> Function()? clientTokenProvider,
  }) : assert((clientToken == null) != (clientTokenProvider == null), 'Pass exactly one of clientToken and clientTokenProvider'),
       _fixedToken = clientToken,
       _tokenProvider = clientTokenProvider,
       messages = options.resolvedMessages {
    _speaker = _BoundedSpeaker(dependencies.speaker(options.voice, messages.speechLocale));
    phase = options.instructions ? FlowPhase.intro : FlowPhase.starting;
    // Only for a session that already exists: a token provider may create one, and its
    // clock shouldn't start before the person taps Start.
    if (phase == FlowPhase.intro && options.timeLimit && _fixedToken != null) unawaited(_loadTimeLimit());
  }

  final Uri apiUrl;
  final FaceVerificationOptions options;
  final FlowDependencies dependencies;
  final FaceVerificationMessages messages;
  final String? _fixedToken;
  final Future<String> Function()? _tokenProvider;

  late final Speaker _speaker;
  Future<FaceDetector?>? _detectorFuture;
  FaceDetector? _detector;

  /// Why face detection couldn't load, until it has been reported (once per flow).
  Object? _detectorError;
  StackTrace? _detectorStack;

  // --- View state ------------------------------------------------------------------------------
  late FlowPhase phase;
  int step = 0;
  int totalSteps = 0;
  final Set<int> completedSteps = {};
  String guidance = '';
  bool guidanceGood = false;
  ArrowSide? arrow;
  double progress = 0;
  String busyText = '';
  FaceVerificationResult? result;
  FaceVerificationException? error;

  /// Intro: "You have N minutes to finish." (timeLimit option, once the session is known).
  String? timeLimitText;

  /// The countdown in the last 2 minutes (timeLimit option), else null.
  String? timeLeftText;

  // --- ID document (sessions that check document) -----------------------------------------------

  /// The document chosen, once chosen.
  FaceDocumentKind? documentKind;

  /// The side being photographed.
  DocumentSide documentSide = DocumentSide.front;

  /// Why the last photo must be retaken (the server's reason), shown under the camera.
  String? documentProblem;

  /// The photo just taken, to confirm or retake.
  Uint8List? documentPhoto;

  /// What a quick look at [documentPhoto] found (blurry, glare), as a hint; null if nothing.
  String? documentPhotoHint;

  /// True while the ID document is being photographed (the paused screen shows its camera).
  bool get inDocumentStage => _inDocument || (phase == FlowPhase.paused && _pausedInDocument);
  bool _inDocument = false;
  bool _pausedInDocument = false;

  /// The title of the photo being taken.
  String get documentTitle => documentKind == FaceDocumentKind.passport
      ? messages.documentPassportTitle
      : documentSide == DocumentSide.front
      ? messages.documentFrontTitle
      : messages.documentBackTitle;

  /// Width / height of the document outline (ID-1 card, or a passport's photo page).
  double get documentAspect => documentKind == FaceDocumentKind.passport ? 1.42 : 1.586;

  Completer<FaceDocumentKind>? _kindChoice;
  Completer<void>? _takeRequest;
  Completer<bool>? _useChoice;

  /// The camera, while it is open (for the preview).
  FrameSource? get frameSource => _source;

  /// How it ended, set synchronously when the flow closes (before listeners are notified):
  /// the last result, or the error the user saw (code `cancelled` if none).
  FaceVerificationResult? closedResult;
  FaceVerificationException? closedError;

  // --- Internals -------------------------------------------------------------------------------
  _Run? _run;
  String? _token;
  ClientApi? _api;
  ClientSession? _session;
  List<StepPose> _poses = const [];
  final List<Uint8List> _photos = [];

  /// What each photo was made from, for the capture snapshot.
  final List<Map<String, Object?>> _photoInfo = [];

  /// What was submitted; reported only if the server rejects it or submitting fails.
  Map<String, Object?>? _snapshot;
  FrameSource? _source;
  StreamSubscription<CameraFrame>? _frameSub;
  CameraFrame? _latestFrame;
  bool _disposed = false;
  Timer? _ticker;

  /// Starts the flow when there is no intro screen; call from the view once it's mounted.
  void startIfNoIntro() {
    if (phase == FlowPhase.starting && _run == null) unawaited(_attempt());
  }

  /// The intro's Start button.
  void begin() => unawaited(_attempt());

  /// "Try again": the same session after a retryable error, else a fresh session.
  void retry() {
    final needsNewSession = error == null || const {FaceVerificationErrorCode.sessionUsed, FaceVerificationErrorCode.sessionExpired, FaceVerificationErrorCode.invalidToken}.contains(error!.code);
    if (needsNewSession) {
      _token = null;
      _session = null;
    }
    unawaited(_attempt());
  }

  /// The document chooser: the person picked [kind].
  void chooseDocument(FaceDocumentKind kind) {
    final waiting = _kindChoice;
    if (phase != FlowPhase.documentChoice || waiting == null || waiting.isCompleted) return;
    waiting.complete(kind);
  }

  /// The document camera's shutter button.
  void takeDocumentPhoto() {
    final waiting = _takeRequest;
    if (phase != FlowPhase.documentCapture || waiting == null || waiting.isCompleted) return;
    waiting.complete();
  }

  /// Use the document photo just taken.
  void useDocumentPhoto() => _answerReview(true);

  /// Take the document photo again.
  void retakeDocumentPhoto() => _answerReview(false);

  void _answerReview(bool use) {
    final waiting = _useChoice;
    if (phase != FlowPhase.documentReview || waiting == null || waiting.isCompleted) return;
    waiting.complete(use);
  }

  /// Ends whatever the flow is waiting for from the person (pause, close, a new attempt).
  void _releaseWaits() {
    for (final waiting in <Completer<Object?>?>[_kindChoice, _takeRequest, _useChoice]) {
      if (waiting != null && !waiting.isCompleted) waiting.completeError(const _Cancelled());
    }
    _kindChoice = null;
    _takeRequest = null;
    _useChoice = null;
  }

  bool get canRetry {
    final e = error;
    final canRefresh = _tokenProvider != null;
    if (phase == FlowPhase.result) return canRefresh;
    if (e == null) return false;
    final needsNewSession = const {FaceVerificationErrorCode.sessionUsed, FaceVerificationErrorCode.sessionExpired, FaceVerificationErrorCode.invalidToken}.contains(e.code);
    return needsNewSession ? canRefresh : e.retryable;
  }

  /// The app went to the background (or another app took the camera): release the camera
  /// and stop speaking. Photos already taken are kept.
  ///
  /// [backgrounded] is false for "inactive", which is also what the system camera-permission
  /// prompt causes: while the camera is being opened that is expected, so it's ignored
  /// (pausing would cancel the request and prompt the user again).
  void pause({bool backgrounded = true}) {
    if (phase != FlowPhase.capturing && phase != FlowPhase.starting && phase != FlowPhase.documentCapture) return;
    if (!backgrounded && phase == FlowPhase.starting) return;
    _pausedInDocument = phase == FlowPhase.documentCapture;
    _run?.cancel();
    _run = null;
    _releaseWaits();
    unawaited(_speaker.stop());
    unawaited(_closeCamera());
    phase = FlowPhase.paused;
    guidance = messages.paused;
    _notify();
  }

  /// Back in the foreground: reopen the camera and redo the step that was interrupted.
  void resume() {
    if (phase != FlowPhase.paused) return;
    unawaited(_attempt(resume: _session != null));
  }

  /// Leave (close button, back gesture, Done). Settles [done]; safe to call twice.
  void close() {
    if (phase == FlowPhase.closed) return;
    _stopCountdown();
    _run?.cancel();
    _run = null;
    _releaseWaits();
    unawaited(_speaker.stop());
    unawaited(_closeCamera());
    closedResult = result;
    closedError = result != null ? null : (error ?? const FaceVerificationException(FaceVerificationErrorCode.cancelled, 'The user closed the verification'));
    // Left mid-way without seeing an error (errors were reported when shown).
    if (result == null && error == null) _report(FaceVerificationErrorCode.cancelled, retryable: false);
    phase = FlowPhase.closed;
    _notify();
  }

  @override
  void dispose() {
    close();
    _detector?.close();
    _api?.close();
    _disposed = true;
    super.dispose();
  }

  // --- Flow ------------------------------------------------------------------------------------

  Future<void> _attempt({bool resume = false}) async {
    _run?.cancel();
    _releaseWaits();
    final run = _run = _Run();
    _detectorFuture ??= _loadDetector();
    error = null;
    result = null;
    if (!resume) {
      _photos.clear();
      _photoInfo.clear();
      completedSteps.clear();
      step = 0;
      documentKind = null;
      documentProblem = null;
    }
    _snapshot = null;
    _setBusy(FlowPhase.starting, messages.starting);
    try {
      if (!resume || _session == null) {
        await _prepareSession(run);
        if (phase == FlowPhase.result) return; // the session had already finished
      }
      // The ID document first: its photo is the reference the face is matched against.
      final session = _session!;
      if (session.checksDocument && !session.documentReady) {
        await _captureDocument(run);
        if (phase == FlowPhase.result) return; // a document-only session, or a refused document
        _setBusy(FlowPhase.starting, messages.starting);
      }
      await _openCamera();
      run.check();
      // For review only (projects that keep media); never affects the result.
      final wantsClip = _session!.checksLiveness && _session!.recordVideo;
      final recording = wantsClip && (await _source?.startClip() ?? false);
      await _capture(run);
      final clip = recording ? await _source?.stopClip() : null;
      final preview = (aspect: _source?.previewAspectRatio, mirrored: _source?.previewMirrored);
      await _closeCamera();
      run.check();
      _stopCountdown(); // the server decides from here
      _setBusy(FlowPhase.submitting, messages.submitting);
      unawaited(_speaker.say(messages.submitting, instruction: true));
      final video = !wantsClip ? 'not_requested' : !recording ? 'could_not_start' : clip == null ? 'failed_or_too_large' : '${clip.length} bytes';
      _snapshot = _captureSnapshot(video: video, previewAspect: preview.aspect, previewMirrored: preview.mirrored);
      final finished = await _api!.verify(List.of(_photos), liveness: _session!.checksLiveness, video: clip);
      run.check();
      final outcome = finished.toResult();
      if (outcome.passed) {
        _snapshot = null;
      } else {
        _sendSnapshot(); // e.g. "no face": was the photo itself bad?
      }
      _showResult(outcome);
    } on _Cancelled {
      // paused or closed; whoever cancelled owns the state
    } on FaceVerificationException catch (e, stack) {
      if (!run.cancelled) _showError(e, stack);
    } catch (e, stack) {
      if (!run.cancelled) _showError(FaceVerificationException(FaceVerificationErrorCode.serviceUnavailable, '$e', e), stack);
    } finally {
      if (identical(_run, run)) {
        _run = null;
        if (phase != FlowPhase.capturing) await _closeCamera();
      }
    }
  }

  /// Face detection, or null for timed capture when it can't load on this device.
  ///
  /// A plain try/catch, not Future.catchError: the factory's future is typed by its
  /// implementation (e.g. `Future<TfliteFaceDetector>`), and returning null from catchError
  /// on such a future throws an ArgumentError instead of falling back.
  Future<FaceDetector?> _loadDetector() async {
    try {
      return await dependencies.detector();
    } catch (e, stack) {
      debugPrint('[verapass] Face detection unavailable, using timed capture: $e');
      if (causeLabel(e) == 'symbols_stripped') {
        debugPrint('[verapass] iOS: set Runner > Build Settings > Strip Style to "Non-Global Symbols" (see the README).');
      }
      _detectorError = e;
      _detectorStack = stack;
      return null;
    }
  }

  Future<void> _prepareSession(_Run run) async {
    final token = await _getToken();
    run.check();
    _api?.close();
    final api = _api = dependencies.api(apiUrl, token);
    final sessionFuture = api.getSession();
    final cameraFuture = _openCamera().then<Object?>((_) => null, onError: (Object e) => e);
    ClientSession session;
    try {
      session = await sessionFuture;
    } finally {
      await cameraFuture; // never leave the camera opening unobserved
    }
    final cameraError = await cameraFuture;
    run.check();
    // The server is the source of truth: e.g. retrying after a lost response shows the
    // stored result instead of capturing again.
    if (session.status.isFinal) {
      await _closeCamera();
      _showResult(session.toResult());
      return;
    }
    if (session.status != FaceSessionStatus.created) {
      throw FaceVerificationException(FaceVerificationErrorCode.sessionUsed, 'Session is ${session.status.name}');
    }
    _startCountdown(session);
    if (cameraError != null) throw cameraError;
    if (session.checksDocument && options.documentKinds.isEmpty) {
      throw const FaceVerificationException(FaceVerificationErrorCode.configurationError, 'documentKinds must not be empty');
    }
    final missing = (options.checks ?? const <FaceCheck>{}).difference(session.checks);
    if (missing.isNotEmpty) {
      throw FaceVerificationException(
        FaceVerificationErrorCode.checksMismatch,
        "The session doesn't check ${missing.map((c) => c.wireName).join(' or ')}; create it with these checks",
      );
    }
    // With a document check, the document's photo becomes the reference.
    if (session.checksFaceMatch && !session.checksDocument && !session.referenceReady) {
      throw const FaceVerificationException(FaceVerificationErrorCode.referenceMissing, 'The session has no reference photo yet');
    }
    // ignore: deprecated_member_use_from_same_package
    if (!options.liveness && session.checksLiveness) {
      debugPrint('[verapass] This session checks liveness; `liveness: false` is ignored.');
    }
    _session = session;
    _poses = [StepPose.frontal, if (session.checksLiveness) ...session.challenge.map(StepPose.fromAction)];
    totalSteps = _poses.length;
  }

  /// One step at a time: (after a turn) look back -> instruction -> hold -> capture -> "Got it".
  Future<void> _capture(_Run run) async {
    final detector = _detector = await _detectorFuture;
    run.check();
    final detectorError = _detectorError;
    if (detector == null && detectorError != null) {
      // Not an error for the person (timed capture follows), but tells veraPass why.
      _detectorError = null;
      _api?.reportEvent(
        'detector_unavailable',
        phase: snakeCase(phase.name),
        cause: causeLabel(detectorError),
        debug: debugDetails(detectorError, _detectorStack),
      );
    }
    phase = FlowPhase.capturing;
    _notify();
    for (; step < _poses.length; step++) {
      final pose = _poses[step];
      final deadline = clock.now().add(options.stepTimeout);
      final afterTurn = step > 0 && _poses[step - 1] != StepPose.frontal;
      CameraFrame frame;
      if (detector != null) {
        if (afterTurn) {
          final spoken = _instruct(messages.lookBack, null);
          await _holdPose(run, StepPose.frontal, detector, deadline, _recenterHoldTime, messages.lookBack);
          await spoken;
          run.check();
        }
        await Future.wait([_instruct(_instructionFor(pose), _arrowFor(pose)), Future<void>.delayed(_instructionMinTime)]);
        run.check();
        frame = await _holdPose(run, pose, detector, deadline, _holdTime, _instructionFor(pose));
      } else {
        if (afterTurn) {
          await Future.wait([_instruct(messages.lookBack, null), Future<void>.delayed(const Duration(milliseconds: 1500))]);
          run.check();
        }
        frame = await _countdown(run, pose);
      }
      _photos.add(await dependencies.encodeJpeg(frame));
      _photoInfo.add(_describePhoto(frame, _photos.last, guided: detector != null));
      run.check();
      completedSteps.add(step);
      _setGuidance(messages.captured, good: true, arrow: null);
      progress = 1;
      _notify();
      await Future.wait([_speaker.say(messages.captured, instruction: true), Future<void>.delayed(_confirmTime)]);
      run.check();
    }
  }

  // --- ID document ------------------------------------------------------------------------------

  /// Photograph the ID (one side for a passport, front and back for a card), upload it, and
  /// retake a side the server can't use, with its reason. Ends with [_session] updated, or a
  /// result shown when the session is finished (a document-only session, or a refused document).
  Future<void> _captureDocument(_Run run) async {
    await _closeCamera(); // the face camera, opened while the session loaded
    _inDocument = true;
    try {
      final kinds = options.documentKinds;
      var kind = documentKind;
      if (kind == null) {
        if (kinds.length == 1) {
          kind = kinds.single;
        } else {
          phase = FlowPhase.documentChoice;
          _notify();
          kind = await (_kindChoice = Completer<FaceDocumentKind>()).future;
          run.check();
        }
        documentKind = kind;
      }
      final sides = kind == FaceDocumentKind.passport ? const [DocumentSide.front] : DocumentSide.values;
      while (true) {
        final photos = <Uint8List>[];
        for (final side in sides) {
          photos.add(await _captureDocumentSide(run, side));
          documentProblem = null;
        }
        _setBusy(FlowPhase.submitting, messages.documentChecking);
        try {
          final session = await _api!.uploadDocument(photos.first, back: photos.length > 1 ? photos[1] : null);
          run.check();
          _session = session;
          if (session.status.isFinal) _showResult(session.toResult());
          return;
        } on FaceVerificationException catch (e) {
          final code = documentProblemCode(e);
          if (code == null) rethrow;
          run.check();
          // Not an error for the person: they retake it. Tells veraPass why.
          _api?.reportEvent('document_retake', phase: 'submitting', cause: code);
          documentProblem = messages.documentProblems[code] ?? messages.documentProblems['unreadable'];
        }
      }
    } finally {
      _inDocument = false;

      documentPhoto = null;
      documentPhotoHint = null;
    }
  }

  /// One side: the back camera with the outline, the shutter, then confirm or retake.
  Future<Uint8List> _captureDocumentSide(_Run run, DocumentSide side) async {
    documentSide = side;
    while (true) {
      documentPhoto = null;
      documentPhotoHint = null;
      _setBusy(FlowPhase.starting, messages.starting);
      await _openDocumentCamera();
      run.check();
      phase = FlowPhase.documentCapture;
      _notify();
      await (_takeRequest = Completer<void>()).future;
      run.check();
      final (photo, problem) = await _takeDocumentPhoto(run);
      documentPhoto = photo;
      documentPhotoHint = problem == null ? null : messages.documentProblems[problem];
      phase = FlowPhase.documentReview;
      _notify();
      final use = await (_useChoice = Completer<bool>()).future;
      run.check();
      if (use) return photo;
      documentProblem = null;
    }
  }

  /// The photo inside the outline (plus a margin), like the web SDK: the background would
  /// otherwise count against the server's sharpness and glare checks. A full-resolution photo
  /// where the camera can take one (small print, barcodes, a screen's pixel grid), else the
  /// latest frame. Closes the camera.
  Future<(Uint8List, String?)> _takeDocumentPhoto(_Run run) async {
    final source = _source;
    final prepare = dependencies.prepareDocumentPhoto;
    if (source is StillCamera && prepare != null) {
      final previewAspect = _source?.previewAspectRatio;
      final still = await (source as StillCamera).takePhoto();
      run.check();
      await _closeCamera();
      _setBusy(FlowPhase.starting, messages.documentChecking);
      final prepared = await prepare(still, outlineAspect: documentAspect, previewAspect: previewAspect);
      run.check();
      return (prepared.jpeg, prepared.problem);
    }
    while (_latestFrame == null) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      run.check();
    }
    final whole = _latestFrame!;
    final frame = whole.cropped(documentRegion(whole.uprightWidth, whole.uprightHeight, documentAspect));
    final photo = await dependencies.encodeJpeg(frame);
    run.check();
    final problem = documentPhotoProblem(frame);
    await _closeCamera();
    return (photo, problem?.name);
  }

  /// The back camera; on a device without one (some tablets), the app's camera instead.
  Future<void> _openDocumentCamera() async {
    try {
      await _openCamera(documentCamera);
    } on FaceVerificationException catch (e) {
      if (e.code != FaceVerificationErrorCode.cameraNotFound || options.camera.lens == FaceCameraLens.back) rethrow;
      await _openCamera(FaceCameraOptions(lens: options.camera.lens, resolution: FaceCameraResolution.max));
    }
  }

  Future<void> _instruct(String text, ArrowSide? arrowSide) {
    _setGuidance(text, good: false, arrow: arrowSide);
    progress = 0;
    _notify();
    return _speaker.say(text, instruction: true);
  }

  /// Waits until [pose] is held for [hold]; returns the frame that completed it.
  Future<CameraFrame> _holdPose(_Run run, StepPose pose, FaceDetector detector, DateTime deadline, Duration hold, String instruction) async {
    final tracker = HoldTracker(hold);
    final requested = requestedGuidance(pose);
    var shown = requested;
    (Guidance, DateTime)? pending;
    CameraFrame? analyzed;
    final start = clock.now();
    while (true) {
      run.check();
      final now = clock.now();
      if (now.isAfter(deadline)) {
        throw FaceVerificationException(FaceVerificationErrorCode.stepTimeout, 'Step ${pose.name} was not completed in time');
      }
      final frame = _latestFrame;
      if (frame == null || identical(frame, analyzed)) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        continue;
      }
      analyzed = frame;
      final List<ObservedFace> faces;
      faces = await detector.detect(frame);
      run.check();
      final verdict = evaluateFrame(faces, pose);
      final at = clock.now();
      if (verdict != shown) {
        if (pending == null || pending.$1 != verdict) pending = (verdict, at);
        if (verdict == Guidance.holdStill || at.difference(pending.$2) >= _guidanceSettle) {
          shown = verdict;
          pending = null;
          final text = verdict == requested ? instruction : messages.guidance[verdict]!;
          _setGuidance(text, good: verdict == Guidance.holdStill, arrow: verdict == Guidance.holdStill ? null : _arrowFor(_poseOf(verdict) ?? pose));
          if (verdict != Guidance.holdStill) unawaited(_speaker.say(text)); // a hint never talks over an instruction
        }
      }
      final held = tracker.update(verdict == Guidance.holdStill, at.difference(start));
      progress = tracker.progress(at.difference(start));
      _notify();
      if (held) return frame;
      await Future<void>.delayed(_detectInterval);
    }
  }

  /// Without on-device detection: show the instruction, count down, capture. The server checks it.
  Future<CameraFrame> _countdown(_Run run, StepPose pose) async {
    final instruction = _instructionFor(pose);
    unawaited(_speaker.say(instruction, instruction: true));
    for (var s = _countdownSeconds; s > 0; s--) {
      _setGuidance('$instruction $s…', good: false, arrow: _arrowFor(pose));
      progress = (_countdownSeconds - s) / _countdownSeconds;
      _notify();
      await Future<void>.delayed(const Duration(seconds: 1));
      run.check();
    }
    while (_latestFrame == null) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      run.check();
    }
    return _latestFrame!;
  }

  // --- Outcomes --------------------------------------------------------------------------------

  void _showResult(FaceVerificationResult outcome) {
    _stopCountdown();
    result = outcome;
    error = null;
    phase = FlowPhase.result;
    _notify();
    unawaited(_speaker.say(outcome.passed ? messages.successTitle : messages.failureTitle, instruction: true));
  }

  void _showError(FaceVerificationException e, [StackTrace? stack]) {
    if (e.code == FaceVerificationErrorCode.cancelled) return;
    _report(e.code, retryable: e.retryable, cause: causeLabel(e.cause), debug: debugDetails(e, stack));
    _sendSnapshot(); // only when submitting failed
    _stopCountdown();
    error = e;
    phase = FlowPhase.error;
    _notify();
    unawaited(_speaker.say(messages.errors[e.code] ?? messages.errorTitle, instruction: true));
  }

  /// Tells veraPass where the person got stuck (see ClientApi.reportEvent). Only once the
  /// session is known: before that there is no session to report on.
  void _report(FaceVerificationErrorCode code, {bool? retryable, String? cause, Map<String, Object?>? debug}) {
    final api = _api;
    if (api == null || phase == FlowPhase.intro) return;
    final capturing = phase == FlowPhase.capturing && step < _poses.length;
    api.reportEvent(
      snakeCase(code.name),
      phase: snakeCase(phase.name),
      step: capturing ? step : null,
      pose: capturing ? snakeCase(_poses[step].name) : null,
      retryable: retryable,
      cause: cause,
      debug: debug,
    );
  }

  Map<String, Object?> _describePhoto(CameraFrame frame, Uint8List jpeg, {required bool guided}) => {
    'pose': snakeCase(_poses[step].name),
    'mode': guided ? 'guided' : 'timed',
    'width': frame.width,
    'height': frame.height,
    'format': frame.format.name,
    'rotation': frame.rotationDegrees,
    'mirrored': frame.mirrored,
    'planes': [for (final p in frame.planes) '${p.bytes.length}/${p.bytesPerRow}/${p.bytesPerPixel}'],
    'brightness': frame.meanBrightness(),
    'jpeg_bytes': jpeg.length,
  };

  /// What was captured: frame sizes, orientation and brightness of each photo, guided or
  /// timed capture. Lets a "no face" or failed liveness check be told apart from a bad
  /// photo (sideways, black, tiny).
  Map<String, Object?> _captureSnapshot({required String video, double? previewAspect, bool? previewMirrored}) => {
    'photos': List.of(_photoInfo),
    'preview_aspect': previewAspect?.toStringAsFixed(3),
    'preview_mirrored': previewMirrored,
    'video': video,
    'detector': _detector != null ? 'loaded' : 'unavailable',
    'resolution': options.camera.resolution.name,
    'lens': options.camera.lens.name,
  };

  /// Sends the capture snapshot once, if there is one.
  void _sendSnapshot() {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    _snapshot = null;
    _api?.reportEvent('debug_snapshot', phase: 'submitting', debug: {'snapshot': snapshot});
  }

  // --- Time limit ------------------------------------------------------------------------------

  /// On the intro: "You have N minutes to finish", or straight to "expired".
  Future<void> _loadTimeLimit() async {
    try {
      final api = dependencies.api(apiUrl, await _getToken());
      final ClientSession session;
      try {
        session = await api.getSession();
      } finally {
        api.close();
      }
      if (phase != FlowPhase.intro) return;
      final now = clock.now();
      final deadline = deadlineFrom(session, now);
      if (session.status == FaceSessionStatus.expired || (deadline != null && !deadline.isAfter(now))) {
        _showError(const FaceVerificationException(FaceVerificationErrorCode.sessionExpired, 'Session expired'));
      } else if (deadline != null) {
        timeLimitText = messages.timeLimit(minutesLeft(deadline.difference(now)));
        _notify();
      }
    } catch (_) {
      // Start reports any problem with the session.
    }
  }

  /// Refuses an expired session before capture, shows the countdown in the last 2 minutes
  /// (timeLimit option), and ends the attempt when time runs out.
  void _startCountdown(ClientSession session) {
    _stopCountdown();
    final now = clock.now();
    final deadline = deadlineFrom(session, now);
    if (deadline == null) return;
    if (!deadline.isAfter(now)) throw const FaceVerificationException(FaceVerificationErrorCode.sessionExpired, 'Session expired');
    void tick() {
      final left = deadline.difference(clock.now());
      if (left <= Duration.zero) {
        _run?.cancel();
        _run = null;
        unawaited(_speaker.stop());
        unawaited(_closeCamera());
        _showError(const FaceVerificationException(FaceVerificationErrorCode.sessionExpired, 'Session expired'));
        return;
      }
      final text = options.timeLimit && left <= countdownFrom ? messages.timeLeft(formatClock(left)) : null;
      if (text != timeLeftText) {
        timeLeftText = text;
        _notify();
      }
      _ticker = Timer(left < const Duration(seconds: 1) ? left : const Duration(seconds: 1), tick);
    }

    tick();
  }

  void _stopCountdown() {
    _ticker?.cancel();
    _ticker = null;
    timeLeftText = null;
  }

  // --- Resources -------------------------------------------------------------------------------

  Future<void> _openCamera([FaceCameraOptions? camera]) async {
    if (_source != null) return;
    final source = _source = dependencies.frameSource(camera ?? options.camera);
    try {
      await source.open();
    } catch (e) {
      if (identical(_source, source)) _source = null;
      await source.close();
      rethrow;
    }
    _frameSub = source.frames.listen((frame) => _latestFrame = frame);
    _notify(); // the preview can show now
  }

  Future<void> _closeCamera() async {
    // Take ownership synchronously, so overlapping calls never release the same camera twice.
    final source = _source, subscription = _frameSub;
    _source = null;
    _frameSub = null;
    _latestFrame = null;
    // Not awaited: cancelling a broadcast-stream subscription can stay pending, and a plain
    // listener holds nothing that needs releasing.
    unawaited(subscription?.cancel());
    if (source == null) return;
    // Take the preview off screen before the camera goes: a preview still on screen for one
    // more frame would draw a disposed camera (a red error box in debug builds). Bounded, so a
    // backgrounded app, which draws no frames, still releases the camera at once.
    _notify();
    await SchedulerBinding.instance.endOfFrame.timeout(const Duration(milliseconds: 150), onTimeout: () {});
    await source.close();
  }

  Future<String> _getToken() async {
    final existing = _token;
    if (existing != null) return existing;
    final String token;
    if (_fixedToken != null) {
      token = _fixedToken;
      _checkToken(token);
    } else {
      try {
        token = await _tokenProvider!();
      } catch (e) {
        throw FaceVerificationException(FaceVerificationErrorCode.sessionUnavailable, 'clientTokenProvider failed: $e', e);
      }
      _checkToken(token);
    }
    return _token = token;
  }

  /// Throws for anything but a session client token (e.g. an API key passed by mistake).
  static void checkToken(String token) => _checkToken(token);

  static void _checkToken(String token) {
    if (RegExp(r'^(vp_(live|test)_|fpk_)').hasMatch(token) || !isClientToken(token)) {
      throw const FaceVerificationException(
        FaceVerificationErrorCode.configurationError,
        'Never put an API key in an app. Create a session on your server and pass its client_token (vpct_...).',
      );
    }
  }

  // --- Helpers ---------------------------------------------------------------------------------

  String _instructionFor(StepPose pose) => messages.guidance[requestedGuidance(pose)]!;

  StepPose? _poseOf(Guidance g) => switch (g) {
    Guidance.turnLeft => StepPose.turnLeft,
    Guidance.turnRight => StepPose.turnRight,
    _ => null,
  };

  /// Turns are the person's own left/right; in a mirrored selfie preview their left is on
  /// the screen's left.
  ArrowSide? _arrowFor(StepPose pose) {
    if (pose == StepPose.frontal) return null;
    final mirrored = _source?.previewMirrored ?? options.camera.lens == FaceCameraLens.front;
    final personLeft = pose == StepPose.turnLeft;
    return personLeft == mirrored ? ArrowSide.left : ArrowSide.right;
  }

  void _setGuidance(String text, {required bool good, required ArrowSide? arrow}) {
    guidance = text;
    guidanceGood = good;
    this.arrow = arrow;
  }

  void _setBusy(FlowPhase next, String text) {
    phase = next;
    busyText = text;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }
}

/// Whatever a speaker does, the flow waits at most [_maxSpeech] for it: speech is a nicety
/// and must never block a verification.
class _BoundedSpeaker implements Speaker {
  _BoundedSpeaker(this._inner);
  static const _maxSpeech = Duration(seconds: 8);
  final Speaker _inner;

  @override
  bool get enabled => _inner.enabled;

  @override
  Future<void> say(String text, {bool instruction = false}) =>
      _inner.say(text, instruction: instruction).timeout(_maxSpeech, onTimeout: () {}).catchError((Object _) {});

  @override
  Future<void> stop() => _inner.stop().timeout(const Duration(seconds: 2), onTimeout: () {}).catchError((Object _) {});
}

class _Run {
  bool cancelled = false;
  void cancel() => cancelled = true;
  void check() {
    if (cancelled) throw const _Cancelled();
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}
