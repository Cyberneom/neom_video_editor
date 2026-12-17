import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pro_video_editor/pro_video_editor.dart';

int _nextWatermarkTask = 0;

Future<Uint8List?> applyOverlayToVideoBytesPlatform({
  required Uint8List videoBytes,
  required Future<Uint8List> Function(int width, int height) buildOverlayPng,
  ValueChanged<double>? onProgress,
}) async {
  if (videoBytes.isEmpty) return null;
  final isSupported = const {
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  }.contains(defaultTargetPlatform);
  if (!isSupported) return null;

  Directory? workDir;
  StreamSubscription<ProgressModel>? progressSub;
  try {
    workDir = await Directory.systemTemp.createTemp('neom-vid-wm-');
    final inputFile = File('${workDir.path}/input.mp4');
    await inputFile.writeAsBytes(videoBytes, flush: true);

    final meta = await ProVideoEditor.instance.getMetadata(
      EditorVideo.file(inputFile.path),
    );
    final width = meta.resolution.width.round();
    final height = meta.resolution.height.round();
    final duration = meta.duration;
    if (width <= 0 || height <= 0 || duration <= Duration.zero) {
      return null;
    }

    // Portrait videos encoded with 90/270 rotation report display dimensions
    // swapped relative to raw pixel buffer in some decoders; keep overlay
    // aligned with the video's visual orientation.
    final isQuarterTurn = meta.rotation == 90 || meta.rotation == 270;
    final visualW = isQuarterTurn ? height : width;
    final visualH = isQuarterTurn ? width : height;

    final overlayPng = await buildOverlayPng(visualW, visualH);
    if (overlayPng.isEmpty) return null;

    final taskId =
        'neom-wm-${DateTime.now().microsecondsSinceEpoch}-${_nextWatermarkTask++}';
    final outputFile = File('${workDir.path}/watermarked.mp4');

    onProgress?.call(0.05);
    progressSub = ProVideoEditor.instance.progressStreamById(taskId).listen(
      (event) {
        if (event.progress.isFinite) {
          onProgress?.call((0.05 + event.progress.clamp(0.0, 1.0) * 0.92));
        }
      },
      onError: (_) {},
    );

    final renderData = VideoRenderData(
      id: taskId,
      videoSegments: [
        VideoSegment(video: EditorVideo.file(inputFile.path)),
      ],
      imageLayers: [
        ImageLayer(
          image: EditorLayerImage.memory(overlayPng),
          startTime: Duration.zero,
          endTime: duration,
        ),
      ],
      enableAudio: true,
      shouldOptimizeForNetworkUse: true,
    );

    await ProVideoEditor.instance.renderVideoToFile(
      outputFile.path,
      renderData,
    );

    if (!await outputFile.exists()) return null;
    final len = await outputFile.length();
    if (len < 12) return null;
    final outBytes = await outputFile.readAsBytes();
    if (String.fromCharCodes(outBytes.sublist(4, 8)) != 'ftyp') {
      return null;
    }
    onProgress?.call(1.0);
    return outBytes;
  } catch (error) {
    debugPrint('VideoWatermarkService fallback (original MP4): $error');
    return null;
  } finally {
    await progressSub?.cancel();
    if (workDir != null) {
      try {
        if (await workDir.exists()) {
          await workDir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }
}
