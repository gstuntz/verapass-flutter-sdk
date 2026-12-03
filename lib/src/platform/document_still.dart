import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../detection/frame.dart';
import '../flow/ports.dart';

/// The longer side a full-resolution photo is brought down to: plenty for small print, small
/// enough to upload quickly (a 48 MP photo would be 20 MB).
const _maxSide = 3200;

/// A full-resolution document photo, ready to send: decoded natively at no more than
/// [_maxSide] (upright, its orientation applied), re-encoded as JPEG and checked for blur and
/// glare, off the UI thread.
///
/// The whole photo is sent, not just the outline: a still photo often shows more than the
/// preview did (on an iPhone 17 Pro, about 1.7 times as wide), so the outline can't be placed
/// on it reliably. At this resolution the card is still large enough to read, and the server's
/// sharpness check passes on it. [outlineAspect] and [previewAspect] are not used.
Future<PreparedDocumentPhoto> prepareDocumentStill(Uint8List photo, {required double outlineAspect, double? previewAspect}) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(photo);
  final codec = await ui.instantiateImageCodecWithSize(
    buffer,
    getTargetSize: (width, height) {
      final longer = width > height ? width : height;
      if (longer <= _maxSide) return ui.TargetImageSize(width: width, height: height);
      final scale = _maxSide / longer;
      return ui.TargetImageSize(width: (width * scale).round(), height: (height * scale).round());
    },
  );
  final image = (await codec.getNextFrame()).image;
  codec.dispose();
  final width = image.width, height = image.height;
  final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  if (rgba == null) throw StateError('The photo could not be decoded');
  return compute(_cropAndEncode, (rgba.buffer.asUint8List(), width, height, outlineAspect, previewAspect));
}

PreparedDocumentPhoto _cropAndEncode((Uint8List, int, int, double, double?) args) {
  final (pixels, width, height, _, _) = args;
  final frame = CameraFrame(width: width, height: height, format: FrameFormat.rgba8888, planes: [FramePlane(pixels, bytesPerRow: width * 4, bytesPerPixel: 4)]);
  // the quick look judges the middle of the photo, where the card is
  return (jpeg: frame.toJpeg(quality: 90), problem: documentPhotoProblem(frame)?.name);
}
