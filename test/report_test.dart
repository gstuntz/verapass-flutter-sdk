import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:verapass/src/flow/cause_label.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:verapass/src/api/client_api.dart';
import 'package:verapass/src/errors.dart';

const _token = 'vpct_test';

void main() {
  test('error codes go on the wire in snake_case', () {
    expect(snakeCase(FaceVerificationErrorCode.stepTimeout.name), 'step_timeout');
    expect(snakeCase(FaceVerificationErrorCode.cancelled.name), 'cancelled');
    expect(snakeCase('turnLeft'), 'turn_left');
  });

  test('a report is a small JSON body to .../events with the client token', () async {
    final sent = Completer<http.Request>();
    final api = ClientApi(Uri.parse('https://api.example/'), _token, client: MockClient((request) async {
      sent.complete(request);
      return http.Response('', 204);
    }));

    api.reportEvent('step_timeout', phase: 'capturing', step: 1, pose: 'turn_left', retryable: true);
    final request = await sent.future;

    expect(request.method, 'POST');
    expect(request.url.toString(), 'https://api.example/api/v1/client/session/events');
    expect(request.headers['X-Client-Token'], _token);
    expect(jsonDecode(request.body), {
      'code': 'step_timeout', 'phase': 'capturing', 'step': 1, 'pose': 'turn_left', 'retryable': true, 'client': clientLabel(),
    });
  });

  test('a report that fails is dropped quietly', () async {
    final done = Completer<void>();
    final api = ClientApi(Uri.parse('https://api.example'), _token, client: MockClient((request) async {
      scheduleMicrotask(done.complete);
      throw http.ClientException('offline');
    }));
    api.reportEvent('network_error');
    await done.future;
    await pumpEventQueue();
    api.close(); // nothing thrown, nothing pending
  });

  test('closing waits for reports still being sent, then refuses new ones', () async {
    final release = Completer<void>();
    var delivered = 0;
    final api = ClientApi(Uri.parse('https://api.example'), _token, client: MockClient((request) async {
      await release.future;
      delivered++;
      return http.Response('', 204);
    }));

    api.reportEvent('cancelled');
    api.close();
    api.reportEvent('step_timeout'); // after close: not sent
    release.complete();
    await pumpEventQueue();

    expect(delivered, 1);
  });

  test('causes are labels: kind and the plugin or OS code, never the message', () {
    expect(causeLabel(null), isNull);
    expect(causeLabel(CameraException('videoRecordingFailed', '/var/mobile/x.mov')), 'camera:videoRecordingFailed');
    expect(causeLabel(PlatformException(code: 'busy', message: 'secret path')), 'platform:busy');
    expect(causeLabel(StateError('Bad state: /private/x')), 'state_error');
    expect(causeLabel(const FileSystemException('x', '/p', OSError('No space', 28))), 'file:28');
    expect(causeLabel(PlatformException(code: 'a b/c')), 'platform:a_b_c');
    expect(causeLabel(Exception('anything')), 'other');
    // iOS archive builds that stripped TensorFlow Lite's symbols (Strip Style "All Symbols")
    expect(
      causeLabel(ArgumentError("Failed to lookup symbol 'TfLiteInterpreterOptionsCreate': dlsym(RTLD_DEFAULT, x): symbol not found")),
      'symbols_stripped',
    );
    expect(causeLabel(ArgumentError('something else')), 'argument_error');
    expect(causeLabel(RangeError('out of range')), 'range_error');
  });

  test('a report can carry the cause', () async {
    final sent = Completer<http.Request>();
    final api = ClientApi(Uri.parse('https://api.example'), _token, client: MockClient((request) async {
      sent.complete(request);
      return http.Response('', 204);
    }));
    api.reportEvent('service_unavailable', phase: 'starting', cause: 'camera:videoRecordingFailed');
    expect(jsonDecode((await sent.future).body), containsPair('cause', 'camera:videoRecordingFailed'));
  });
}
