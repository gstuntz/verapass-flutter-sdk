import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:verapass/src/detection/blaze_face_decoder.dart';
import 'package:verapass/src/api/client_api.dart';
import 'package:verapass/src/detection/frame.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// Raw model outputs for fixture photos, recorded with the reference implementation
/// (LiteRT + MediaPipe's anchor/decoding/NMS rules), and the faces it decoded.
(Float32List, Float32List, List<Map<String, dynamic>>) fixture(String name) {
  final bytes = File('test/fixtures/blaze_$name.bin').readAsBytesSync();
  final floats = bytes.buffer.asFloat32List();
  final regressors = Float32List.fromList(floats.sublist(0, 896 * 16));
  final scores = Float32List.fromList(floats.sublist(896 * 16));
  final expected = (jsonDecode(File('test/fixtures/blaze_$name.json').readAsStringSync()) as List).cast<Map<String, dynamic>>();
  return (regressors, scores, expected);
}

void main() {
  documentPhotoTests();
  group('BlazeFace decoder', () {
    final decoder = BlazeFaceDecoder();

    for (final name in ['frontal', 'left', 'right', 'pair', 'empty']) {
      test('matches the reference decoding: $name', () {
        final (regressors, scores, expected) = fixture(name);
        final faces = decoder.decode(regressors, scores);
        expect(faces, hasLength(expected.length));
        for (final (i, face) in faces.indexed) {
          final want = expected[i];
          final box = (want['box'] as List).cast<num>();
          expect(face.score, closeTo(want['score'] as num, 1e-4));
          expect([face.box.x, face.box.y, face.box.width, face.box.height], [for (final v in box) closeTo(v, 1e-4)]);
          final kp = (want['kp'] as List).cast<List>();
          expect(face.eyeA!.x, closeTo(kp[0][0] as num, 1e-4));
          expect(face.nose!.y, closeTo(kp[2][1] as num, 1e-4));
        }
      });
    }

    test('measures head turns with the server convention (positive = person\'s left)', () {
      double yaw(String name) {
        final (r, s, _) = fixture(name);
        return decoder.decode(r, s).single.yaw!;
      }

      expect(yaw('frontal').abs(), lessThan(0.08));
      expect(yaw('left'), greaterThan(0.28));
      expect(yaw('right'), lessThan(-0.28));
    });
  });

  group('CameraFrame orientation', () {
    // A 3x2 RGB frame with distinct pixels; letters name them as laid out in the raw buffer:
    //   a b c
    //   d e f
    final raw = Uint8List.fromList([for (var i = 1; i <= 6; i++) ...[i * 10, 0, 0]]);
    CameraFrame frame({int rotation = 0, bool mirrored = false}) => CameraFrame(
      width: 3,
      height: 2,
      format: FrameFormat.rgb888,
      planes: [FramePlane(raw, bytesPerRow: 9, bytesPerPixel: 3)],
      rotationDegrees: rotation,
      mirrored: mirrored,
    );

    List<List<int>> upright(CameraFrame f) {
      final image = img.decodeJpg(f.toJpeg(quality: 100))!;
      return [for (var y = 0; y < image.height; y++) [for (var x = 0; x < image.width; x++) (image.getPixel(x, y).r / 10).round()]];
    }

    test('no rotation', () => expect(upright(frame()), [[1, 2, 3], [4, 5, 6]]));
    test('rotates clockwise by the sensor angle (Android 90)', () => expect(upright(frame(rotation: 90)), [[4, 1], [5, 2], [6, 3]]));
    test('rotates clockwise by the sensor angle (Android front camera 270)', () => expect(upright(frame(rotation: 270)), [[3, 6], [2, 5], [1, 4]]));
    test('un-mirrors mirrored frames (iOS front camera)', () => expect(upright(frame(mirrored: true)), [[3, 2, 1], [6, 5, 4]]));

    test('letterboxes into the model input, preserving aspect', () {
      final (input, box) = frame().toModelInput(6);
      expect(box.width, 1.0);
      expect(box.height, closeTo(4 / 6, 1e-9)); // 3x2 -> 6x4 inside 6x6
      expect(box.y, closeTo(1 / 6, 1e-9));
      expect(input[0], -1.0); // padding is black (-1)
      final firstPixelRow = 1; // after one row of padding
      expect(input[(firstPixelRow * 6) * 3], closeTo(10 / 127.5 - 1, 1e-6));
    });
  });

  test('YUV 4:2:0 converts to RGB (white and black)', () {
    // 2x2 luma, 1x1 chroma (neutral): top row white, bottom row black.
    final frame = CameraFrame(
      width: 2,
      height: 2,
      format: FrameFormat.yuv420,
      planes: [
        FramePlane(Uint8List.fromList([255, 255, 0, 0]), bytesPerRow: 2),
        FramePlane(Uint8List.fromList([128]), bytesPerRow: 1),
        FramePlane(Uint8List.fromList([128]), bytesPerRow: 1),
      ],
    );
    final image = img.decodeJpg(frame.toJpeg(quality: 100))!;
    expect(image.getPixel(0, 0).r, greaterThan(240));
    expect(image.getPixel(0, 1).r, lessThan(15));
  });

  test('meanBrightness: black is 0, white is 255, BGRA with row padding', () {
    CameraFrame bgra(int value) {
      // 4x2 pixels, 8 bytes of padding per row (as iOS pads rows).
      final bytes = Uint8List(2 * 24);
      for (var y = 0; y < 2; y++) {
        for (var x = 0; x < 4; x++) {
          bytes.setAll(y * 24 + x * 4, [value, value, value, 255]);
        }
      }
      return CameraFrame(width: 4, height: 2, format: FrameFormat.bgra8888, planes: [FramePlane(bytes, bytesPerRow: 24, bytesPerPixel: 4)]);
    }

    expect(bgra(0).meanBrightness(), 0);
    expect(bgra(255).meanBrightness(), 255);
    expect(bgra(128).meanBrightness(), 128);
  });
}

