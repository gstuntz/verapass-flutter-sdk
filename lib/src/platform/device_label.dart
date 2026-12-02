import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// The device model identifier and OS version, e.g. "iPhone12,1; iOS 17.4" or
/// "SM-A515F; Android 13", for error reports: which devices a failure happens on. Not
/// personal data (no name, no identifiers of the person or the phone). Null if unknown.
String? deviceLabel() => _label ??= _read();

String? _label;

String? _read() {
  try {
    final String? model;
    final String? os;
    if (Platform.isIOS) {
      model = _sysctl('hw.machine');
      os = 'iOS ${_version(Platform.operatingSystemVersion) ?? ''}'.trim();
    } else if (Platform.isAndroid) {
      model = _property('ro.product.model');
      os = 'Android ${_property('ro.build.version.release') ?? ''}'.trim();
    } else {
      return null;
    }
    final text = [?model, os].join('; ').replaceAll(RegExp(r'[^A-Za-z0-9 ,._;()-]'), '');
    if (text.isEmpty) return null;
    return text.length > 60 ? text.substring(0, 60) : text;
  } catch (_) {
    return null; // a diagnostic nicety: never worth an error
  }
}

String? _version(String text) => RegExp(r'\d+(\.\d+)+').firstMatch(text)?.group(0);

typedef _SysctlNative = Int32 Function(Pointer<Utf8>, Pointer<Void>, Pointer<Size>, Pointer<Void>, Size);
typedef _Sysctl = int Function(Pointer<Utf8>, Pointer<Void>, Pointer<Size>, Pointer<Void>, int);

/// sysctlbyname(3), e.g. "hw.machine" -> "iPhone12,1".
String? _sysctl(String name) {
  final sysctl = DynamicLibrary.process().lookupFunction<_SysctlNative, _Sysctl>('sysctlbyname');
  final key = name.toNativeUtf8();
  final size = calloc<Size>();
  try {
    if (sysctl(key, nullptr, size, nullptr, 0) != 0 || size.value == 0 || size.value > 256) return null;
    final buffer = calloc<Uint8>(size.value);
    try {
      if (sysctl(key, buffer.cast(), size, nullptr, 0) != 0) return null;
      return buffer.cast<Utf8>().toDartString();
    } finally {
      calloc.free(buffer);
    }
  } finally {
    calloc
      ..free(key)
      ..free(size);
  }
}

typedef _PropertyNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _Property = int Function(Pointer<Utf8>, Pointer<Utf8>);

/// Android's __system_property_get, e.g. "ro.product.model" -> "SM-A515F".
String? _property(String name) {
  final get = DynamicLibrary.open('libc.so').lookupFunction<_PropertyNative, _Property>('__system_property_get');
  final key = name.toNativeUtf8();
  final value = calloc<Uint8>(92); // PROP_VALUE_MAX
  try {
    return get(key, value.cast()) > 0 ? value.cast<Utf8>().toDartString() : null;
  } finally {
    calloc
      ..free(key)
      ..free(value);
  }
}
