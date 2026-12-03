## 0.5.0

* **ID document capture.** Sessions that check `document` now work: the person chooses a passport or an ID card, photographs it with the back camera inside a document outline (a passport's photo page, or an ID card's front and back), and confirms or retakes each photo before it is sent. A quick on-device check flags blur and glare as a hint. If veraPass can't use a photo (`blurry`, `glare`, `too_small`, `unreadable`, `no_portrait`), the person retakes it with the reason (reported as `document_retake`). The document's photo is the reference for face match. Before 0.5.0 the SDK ignored the `document` check and refused such sessions with `referenceMissing`.
* Document photos are full-resolution stills (the camera's `max` preset, no frame stream; brought down to at most 3200 px), so small print reads well; the whole photo is sent, because a still often shows more than the preview did. Tested on an iPhone 17 Pro: accepted, read and matched. New: `FaceCameraResolution.max`, and the `StillCamera` port (testing library) for fakes.
* New: `FaceCheck.document`, `FaceFailureCode.documentRejected`, `FaceDocumentKind`, and `FaceVerificationOptions.documentKinds` (default passport and ID card; with one kind the choice screen is skipped).
* New messages for the document screens (English, Spanish, French), with English defaults, so custom message sets keep compiling; `copyWith` takes the document texts.

## 0.4.4

* Docs, iOS: TestFlight and App Store builds need **Strip Style: Non-Global Symbols** on the Runner target. Archiving strips all symbols by default, so on-device face detection can't load on any device (TensorFlow Lite is looked up by symbol name); builds run from Xcode aren't affected. See the README's iOS setup.
* Error reports name it: cause `symbols_stripped` instead of `argument_error`, plus a hint in the debug console.
* Error reports now always carry the technical details (error message, what it wrapped, stack trace), with file paths on the device removed. `FaceVerificationOptions.debugReports` is deprecated and has no effect.
* The capture snapshot (each photo's size, orientation and brightness) is sent only when the server rejects the photos or submitting fails, not on every verification.

## 0.4.3

* Fix: when the on-device face detection model couldn't load, the fallback to timed capture threw an `ArgumentError` instead, so the verification failed at start (`serviceUnavailable`, cause `argument_error`) on every attempt. It now falls back as intended and reports `detector_unavailable` with what failed.
* Fix (iPhone 17 family): the front camera's frames and preview were rotated 90 degrees, so no face was ever found. Caused by `camera_avfoundation` 0.11.0+2 and later (flutter/flutter#196204); `camera` is held below 0.12.2, which uses `camera_avfoundation` 0.10.x, until it's fixed.
* New `FaceVerificationOptions.debugReports` (default `false`), for test builds: error reports also carry the full error message, what it wrapped and the stack trace, and a capture snapshot (frame sizes, orientation, brightness of each photo, guided or timed capture) is sent before submitting.

## 0.4.2

* Error reports say what failed underneath (`cause`, e.g. `camera:videoRecordingFailed` or `platform:<code>`: a kind and the plugin's or OS's own code, never the message) and on which device (`device`, e.g. `iPhone12,1; iOS 17.4`: the model identifier and OS version).
* The liveness video can no longer stop a verification: if starting the recording fails in any way, the SDK carries on without the clip (it never affects the result).
* Anything unexpected the camera plugin throws while opening the camera is now reported as `cameraUnavailable` ("The camera couldn't be started") instead of `serviceUnavailable`.

## 0.4.1

* Error reports: when the person sees an error (camera refused, a step timed out, the service couldn't be reached, ...) or closes the verification part-way, the SDK tells veraPass the error code and where it happened (phase, step and pose; short labels only, never messages or images). The session's request log then shows why a session expired with nothing submitted. Sent in the background: it never delays the flow, and a report that fails is dropped. No API changes.

## 0.4.0

* Time limit: the intro says how long the person has ("You have 9 minutes to finish.") and a countdown appears in the last 2 minutes. New `FaceVerificationOptions.timeLimit` (default `true`) turns both off. Either way, an expired session is refused before capture starts and the attempt ends when time runs out. Uses the server's `expires_in`, so a wrong device clock doesn't matter. New messages `timeLimit` and `timeLeft` (English, Spanish, French; optional in custom message sets).

## 0.3.1

* Docs: create a free account at https://app.verapass.app/signup to get an API key.

## 0.3.0

* Liveness video for review: when the session asks for it (`record_video`, set by projects that keep photos and video), the SDK records a short, low-bitrate clip (about 250 kbps) of the head-turn steps and sends it with the photos. It never affects the result, and nothing is recorded otherwise.
* Accepts the new `vpct_` client tokens (and still `fpct_` ones), and refuses the new `vp_live_` API keys like the old `fpk_` ones.

## 0.2.2

* Each verification reports which SDK version and platform completed it, so the dashboard can show where every session was done.

## 0.2.1

* Docs: strictness presets (Standard, Strict, Very strict), what they mean for your users, and how to read a rejection.

## 0.2.0

* Verification checks: sessions verify liveness, face match, or both, as chosen by your server. The SDK captures only what the session needs: no head turns without liveness, and no reference is required without face match.
* New `FaceVerificationOptions.checks` to refuse sessions that skip a check your app expects (`FaceVerificationErrorCode.checksMismatch`).
* `FaceVerificationResult.checks` reports what the session verified.
* `FaceVerificationOptions.liveness` is deprecated; the session's checks decide.
* Homepage is now https://verapass.app/ (create a free account there to get an API key).

## 0.1.0

* Initial release: full-screen and embeddable face verification with on-device guidance, head-turn liveness, spoken instructions, and en/es/fr messages.
