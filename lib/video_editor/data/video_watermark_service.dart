import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueChanged;

import 'video_watermark_service_stub.dart'
    if (dart.library.io) 'video_watermark_service_io.dart';

/// Burns a transparent PNG watermark overlay into an MP4 video on native
/// platforms (Android via Media3, iOS/macOS via AVFoundation + CoreImage)
/// using `pro_video_editor`, returning `null` gracefully when native
/// compositing is unavailable or fails so callers can fall back to the
/// original MP4.
class VideoWatermarkService {
  const VideoWatermarkService._();

  static Future<Uint8List?> applyOverlayToVideoBytes({
    required Uint8List videoBytes,
    required Future<Uint8List> Function(int width, int height) buildOverlayPng,
    ValueChanged<double>? onProgress,
  }) => applyOverlayToVideoBytesPlatform(
    videoBytes: videoBytes,
    buildOverlayPng: buildOverlayPng,
    onProgress: onProgress,
  );
}