CameraFrame _gray(int size, int Function(int x, int y) value) {
  final bytes = Uint8List(size * size * 3);
  for (var y = 0; y < size; y++) {
    for (var x = 0; x < size; x++) {
      final v = value(x, y);
      bytes.setAll((y * size + x) * 3, [v, v, v]);
    }
  }
  return CameraFrame(
    width: size,
    height: size,
    format: FrameFormat.rgb888,
    planes: [FramePlane(bytes, bytesPerRow: size * 3, bytesPerPixel: 3)],
  );
}

void documentPhotoTests() {
  group('document photo check', () {
    test('sharp print passes', () {
      // black text strokes on white paper: hard edges everywhere
      expect(documentPhotoProblem(_gray(400, (x, y) => (x ~/ 3 + y ~/ 3).isEven ? 30 : 220)), isNull);
    });
    test('no sharp edges anywhere is blurry', () {
      expect(documentPhotoProblem(_gray(400, (x, y) => 100 + x ~/ 8)), DocumentPhotoProblem.blurry);
    });
    test('a washed-out middle is glare', () {
      expect(documentPhotoProblem(_gray(400, (x, y) => (x > 100 && x < 300) ? 255 : ((x ~/ 3).isEven ? 30 : 220))), DocumentPhotoProblem.glare);
    });
    test('the outline region: what the person framed, plus a margin, inside the frame', () {
      // a 1080x1920 portrait stream shown in the 3:4 preview: its full width is visible
      final card = documentRegion(1080, 1920, 1.586);
      expect(card, const FrameRegion(8, 603, 1064, 713));
      // a wide frame: only the middle 3:4 is visible, and the card stays inside the frame
      final wide = documentRegion(1920, 1080, 1.586);
      expect(wide.left >= 0 && wide.left + wide.width <= 1920, isTrue);
      expect(wide.width, closeTo(1080 * 0.75 * 0.88 * 1.12, 1));
    });
    test('rgba frames read like the others', () {
      final rgba = CameraFrame(width: 1, height: 1, format: FrameFormat.rgba8888, planes: [FramePlane(Uint8List.fromList([10, 20, 30, 255]), bytesPerRow: 4, bytesPerPixel: 4)]);
      final jpeg = img.decodeJpg(rgba.toJpeg(quality: 100))!;
      final p = jpeg.getPixel(0, 0);
      expect((p.r.toInt() - 10).abs() < 6 && (p.g.toInt() - 20).abs() < 6 && (p.b.toInt() - 30).abs() < 6, isTrue);
    });
    test('a cropped photo is encoded at the crop size', () {
      final frame = _gray(400, (x, y) => (x ~/ 3).isEven ? 30 : 220).cropped(const FrameRegion(50, 100, 300, 120));
      final jpeg = img.decodeJpg(frame.toJpeg())!;
      expect((jpeg.width, jpeg.height), (300, 120));
    });
    test('a frame too small to judge gives no hint', () {
      expect(documentPhotoProblem(_gray(4, (x, y) => 0)), isNull);
    });
  });

  group('server retake reasons', () {
    test('422 document:<code> is a retake reason; anything else is not', () {
      expect(documentProblemCode(httpError(422, 'document:blurry')), 'blurry');
      expect(documentProblemCode(httpError(422, 'document:no_portrait')), 'no_portrait');
      expect(documentProblemCode(httpError(422, 'No document: upload the ID document before verifying')), isNull);
      expect(documentProblemCode(httpError(409, 'document:blurry')), isNull);
      expect(documentProblemCode(httpError(422, 'document:<script>')), isNull);
    });
  });
}
