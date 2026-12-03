import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../detection/frame.dart';
import '../errors.dart';
import '../flow/ports.dart';
import '../options.dart';

/// Frames from the device camera via the official `camera` plugin. Video only: no audio,
/// so no microphone permission is ever requested.
///
/// Orientation (the screen is held in portrait during verification):
/// - iOS delivers front-camera frames upright and **mirrored** (the plugin mirrors the
///   capture connection), so they are un-mirrored here.
/// - Android delivers frames in sensor orientation, unmirrored; they are rotated upright by
///   the camera's sensor angle.
/// The optional liveness clip's bitrate and the server's size limit.
const clipBitrate = 250000;
const clipMaxBytes = 3 * 1024 * 1024;

class CameraFrameSource implements FrameSource, StillCamera {
  CameraFrameSource(this.options);

  final FaceCameraOptions options;
  CameraController? _controller;
  bool get _streamsFrames => options.resolution != FaceCameraResolution.max;
  final _frames = StreamController<CameraFrame>.broadcast();
  bool _closed = false;

  @override
  Stream<CameraFrame> get frames => _frames.stream;

  @override
  bool get previewMirrored => _controller?.description.lensDirection == CameraLensDirection.front;

  @override
  double? get previewAspectRatio {
    final value = _controller?.value;
    if (value == null || !value.isInitialized) return null;
    return 1 / value.aspectRatio; // the plugin reports landscape width / height
  }

  @override
  Future<void> open() async {
    final List<CameraDescription> cameras;
    try {
      cameras = await availableCameras();
    } on CameraException catch (e) {
      throw _map(e);
    } on FaceVerificationException {
      rethrow;
    } catch (e) {
      throw _unexpected(e);
    }
    final wanted = options.lens == FaceCameraLens.front ? CameraLensDirection.front : CameraLensDirection.back;
    final description = cameras.where((c) => c.lensDirection == wanted).firstOrNull;
    if (description == null) {
      throw FaceVerificationException(FaceVerificationErrorCode.cameraNotFound, 'No ${options.lens.name} camera on this device');
    }
    final controller = _controller = CameraController(
      description,
      switch (options.resolution) {
        FaceCameraResolution.medium => ResolutionPreset.medium,
        FaceCameraResolution.high => ResolutionPreset.high,
        FaceCameraResolution.veryHigh => ResolutionPreset.veryHigh,
        FaceCameraResolution.max => ResolutionPreset.max,
      },
      enableAudio: false,
      // Only used by the optional liveness clip: ~30 KB per second.
      videoBitrate: clipBitrate,
      imageFormatGroup: Platform.isIOS ? ImageFormatGroup.bgra8888 : ImageFormatGroup.yuv420,
    );
    try {
      await controller.initialize();
      if (_closed) return;
      await controller.lockCaptureOrientation(DeviceOrientation.portraitUp);
      // At max resolution, frames would be full-sensor images many times a second: photos only.
      if (_streamsFrames) await controller.startImageStream(_onImage);
    } on CameraException catch (e) {
      throw _map(e);
    } catch (e) {
      throw _unexpected(e);
    }
  }

  /// Anything else the camera plugin throws: the camera couldn't be started (the report
  /// carries what it was).
  static FaceVerificationException _unexpected(Object e) =>
      FaceVerificationException(FaceVerificationErrorCode.cameraUnavailable, 'Camera failed: $e', e);

  void _onImage(CameraImage image) {
    if (_closed || _frames.isClosed) return;
    final front = _controller?.description.lensDirection == CameraLensDirection.front;
    final sensor = _controller?.description.sensorOrientation ?? 0;
    _frames.add(
      CameraFrame(
        width: image.width,
        height: image.height,
        format: image.format.group == ImageFormatGroup.bgra8888 ? FrameFormat.bgra8888 : FrameFormat.yuv420,
        planes: [for (final p in image.planes) FramePlane(p.bytes, bytesPerRow: p.bytesPerRow, bytesPerPixel: p.bytesPerPixel ?? 1)],
        rotationDegrees: Platform.isIOS ? 0 : sensor,
        mirrored: Platform.isIOS && front,
      ),
    );
  }

  @override
  Future<bool> startClip() async {
    final controller = _controller;
    if (controller == null || _closed || controller.value.isRecordingVideo) return false;
    try {
      // Recording takes over the image stream and keeps delivering frames to _onImage.
      if (controller.value.isStreamingImages) await controller.stopImageStream();
      await controller.startVideoRecording(onAvailable: _onImage);
      return true;
    } catch (e) {
      // The clip is optional: whatever goes wrong, carry on without it.
      debugPrint('[verapass] Liveness clip unavailable: ${e is CameraException ? e.code : e.runtimeType}');
      try {
        if (!controller.value.isStreamingImages && !_closed) await controller.startImageStream(_onImage);
      } on CameraException catch (e) {
        throw _map(e);
      }
      return false;
    }
  }

  @override
  Future<Uint8List?> stopClip() async {
    final controller = _controller;
    if (controller == null || !controller.value.isRecordingVideo) return null;
    try {
      final file = await controller.stopVideoRecording();
      final bytes = await file.readAsBytes();
      unawaited(File(file.path).delete().catchError((Object _) => File(file.path)));
      return bytes.length <= clipMaxBytes ? bytes : null;
    } on Object catch (e) {
      debugPrint('[verapass] Liveness clip failed: $e');
      return null;
    }
  }

  @override
  Future<Uint8List> takePhoto() async {
    final controller = _controller;
    if (controller == null || _closed || !controller.value.isInitialized) {
      throw const FaceVerificationException(FaceVerificationErrorCode.cameraUnavailable, 'The camera is not open');
    }
    try {
      final file = await controller.takePicture();
      final bytes = await file.readAsBytes();
      unawaited(File(file.path).delete().catchError((Object _) => File(file.path)));
      return bytes;
    } on CameraException catch (e) {
      throw _map(e);
    }
  }

  @override
  Widget buildPreview(BuildContext context) {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return const SizedBox.expand();
    return CameraPreview(controller);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final controller = _controller;
    _controller = null;
    try {
      if (controller != null && controller.value.isStreamingImages) await controller.stopImageStream();
    } catch (_) {
      // already stopped
    }
    await controller?.dispose();
    // Not awaited: a broadcast stream's close() never completes once its listener has
    // cancelled, which would freeze the flow right before submitting.
    unawaited(_frames.close());
  }

  static FaceVerificationException _map(CameraException e) => switch (e.code) {
    'CameraAccessDenied' || 'CameraAccessDeniedWithoutPrompt' || 'CameraAccessRestricted' || 'cameraPermission' => FaceVerificationException(FaceVerificationErrorCode.cameraDenied, e.description ?? e.code, e),
    'cameraNotFound' || 'noCamerasAvailable' => FaceVerificationException(FaceVerificationErrorCode.cameraNotFound, e.description ?? e.code, e),
    _ => FaceVerificationException(FaceVerificationErrorCode.cameraUnavailable, '${e.code}: ${e.description}', e),
  };
}
