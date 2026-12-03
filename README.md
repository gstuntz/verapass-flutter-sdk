# veraPass (Flutter)

Identity verification for Flutter apps on iOS and Android: ID document capture (passport, or an
ID card front and back), camera, on-device guidance, the head-turn liveness check, spoken
instructions, and the result. It uses the same API and flow as the web SDK.

## Get an API key

To get an API key, create a free account at
[app.verapass.app/signup](https://app.verapass.app/signup). Then create a project, and an API
key under **API keys**. Keep the key on your server: the app
never holds it.

## How it fits together

There's no API key in the app. Anything shipped inside an app can be extracted, so the app only
ever gets a **session client token**.

```
your server ──API key──► POST /api/v1/sessions {checks} (+ /reference)  → client_token (vpct_…)
your app    ──────────► FaceVerification.start(clientTokenProvider: …)   camera, guidance, liveness
your server ──API key──► GET /api/v1/sessions/{id}                       the result you act on
```

## Checks: ID document, liveness, face match

Each session verifies `document` (photograph and check an ID; its photo becomes the reference),
`liveness` (head-turn challenge and anti-spoofing), `face_match` (compare with the reference
photo), or a combination. Your server picks them when
it creates the session (`{"checks": ["liveness"]}`), within what its API key allows (set per
key in the dashboard). Omit `checks` to run every check the key allows. The SDK follows the
session:

| Session checks | What the user does | Reference needed |
|---|---|---|
| `liveness` + `face_match` | Look at the camera, then turn their head as asked | Yes |
| `liveness` | Look at the camera, then turn their head as asked | No |
| `face_match` | One photo looking at the camera | Yes |
| `document` + `liveness` + `face_match` | Photograph their ID, then look at the camera and turn their head | No: the ID's photo is the reference |
| `document` + `face_match` | Photograph their ID, then one photo looking at the camera | No: the ID's photo is the reference |
| `document` | Photograph their ID | No |

The app can't change a session's checks. To make sure it never runs a session weaker than you
expect, set `FaceVerificationOptions(checks: {FaceCheck.liveness, FaceCheck.faceMatch})`: a
session that skips any of them fails with `checksMismatch`.

## Strictness: how sure the check must be

Each project chooses how strict face match and liveness are: **Standard** (default),
**Strict**, or **Very strict** (Dashboard → Projects → your project). Your server can raise
it for one session, for example before a large payout:

```json
{"checks": ["liveness", "face_match"], "match_strictness": "very_strict"}
```

| Level | Face match | Liveness |
|---|---|---|
| Standard | Balanced; recommended for most sign-ups | Stops printed photos and most screen replays |
| Strict | Needs a closer match; more retries with old or low-quality reference photos | Every photo must look clearly live; more retries in poor lighting |
| Very strict | For high-risk actions; noticeably more retries | Rejects anything not unmistakably live; good lighting matters |

Stricter settings reject more impostors and spoofs, and ask more real people to try again.
They can only make checks harder to pass than the defaults, never easier, and can't be
lowered for a session.

**What changes in the SDK:** nothing in the flow. The user takes the same photos; a strict
session is just more likely to end with `not_matched` or `liveness_failed`. The on-screen
messages stay the same (they never reveal scores or thresholds). If many of your users
retry, check the session details in the dashboard: each session shows the strictness and
threshold that decided it. Advise users to face a window or lamp, remove hats and glasses,
and hold still.

## Usage

```dart
import 'package:verapass/verapass.dart';

final result = await FaceVerification.start(
  context,
  apiUrl: Uri.parse('https://api.example.com'),
  // Called for each attempt (so the user can retry). Your server returns a client token.
  clientTokenProvider: () => myBackend.startFaceVerification(),
  options: const FaceVerificationOptions(voice: true),
);
if (result.passed) await myBackend.confirmFaceVerification(result.sessionId); // confirm server-side
```

`start` opens a full-screen verification and completes when the user closes it. It throws
`FaceVerificationException` if they leave without a result: code `cancelled`, or the error they saw
(for example `cameraDenied`).

To place the screen in your own layout or route, embed the view instead:

```dart
FaceVerificationView(
  apiUrl: Uri.parse('https://api.example.com'),
  clientTokenProvider: myBackend.startFaceVerification,
  onResult: (result) {/* each attempt's result, shown to the user */},
  onClose: (outcome) {/* outcome.result or outcome.error; camera and speech already released */},
)
```

One view is one verification. To start a new one in the same place, give it a new `key`
(for example `UniqueKey()`), otherwise Flutter keeps the existing screen.

### Public API

| | |
|---|---|
| `FaceVerification.start(context, apiUrl:, clientToken: \| clientTokenProvider:, options:)` | Full-screen flow. Returns a `FaceVerificationResult`. |
| `FaceVerificationView(...)` | The same screen as a widget, with `onResult`, `onError`, and `onClose`. |
| `FaceVerificationResult` | `sessionId`, `passed`, `status` (`FaceSessionStatus`), `checks` (`Set<FaceCheck>`), `failureCode` (`FaceFailureCode`), `failureFrame`. **Not proof**: confirm on your server. |
| `FaceVerificationException` | `code` (`FaceVerificationErrorCode`), `message`, `retryable`. |
| `FaceVerificationOptions` | See below. |
| `FaceVerificationMessages` | All user-facing text. `.en`, `.es`, `.fr`, or your own (`copyWith`). |

Use `clientToken: 'vpct_…'` for a single session (no retry after a result), or
`clientTokenProvider` to allow retries. An API key (`vp_live_…`) is refused.

### Options

| Option | Default | |
|---|---|---|
| `voice` | `false` | Spoken instructions with the device's own text-to-speech (no network voice service). |
| `instructions` | `true` | Intro screen and on-screen hints. When off, screen readers still announce the hints. |
| `timeLimit` | `true` | Tell the person how long they have ("You have 9 minutes to finish.") and show a countdown in the last 2 minutes. Either way, an expired session is refused before capture starts and the attempt ends when time runs out. |
| `documentKinds` | passport and ID card | `FaceDocumentKind`s the person may use for a `document` check. With one, the choice screen is skipped. |
| `checks` | session's | Checks your app expects (`FaceCheck.document`, `FaceCheck.liveness`, `FaceCheck.faceMatch`). What's captured follows the session; a session missing one fails with `checksMismatch`. |
| `liveness` | `true` | Deprecated: the session's checks decide. `false` is ignored with a debug warning. |
| `language` | `'en'` | `en`, `es`, or `fr` (regional tags like `es-MX` work); others fall back to English. |
| `messages` | | Your own text, replacing the built-in language. |
| `theme` | follows app | `FaceVerificationTheme(brightness:, accentColor:, backgroundColor:, textColor:)`. |
| `camera` | front, 720p | `FaceCameraOptions(lens: front \| back, resolution: medium \| high \| veryHigh)`. |
| `stepTimeout` | 30 s | Time per step before the user is offered a retry. |
| `debugReports` | | Deprecated, no effect: error reports always carry the full details (see **Error reports**). |

## ID document

For sessions that check `document`, the person photographs their ID before the face steps:

1. **Choose the document**, passport or ID card (a national ID card or a driving licence). Skipped
   when your app allows only one: `FaceVerificationOptions(documentKinds: {FaceDocumentKind.idCard})`.
2. **Photograph it** with the back camera, inside a document-shaped outline: a passport's photo page,
   or an ID card's front and then its back. Each is a full-resolution photo (brought down to at most
   3200 px), not a video frame, so small print reads well. On a device without a back camera, the
   front camera is used.
