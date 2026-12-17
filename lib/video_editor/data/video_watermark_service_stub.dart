import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueChanged;

Future<Uint8List?> applyOverlayToVideoBytesPlatform({
  required Uint8List videoBytes,
  required Future<Uint8List> Function(int width, int height) buildOverlayPng,
  ValueChanged<double>? onProgress,
}) async => null;
