import 'package:flutter/material.dart';

import 'l10n/messages.dart';
import 'result.dart';

/// Which camera to use. The front camera is the default (a selfie flow); the back camera is
/// for an operator verifying someone else.
enum FaceCameraLens { front, back }

/// Capture resolution: [high] (720p) is a good balance of detail and speed on phones.
/// [max] is for ID documents: full-resolution photos, with no frame stream (no guidance).
enum FaceCameraResolution { medium, high, veryHigh, max }

/// Which ID document the person photographs, for sessions that check
/// [FaceCheck.document]: a [passport] (its photo page) or an [idCard] (front and back: a
/// national ID card or a driving licence).
enum FaceDocumentKind { passport, idCard }

class FaceCameraOptions {
  const FaceCameraOptions({this.lens = FaceCameraLens.front, this.resolution = FaceCameraResolution.high});
  final FaceCameraLens lens;
  final FaceCameraResolution resolution;
}

/// Colors of the verification screen. Defaults follow the app's [ThemeData]
/// (light or dark), so the screen matches the host app without configuration.
class FaceVerificationTheme {
  const FaceVerificationTheme({this.brightness, this.accentColor, this.backgroundColor, this.textColor});

  /// Force light or dark; null follows the host app's theme.
  final Brightness? brightness;
  final Color? accentColor;
  final Color? backgroundColor;
  final Color? textColor;
}

class FaceVerificationOptions {
  const FaceVerificationOptions({
    this.voice = false,
    this.instructions = true,
    this.timeLimit = true,
    this.checks,
    @Deprecated('The session\'s checks decide; use `checks` to assert what your app expects') this.liveness = true,
    this.language = 'en',
    this.messages,
    this.theme = const FaceVerificationTheme(),
    this.camera = const FaceCameraOptions(),
    this.stepTimeout = const Duration(seconds: 30),
    this.documentKinds = const {FaceDocumentKind.passport, FaceDocumentKind.idCard},
    @Deprecated('Error reports always carry the full details; this has no effect') this.debugReports = false,
  });

  /// Speak instructions with the device's built-in text-to-speech. No network voice service.
  final bool voice;

  /// Show the intro screen and on-screen hints. Screen readers always get the hints.
  final bool instructions;

  /// Tell the person how long they have (on the intro) and show a countdown in the last 2
  /// minutes. Either way, an expired session is refused before capture starts and the
  /// attempt ends when time runs out (the server would refuse it).
  final bool timeLimit;

  /// The checks your app expects. What is captured follows the session's checks, set by
  /// your server when it creates the session; this can't change them, but the SDK refuses
  /// ([FaceVerificationErrorCode.checksMismatch]) a session that skips any check listed here.
  /// Null (default) accepts the session's checks.
  final Set<FaceCheck>? checks;

  /// Deprecated: what is captured follows the session's checks. `false` is ignored (with a
  /// debug warning) for sessions that check liveness.
  @Deprecated('The session\'s checks decide; use `checks` to assert what your app expects')
  final bool liveness;

  /// "en", "es", or "fr" (regional tags like "es-MX" work). Others fall back to English.
  final String language;

  /// Your own text, replacing the built-in messages for [language].
  final FaceVerificationMessages? messages;

  final FaceVerificationTheme theme;
  final FaceCameraOptions camera;

  /// Time allowed for each step before the user is offered a retry.
  final Duration stepTimeout;

  /// The ID documents the person may use, for sessions that check [FaceCheck.document].
  /// With more than one, they choose; with one, that choice is skipped (for example
  /// `{FaceDocumentKind.idCard}` for a national ID card only). Must not be empty.
  final Set<FaceDocumentKind> documentKinds;

  /// Deprecated and ignored: error reports always carry the full details (see the README's
  /// "Error reports").
  @Deprecated('Error reports always carry the full details; this has no effect')
  final bool debugReports;

  FaceVerificationMessages get resolvedMessages => messages ?? FaceVerificationMessages.forLanguage(language);
}