3. **Confirm or retake** each photo. A quick on-device look flags a blurry photo or glare as a hint;
   the person decides.
4. **Upload.** Both sides go in one request. If veraPass can't use a photo (`blurry`, `glare`,
   `too_small`, `unreadable`, `no_portrait`), the person retakes it with the reason, and the SDK
   reports `document_retake` with that code. A refused document (for example expired or
   tampered with) ends the session with `FaceFailureCode.documentRejected`.

What was read from the document never reaches the app: your server reads it with its API key
(`GET /api/v1/sessions/{id}`). Going to the background during the document camera releases it; the
document chosen is kept and its photos are taken again. A session whose document was already read
(a retry after a lost answer) goes straight to the face steps.

## Liveness video (optional)

When the session's `record_video` is true (the project keeps photos and video for review),
the SDK records the head-turn steps as a short, low-bitrate clip (about 250 kbps, using the
`camera` plugin's video recording while it keeps analyzing frames) and sends it with the
photos. It is for people reviewing the session and never affects the result. No audio is
recorded, so no microphone permission is needed; if recording isn't possible on a device,
no clip is sent.

## Platform requirements

| | |
|---|---|
| Flutter / Dart | Flutter 3.44+, Dart 3.12+ |
| iOS | 15.0+ (real device for the camera; the Simulator has no camera) |
| Android | minSdk 24 (Android 7.0+) |

### iOS setup

Add to `ios/Runner/Info.plist`:

```xml
<key>NSCameraUsageDescription</key>
<string>The camera is used to verify your identity with a few photos of your face.</string>
```

The SDK never records audio, so it never asks for the microphone, and
`NSMicrophoneUsageDescription` isn't needed. The camera plugin does contain audio-capture code,
though. If App Store Connect ever reports a missing microphone purpose string (ITMS-90683), add the
key with a truthful description (for example "Not used").

**Required for TestFlight and App Store builds: keep the face-detection symbols.** On-device face
detection (TensorFlow Lite) is looked up by symbol name. Archiving (`flutter build ipa`, or
Product > Archive in Xcode) strips all symbols by default, and then face detection can't load on any
device: the SDK falls back to timed capture, which is less reliable, and reports
`detector_unavailable` with cause `symbols_stripped`. Builds run from Xcode or `flutter run` aren't
stripped, so this only shows up in TestFlight and the App Store. To fix it:

1. In Xcode, select **Runner** (target) > **Build Settings** > **Strip Style**.
2. Change it from **All Symbols** to **Non-Global Symbols**, for every configuration (including
   each flavour's Release and Profile).

Equivalently, add `STRIP_STYLE = "non-global";` to each Runner configuration in
`ios/Runner.xcodeproj/project.pbxproj`. To check an archived build, count the symbols in its
binary; 0 means face detection can't load:

```sh
unzip -o -q build/ios/ipa/*.ipa 'Payload/*.app/*' -d /tmp/ipa
nm -gU /tmp/ipa/Payload/Runner.app/Runner | grep -c TfLiteInterpreter
```

### Android setup

The `camera` plugin declares the camera permission for you. It also declares microphone and
legacy-storage permissions for video recording, which this SDK never does. Remove them in
`android/app/src/main/AndroidManifest.xml`:

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:tools="http://schemas.android.com/tools">
    <uses-permission android:name="android.permission.RECORD_AUDIO" tools:node="remove" />
    <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" tools:node="remove" />
```

**Known issue:** `tflite_flutter` 0.12 sets Java 11 while current Android Gradle Plugin versions
compile Kotlin for 17. Until it's fixed, add this to `android/gradle.properties`:

```
kotlin.jvm.target.validation.mode=warning
```

### Permissions

| Permission | Platform | Asked | Why |
|---|---|---|---|
| Camera | iOS, Android | When the verification opens the camera | Photos of the face |
| Internet | Android (declared) | Never (install-time) | The API |
| Microphone | Neither | Never | Not used (`enableAudio: false`) |
| Storage, location, contacts, … | Neither | Never | Not used |

If the user denies the camera, the screen explains how to enable it in Settings, and
`FaceVerificationErrorCode.cameraDenied` is reported. The system permission prompt doesn't
interrupt the flow.

## Behaviour

- **One step at a time.** Look at the camera, then turn your head one way, look back, and turn
  the other way. Each instruction is shown (and spoken) before capture can start, followed by a
  "Got it" pause.
- **On-device guidance.** MediaPipe's BlazeFace model, the same one the web SDK uses, runs on the
  open-source TensorFlow Lite runtime. Images never leave the device for detection, and nothing is
  sent to Google: no ML Kit, no third-party telemetry. The server re-checks every photo.
- **Photos.** The submitted photos are the exact camera frames that passed guidance, made upright
  and un-mirrored (the server's convention), encoded as JPEG in a background isolate. Nothing is
  stored on the device.
- **Error reports.** When the person sees an error, or closes the verification part-way, the SDK
  tells veraPass what happened, so a session that ended without a result says why. Each report has
  the error code and where it happened, e.g. `{"code": "step_timeout", "phase": "capturing",
  "step": 1, "pose": "turn_left"}`, what failed underneath (`"cause": "camera:videoRecordingFailed"`),
  the device model and OS version (`"device": "iPhone12,1; iOS 17.4"`), and technical details: the
  error message, what it wrapped and the stack trace. File paths on the device are removed from
  them. If the server rejects the photos (for example "no face"), the SDK also sends what it
  captured: each photo's size, orientation and brightness, never the photo. Reports are always on.
  They never contain images, names or device identifiers, and are shown only to veraPass platform
  admins, in the session's request log. They never affect the session, are sent in the background,
  and are dropped if they fail. For App Store privacy details, this is diagnostic data, not linked
  to the user and not used for tracking.
- **Without on-device face detection.** If the face detection model can't load on a device, the
  SDK uses timed capture (each instruction, a 3-2-1 countdown, then the photo) and reports
  `detector_unavailable` with what failed. The server still checks every photo.
- **Lifecycle.** Going to the background releases the camera and pauses. Photos already taken are
  kept, and the interrupted step restarts when the user returns.
- **Speech.** Speech never blocks the flow, even on devices with a missing or unresponsive speech
  engine.
- **Orientation.** The screen is held in portrait while it's open. Your app's settings are restored
  afterwards.

## Package structure

```
lib/
  verapass.dart             public API (everything else is internal)
  testing.dart              test hooks: replace the camera, detector, and speech in tests
  src/
    face_verification.dart  FaceVerification.start
    options.dart, result.dart, errors.dart, l10n/messages.dart
    ui/                     the verification screen (FaceVerificationView)
    flow/                   VerificationController (state machine), ports (interfaces)
    detection/              BlazeFace decoder, camera frame conversion (rotation, mirroring, JPEG)
    guidance/               pose and hint rules, the same as the web SDK
    api/                    client-token API client
    platform/               camera plugin, TensorFlow Lite, text-to-speech implementations
assets/blaze_face_short_range.tflite   (230 KB, Apache 2.0)
example/                    "Demo Bank" app + on-device integration tests
test/                       unit and flow tests (decoder against reference outputs, full flow)
```

## Testing

```bash
flutter test                                    # unit + flow tests
cd example
flutter test integration_test/sdk_test.dart -d <device> \
  --dart-define=DEMO_SERVER=http://10.0.2.2:5181     # Android emulator (iOS simulator: http://localhost:5181)
```

The integration tests run the real SDK on the device against the real API. They use real
TensorFlow Lite detection, speech, and encoding, with recorded frames standing in for the camera.
They need the demo server (`web-sdk/demo/server.mjs`) running on your computer.
