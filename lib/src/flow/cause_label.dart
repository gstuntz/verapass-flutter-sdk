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

/// Full error details for debug reports (FaceVerificationOptions.debugReports): the error's
/// message, what it wrapped, and the stack trace as lines. Each string is cut to 300
/// characters and the stack to 40 lines, the most the request log keeps.
Map<String, Object?> debugDetails(Object error, StackTrace? stack) {
  final cause = error is FaceVerificationException ? error.cause : null;
  return {
    'error': _cut('${error.runtimeType}: $error'),
    if (cause != null) 'cause': _cut('${cause.runtimeType}: $cause'),
    if (stack != null) 'stack': stack.toString().split('\n').where((l) => l.trim().isNotEmpty).take(40).map(_cut).toList(),
  };
}

String _cut(String text) => text.length > 300 ? text.substring(0, 300) : text;
