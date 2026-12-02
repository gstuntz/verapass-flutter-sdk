import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/services.dart';

import '../errors.dart';

/// What failed underneath an error, as a short label for error reports: a kind and the
/// plugin's or OS's own error code, e.g. "camera:videoRecordingFailed" or "platform:busy".
/// Never the message (it can hold file paths). Null when there is nothing underneath.
///
/// Types are matched explicitly, not by name: release builds may be obfuscated.
String? causeLabel(Object? cause) {
  final (kind, code) = switch (cause) {
    null => (null, null),
    FaceVerificationException(:final code) => ('sdk', code.name),
    CameraException(:final code) => ('camera', code),
    PlatformException(:final code) => ('platform', code),
    MissingPluginException() => ('missing_plugin', null),
    FileSystemException(:final osError) => ('file', osError?.errorCode.toString()),
    SocketException() => ('socket', null),
    TimeoutException() => ('timeout', null),
    StateError() => ('state_error', null),
    // TensorFlow Lite looked up by name in an app whose symbols were stripped (iOS archive
    // builds with Strip Style "All Symbols"): face detection can't load.
    ArgumentError(:final message) when '$message'.contains('Failed to lookup symbol') => ('symbols_stripped', null),
    RangeError() => ('range_error', null),
    ArgumentError() => ('argument_error', null),
    FormatException() => ('format_error', null),
    UnsupportedError() => ('unsupported', null),
    TypeError() => ('type_error', null),
    NoSuchMethodError() => ('no_such_method', null),
    _ => ('other', null),
  };
  if (kind == null) return null;
  final detail = code?.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
  if (detail == null || detail.isEmpty) return kind;
  return '$kind:${detail.length > 60 ? detail.substring(0, 60) : detail}';
}

/// Full error details for error reports: the error's message, what it wrapped, and the
/// stack trace as lines. File paths on the device are replaced with `[path]`. Each string is
/// cut to 300 characters and the stack to 40 lines, the most the request log keeps.
Map<String, Object?> debugDetails(Object error, StackTrace? stack) {
  final cause = error is FaceVerificationException ? error.cause : null;
  return {
    'error': _clean('${error.runtimeType}: $error'),
    if (cause != null) 'cause': _clean('${cause.runtimeType}: $cause'),
    if (stack != null) 'stack': stack.toString().split('\n').where((l) => l.trim().isNotEmpty).take(40).map(_clean).toList(),
  };
}

/// Absolute file paths and file: URIs (e.g. /var/mobile/Containers/..., file:///data/...):
/// two or more segments after a leading slash. Package URIs (package:verapass/...) stay.
/// URLs (https://host/path) are kept.
final _fileUri = RegExp(r'''file://[^\s'"(),]*''');
final _path = RegExp(r'''(?<![\w.:/])/(?:[^\s/:'"(),]+/)+[^\s/:'"(),]*''');

String _clean(String text) {
  final scrubbed = text.replaceAll(_fileUri, '[path]').replaceAll(_path, '[path]');
  return scrubbed.length > 300 ? scrubbed.substring(0, 300) : scrubbed;
}
