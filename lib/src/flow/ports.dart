import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../api/client_api.dart';
import '../detection/face.dart';
import '../detection/frame.dart';
import '../options.dart';

/// Where camera frames come from. The real one uses the `camera` plugin; tests feed images.
abstract class FrameSource {
  /// Opens the camera (asking for permission if needed). Throws FaceVerificationException
  /// with cameraDenied / cameraNotFound / cameraUnavailable.
  Future<void> open();

  /// Frames as they arrive, until [close]. Frames may be dropped while one is being analyzed.
  Stream<CameraFrame> get frames;

  /// The live preview. [previewMirrored] says whether it is shown mirrored (selfie style).
  Widget buildPreview(BuildContext context);
  bool get previewMirrored;

  /// Width / height of the upright preview (e.g. 9/16 for a portrait 720p stream), once open.
  double? get previewAspectRatio;

  /// Starts recording a short, low-bitrate clip while frames keep arriving. Returns false
  /// if this device can't record; the clip is for review only and never affects the result.
  Future<bool> startClip();

  /// Stops recording and returns the clip, or null if there is none (or it is too large).
  Future<Uint8List?> stopClip();

  /// Releases the camera. Safe to call more than once.
  Future<void> close();
}

/// A camera that can also take a full-resolution photo (an ID document's small print and
/// barcode need more than video frames). Optional: a [FrameSource] that doesn't implement it
/// gives the document its latest frame instead.
abstract interface class StillCamera {
  /// A JPEG at the camera's full resolution, upright (or with its orientation recorded).
  Future<Uint8List> takePhoto();
}

/// A document photo ready to send, and what a quick look at it found.
typedef PreparedDocumentPhoto = ({Uint8List jpeg, String? problem});

/// Finds faces in a frame (normalized coordinates of the upright, unmirrored frame).
abstract class FaceDetector {
  Future<List<ObservedFace>> detect(CameraFrame frame);
  void close();
}

/// Speaks instructions. Disabled or unavailable speech is a no-op that completes at once.
abstract class Speaker {
  bool get enabled;

  /// Completes when the text has been spoken (or skipped). An instruction replaces whatever
  /// is being said; a hint is skipped while an instruction is still playing.
  Future<void> say(String text, {bool instruction = false});
  Future<void> stop();
}

/// Everything the flow uses from the platform, replaceable in tests.
class FlowDependencies {
  const FlowDependencies({
    required this.frameSource,
    required this.detector,
    required this.speaker,
    required this.encodeJpeg,
    this.api = _defaultApi,
    this.prepareDocumentPhoto,
  });

  final FrameSource Function(FaceCameraOptions options) frameSource;

  /// Null result means detection is unavailable: steps fall back to a countdown.
  final Future<FaceDetector?> Function() detector;
  final Speaker Function(bool enabled, String locale) speaker;
  final Future<Uint8List> Function(CameraFrame frame) encodeJpeg;
  final ClientApi Function(Uri apiUrl, String token) api;

  /// Turns a [StillCamera] photo into the document photo sent: cropped to the outline
  /// ([outlineAspect] wide for 1 high, in a preview [previewAspect] wide for 1 high), resized,
  /// re-encoded, and checked for blur and glare. Null: the platform's.
  final Future<PreparedDocumentPhoto> Function(Uint8List photo, {required double outlineAspect, double? previewAspect})? prepareDocumentPhoto;

  static ClientApi _defaultApi(Uri apiUrl, String token) => ClientApi(apiUrl, token);
}
