import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../data/video_craft_export_control.dart';
import '../data/video_craft_exporter_factory.dart';
import '../data/video_craft_preview_backend.dart';
import '../data/video_craft_trim_exporter.dart';
import '../domain/video_craft_recipe.dart';
import '../domain/video_craft_source.dart';
import '../rendering/video_craft_title_renderer.dart';
import 'video_craft_controller.dart';

/// Intuitive title appearance presets compiled directly into
/// [VideoCraftRecipe.opacityKeys], so preview and rendered MP4 match 1:1.
enum SimpleVideoTitleAnimation {
  always,
  fadeIn,
  fadeInOut,
  introOnly,
}

enum _SimpleVideoTool { trim, title }

/// Minimalist smartphone-first video editor built on top of the exact same
/// [VideoCraftController], [VideoCraftPreviewBackend], and MP4 exporter as
/// [VideoCraftWorkspace].
///
/// Offers thumb-friendly trimming (dual-handle slider + quick "Desde aquí" /
/// "Hasta aquí"), optional title overlay with simple fade presets, live
/// preview, and a 1-tap switch to the full studio workspace ([onOpenAdvanced]).
class SimpleVideoEditorView extends StatefulWidget {
  const SimpleVideoEditorView({
    super.key,
    required this.source,
    required this.onExportVideo,
    this.controller,
    this.previewBackend,
    this.trimExporter,
    this.maxClipDuration,
    this.showHeader = true,
    this.title = 'Editar vídeo',
    this.doneLabel = 'Listo',
    this.advancedLabel = 'Avanzado',
    this.onOpenAdvanced,
    this.onClose,
  });

  final VideoCraftSource source;
  final Future<void> Function(Uint8List bytes) onExportVideo;
  final VideoCraftController? controller;
  final VideoCraftPreviewBackend? previewBackend;
  final VideoCraftTrimExporter? trimExporter;

  /// Optional maximum selection length (e.g. 60 seconds for social posts).
  final Duration? maxClipDuration;

  /// When true, renders a self-contained [Scaffold] with a clean single
  /// [AppBar] (close, title, undo, optional [advancedLabel], and [doneLabel]).
  final bool showHeader;
  final String title;
  final String doneLabel;
  final String advancedLabel;
  final VoidCallback? onOpenAdvanced;
  final VoidCallback? onClose;

  /// Generates validated [VideoCraftRecipe.opacityKeys] for [preset] within
  /// [recipe]'s current trim interval `[inFrame, outFrame)`.
  static Map<int, double> buildTitleOpacityKeys(
    VideoCraftRecipe recipe,
    SimpleVideoTitleAnimation preset,
  ) {
    final start = recipe.inFrame.clamp(0, recipe.frameCount - 1);
    final last = (recipe.outFrame - 1).clamp(start, recipe.frameCount - 1);
    final span = last - start;
    final fps = recipe.frameRate.framesPerSecond;
    final fadeFrames = (fps * 0.8).round().clamp(1, math.max(1, span ~/ 3));

    switch (preset) {
      case SimpleVideoTitleAnimation.always:
        return const {0: 1.0};
      case SimpleVideoTitleAnimation.fadeIn:
        if (span < 2) return {start: 1.0};
        final int inEnd = (start + fadeFrames).clamp(start + 1, last).toInt();
        return {start: 0.0, inEnd: 1.0};
      case SimpleVideoTitleAnimation.fadeInOut:
        if (span < 3) return {start: 0.0, last: 1.0};
        final int inEnd =
            (start + fadeFrames).clamp(start + 1, last - 1).toInt();
        final int outStart = (last - fadeFrames).clamp(inEnd, last - 1).toInt();
        return {start: 0.0, inEnd: 1.0, outStart: 1.0, last: 0.0};
      case SimpleVideoTitleAnimation.introOnly:
        final introTarget = start + (fps * 3.0).round();
        final int introEnd = introTarget.clamp(start + 1, last).toInt();
        if (introEnd - start < 3) {
          return buildTitleOpacityKeys(
            recipe,
            SimpleVideoTitleAnimation.fadeInOut,
          );
        }
        final halfFade = math.max(1, fadeFrames ~/ 2);
        final int inEnd =
            (start + halfFade).clamp(start + 1, introEnd - 1).toInt();
        final int holdEnd =
            (introEnd - halfFade).clamp(inEnd, introEnd - 1).toInt();
        return {start: 0.0, inEnd: 1.0, holdEnd: 1.0, introEnd: 0.0};
    }
  }

  @override
  State<SimpleVideoEditorView> createState() => _SimpleVideoEditorViewState();
}

class _SimpleVideoEditorViewState extends State<SimpleVideoEditorView> {
  late VideoCraftController _controller;
  late VideoCraftPreviewBackend _preview;
  late final VideoCraftTrimExporter _defaultExporter =
      createVideoCraftTrimExporter();

  final TextEditingController _titleController = TextEditingController();
  _SimpleVideoTool _activeTool = _SimpleVideoTool.trim;
  SimpleVideoTitleAnimation? _selectedAnimation = SimpleVideoTitleAnimation.always;

  bool _busy = false;
  bool _seeking = false;
  bool _stopping = false;
  int _generation = 0;
  int _seekRevision = 0;
  int _playRevision = 0;
  Future<void> _seekChain = Future<void>.value();

  RangeValues? _trimDraft;
  double? _exportProgress;
  VideoCraftExportCancellation? _exportCancellation;
  String? _statusMessage;
  bool _isError = false;
  String _lastSyncedTitle = '';

  VideoCraftTrimExporter get _exporter =>
      widget.trimExporter ?? _defaultExporter;

  @override
  void initState() {
    super.initState();
    _bind();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_openSource(widget.source));
    });
  }

  void _bind() {
    _controller = widget.controller ?? VideoCraftController();
    _preview = widget.previewBackend ?? VideoPlayerCraftBackend();
    _controller.attachPause(() async {
      ++_playRevision;
      await _preview.pause();
    });
    _controller.addListener(_onControllerChanged);
    _preview.addListener(_onPreviewChanged);
    _syncFromRecipe(_controller.recipe);
  }

  void _unbind(SimpleVideoEditorView previous) {
    _controller.removeListener(_onControllerChanged);
    _controller.attachPause(null);
    _preview.removeListener(_onPreviewChanged);
    if (previous.controller == null) _controller.dispose();
    if (previous.previewBackend == null) {
      _preview.dispose();
    } else {
      final preview = _preview;
      scheduleMicrotask(() {
        preview.pause().catchError((Object _) {});
      });
    }
  }

  @override
  void didUpdateWidget(covariant SimpleVideoEditorView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.previewBackend != widget.previewBackend) {
      _cancelExport();
      ++_generation;
      ++_seekRevision;
      ++_playRevision;
      _busy = false;
      _seeking = false;
      _stopping = false;
      _seekChain = Future<void>.value();
      _unbind(oldWidget);
      _bind();
      unawaited(_openSource(widget.source));
    } else if (oldWidget.source != widget.source) {
      unawaited(_openSource(widget.source));
    }
  }

  @override
  void dispose() {
    _cancelExport();
    ++_generation;
    ++_seekRevision;
    _unbind(widget);
    _titleController.dispose();
    super.dispose();
  }

  void _syncFromRecipe(VideoCraftRecipe? recipe) {
    if (recipe == null) return;
    if (recipe.title != _lastSyncedTitle) {
      _lastSyncedTitle = recipe.title;
      if (_titleController.text != recipe.title) {
        _titleController.text = recipe.title;
      }
    }
    _selectedAnimation = _inferAnimationPreset(recipe);
  }

  static SimpleVideoTitleAnimation? _inferAnimationPreset(
    VideoCraftRecipe recipe,
  ) {
    final keys = recipe.opacityKeys;
    if (keys.isEmpty ||
        (keys.length == 1 && (keys.values.first - 1.0).abs() < 0.01)) {
      return SimpleVideoTitleAnimation.always;
    }
    final sorted = keys.entries.toList()..sort((a, b) => a.key.compareTo(b.key));
    if (sorted.length == 2 &&
        sorted.first.value < 0.05 &&
        sorted.last.value > 0.95) {
      return SimpleVideoTitleAnimation.fadeIn;
    }
    if (sorted.length == 4 &&
        sorted.first.value < 0.05 &&
        sorted[1].value > 0.95 &&
        sorted[2].value > 0.95 &&
        sorted.last.value < 0.05) {
      final lastFrame = recipe.outFrame - 1;
      return (lastFrame - sorted.last.key).abs() <= 2
          ? SimpleVideoTitleAnimation.fadeInOut
          : SimpleVideoTitleAnimation.introOnly;
    }
    return null;
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _syncFromRecipe(_controller.recipe);
    setState(() {});
  }

  void _onPreviewChanged() {
    if (!mounted || _busy) return;
    if (!_seeking) _controller.setPosition(_preview.position);
    final recipe = _controller.recipe;
    if (!_stopping &&
        _preview.isPlaying &&
        recipe != null &&
        _preview.position >= recipe.timeAtFrame(recipe.outFrame)) {
      _stopping = true;
      final generation = _generation;
      final preview = _preview;
      unawaited(
        Future<void>(() async {
          try {
            await preview.pause();
            if (!mounted ||
                generation != _generation ||
                preview != _preview ||
                !identical(recipe, _controller.recipe)) {
              return;
            }
            await _seekFrame(recipe.inFrame);
          } finally {
            _stopping = false;
          }
        }),
      );
    }
    setState(() {});
  }

  Future<void> _openSource(VideoCraftSource source) async {
    _cancelExport();
    final generation = ++_generation;
    ++_seekRevision;
    ++_playRevision;
    _seeking = false;
    _seekChain = Future<void>.value();
    setState(() {
      _busy = true;
      _statusMessage = null;
      _isError = false;
    });
    try {
      await _preview.open(source);
      if (!mounted || generation != _generation) return;

      final existing = _controller.recipe;
      final canPreserve = existing != null &&
          existing.sourceName == source.name &&
          (_preview.duration - existing.duration).inMilliseconds.abs() <= 500;

      if (canPreserve) {
        _syncFromRecipe(existing);
        await _preview.seek(_controller.position);
      } else {
        _controller.attachMedia(
          name: source.name,
          duration: _preview.duration,
          frameRate: source.frameRate,
        );
        final attached = _controller.recipe;
        if (attached != null) {
          final maxOut = _maxOutFrameFor(attached, attached.inFrame);
          final clampedOut = math.min(attached.outFrame, maxOut);
          _controller.restoreProject(
            attached.copyWith(
              title: '',
              inFrame: 0,
              outFrame: clampedOut,
            ),
            frame: 0,
          );
          _syncFromRecipe(_controller.recipe);
        }
      }
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _statusMessage = 'No se pudo abrir el vídeo: $error';
          _isError = true;
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _busy = false);
      }
    }
  }

  int _minSpanFrames(VideoCraftRecipe r) {
    final oneSec = r.frameRate.framesPerSecond.round();
    return math.min(r.frameCount, math.max(1, oneSec));
  }

  int _maxSpanFrames(VideoCraftRecipe r) {
    final limit = widget.maxClipDuration;
    if (limit == null || r.duration <= limit) return r.frameCount;
    final frames =
        (limit.inMicroseconds * r.frameRate.framesPerSecond / 1000000).floor();
    return frames.clamp(_minSpanFrames(r), r.frameCount);
  }

  int _maxOutFrameFor(VideoCraftRecipe r, int inFrame) =>
      math.min(r.frameCount, inFrame + _maxSpanFrames(r));

  Future<void> _seekFrame(int frame, {bool cancelPlay = true}) async {
    if (cancelPlay) ++_playRevision;
    final r = _controller.recipe;
    if (r == null) return;
    final revision = ++_seekRevision;
    final generation = _generation;
    final target = frame.clamp(0, r.frameCount - 1);
    _controller.setFrame(target);
    _seeking = true;
    _seekChain = _seekChain.catchError((Object _) {}).then((_) async {
      if (!mounted || generation != _generation || revision != _seekRevision) {
        return;
      }
      await _preview.pause();
      if (!mounted || generation != _generation || revision != _seekRevision) {
        return;
      }
      await _preview.seek(r.timeAtFrame(target));
    });
    try {
      await _seekChain;
    } finally {
      if (mounted && revision == _seekRevision) {
        setState(() => _seeking = false);
      }
    }
  }

  Future<void> _togglePlay() async {
    final r = _controller.recipe;
    if (r == null || !_preview.isReady || _busy) return;
    final playRevision = ++_playRevision;
    final generation = _generation;
    if (_preview.isPlaying) {
      await _preview.pause();
      return;
    }
    if (_controller.frame < r.inFrame || _controller.frame >= r.outFrame - 1) {
      await _seekFrame(r.inFrame, cancelPlay: false);
    }
    await _seekChain;
    if (!mounted ||
        generation != _generation ||
        playRevision != _playRevision) {
      return;
    }
    await _preview.play();
  }

  RangeValues _normalizeTrim(
    VideoCraftRecipe r,
    RangeValues previous,
    RangeValues raw,
  ) {
    final minSpan = _minSpanFrames(r);
    final maxSpan = _maxSpanFrames(r);
    final startMoved = (raw.start - previous.start).abs() >=
        (raw.end - previous.end).abs();

    var start = raw.start.round().clamp(0, r.frameCount - minSpan);
    var end = raw.end.round().clamp(minSpan, r.frameCount);

    if (end - start < minSpan) {
      if (startMoved) {
        start = (end - minSpan).clamp(0, r.frameCount - minSpan);
      } else {
        end = (start + minSpan).clamp(minSpan, r.frameCount);
      }
    }
    if (end - start > maxSpan) {
      if (startMoved) {
        end = (start + maxSpan).clamp(minSpan, r.frameCount);
      } else {
        start = (end - maxSpan).clamp(0, r.frameCount - minSpan);
      }
    }
    return RangeValues(start.toDouble(), end.toDouble());
  }

  void _applyTrimCommit(VideoCraftRecipe r, int start, int end) {
    _controller.setTrim(start, end);
    final updated = _controller.recipe;
    if (updated != null &&
        _selectedAnimation != null &&
        _selectedAnimation != SimpleVideoTitleAnimation.always &&
        updated.title.trim().isNotEmpty) {
      _applyAnimationPreset(_selectedAnimation!, recipeOverride: updated);
    }
    if (_controller.frame < start) {
      unawaited(_seekFrame(start));
    } else if (_controller.frame >= end) {
      unawaited(_seekFrame((end - 1).clamp(0, r.frameCount - 1)));
    }
  }

  void _setStartAtPlayhead(VideoCraftRecipe r) {
    final minSpan = _minSpanFrames(r);
    final maxSpan = _maxSpanFrames(r);
    final start = _controller.frame.clamp(0, r.frameCount - minSpan);
    var end = r.outFrame;
    if (end - start < minSpan) {
      end = (start + minSpan).clamp(minSpan, r.frameCount);
    } else if (end - start > maxSpan) {
      end = (start + maxSpan).clamp(minSpan, r.frameCount);
    }
    _applyTrimCommit(r, start, end);
  }

  void _setEndAtPlayhead(VideoCraftRecipe r) {
    final minSpan = _minSpanFrames(r);
    final maxSpan = _maxSpanFrames(r);
    final end = (_controller.frame + 1).clamp(minSpan, r.frameCount);
    var start = r.inFrame;
    if (end - start < minSpan) {
      start = (end - minSpan).clamp(0, r.frameCount - minSpan);
    } else if (end - start > maxSpan) {
      start = (end - maxSpan).clamp(0, r.frameCount - minSpan);
    }
    _applyTrimCommit(r, start, end);
  }

  void _resetTrim(VideoCraftRecipe r) {
    final end = _maxOutFrameFor(r, 0);
    _applyTrimCommit(r, 0, end);
    unawaited(_seekFrame(0));
  }

  void _applyTitle(String text) {
    final r = _controller.recipe;
    if (r == null) return;
    _lastSyncedTitle = text;
    _controller.setTitle(text);
    final updated = _controller.recipe;
    if (updated != null &&
        text.trim().isNotEmpty &&
        _selectedAnimation != null &&
        _selectedAnimation != SimpleVideoTitleAnimation.always) {
      _applyAnimationPreset(_selectedAnimation!, recipeOverride: updated);
    }
  }

  void _applyAnimationPreset(
    SimpleVideoTitleAnimation preset, {
    VideoCraftRecipe? recipeOverride,
  }) {
    final r = recipeOverride ?? _controller.recipe;
    if (r == null) return;
    final keys = SimpleVideoEditorView.buildTitleOpacityKeys(r, preset);
    _selectedAnimation = preset;
    final next = r.copyWith(opacityKeys: keys);
    // Commit via controller's JSON loader so undo history stays clean and intact.
    _controller.loadRecipe(next.encode());
    setState(() {});
  }

  void _cancelExport() {
    if (_exportCancellation != null) _busy = false;
    _exportCancellation?.cancel();
    _exportCancellation = null;
    _exportProgress = null;
  }

  Future<void> _exportAndUse() async {
    final recipe = _controller.recipe;
    if (recipe == null || _busy) return;
    if (!_exporter.isSupported) {
      setState(() {
        _statusMessage =
            'La exportación MP4 no está disponible en este dispositivo.';
        _isError = true;
      });
      return;
    }

    final clipDuration =
        recipe.timeAtFrame(recipe.outFrame) - recipe.timeAtFrame(recipe.inFrame);
    if (widget.maxClipDuration != null &&
        clipDuration > widget.maxClipDuration!) {
      final maxSec = widget.maxClipDuration!.inSeconds;
      setState(() {
        _statusMessage =
            'Recorta el vídeo a $maxSec segundos o menos antes de usarlo.';
        _isError = true;
      });
      return;
    }

    final generation = _generation;
    final cancellation = VideoCraftExportCancellation();
    bool isCurrent() =>
        mounted &&
        generation == _generation &&
        identical(cancellation, _exportCancellation);

    setState(() {
      _busy = true;
      _statusMessage = null;
      _isError = false;
      _exportProgress = null;
      _exportCancellation = cancellation;
    });

    try {
      await _controller.pause();
      if (!isCurrent() || cancellation.isCancelled) return;

      final exporter = _exporter;
      final Uint8List bytes = exporter is VideoCraftControlledExporter
          ? await exporter.exportWithOptions(
              widget.source,
              recipe,
              cancellation: cancellation,
              onProgress: (progress) {
                if (isCurrent() && !cancellation.isCancelled) {
                  setState(() => _exportProgress = progress.clamp(0.0, 1.0));
                }
              },
            )
          : await exporter.exportTrim(widget.source, recipe);

      if (!isCurrent() || cancellation.isCancelled) return;
      await widget.onExportVideo(bytes);
    } catch (error) {
      if (isCurrent()) {
        setState(() {
          _statusMessage = cancellation.isCancelled
              ? 'Exportación cancelada.'
              : error.toString();
          _isError = !cancellation.isCancelled;
        });
      }
    } finally {
      if (isCurrent()) {
        setState(() {
          _exportCancellation = null;
          _exportProgress = null;
          _busy = false;
        });
      }
    }
  }

  static String _formatDuration(Duration d) {
    final totalSeconds = d.inSeconds.clamp(0, 359999);
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final recipe = _controller.recipe;
    final ready = recipe != null && _preview.isReady && !_busy;

    final content = ColoredBox(
      color: const Color(0xFF0C0C0E),
      child: Stack(
        children: [
          Column(
            children: [
              if (!widget.showHeader) _buildInlineHeader(context, ready),
              if (_statusMessage != null) _buildStatusBanner(context),
              Expanded(child: _buildPreviewStage(context, recipe, ready)),
              _buildBottomDock(context, recipe, ready),
            ],
          ),
          if (_exportCancellation != null) _buildExportOverlay(context),
        ],
      ),
    );

    if (!widget.showHeader) return content;

    return Scaffold(
      backgroundColor: const Color(0xFF0C0C0E),
      appBar: AppBar(
        backgroundColor: const Color(0xFF141418),
        foregroundColor: Colors.white,
        elevation: 0,
        titleSpacing: 0,
        leading: IconButton(
          key: const Key('simple-video-close'),
          icon: const Icon(Icons.close),
          tooltip: 'Cerrar',
          onPressed: _busy
              ? null
              : (widget.onClose ?? () => Navigator.maybePop(context)),
        ),
        title: Text(
          widget.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        actions: _buildHeaderActions(context, ready),
      ),
      body: content,
    );
  }

  List<Widget> _buildHeaderActions(BuildContext context, bool ready) {
    return [
      if (_controller.canUndo)
        IconButton(
          key: const Key('simple-video-undo'),
          tooltip: 'Deshacer',
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 36, height: 36),
          onPressed: ready ? _controller.undo : null,
          icon: const Icon(Icons.undo_rounded, size: 20),
        ),
      if (widget.onOpenAdvanced != null)
        TextButton.icon(
          key: const Key('simple-video-open-advanced'),
          onPressed: _busy
              ? null
              : () {
                  unawaited(_controller.pause());
                  widget.onOpenAdvanced!();
                },
          style: TextButton.styleFrom(
            foregroundColor: Colors.white70,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            minimumSize: const Size(0, 34),
            visualDensity: VisualDensity.compact,
          ),
          icon: const Icon(Icons.tune_rounded, size: 16),
          label: Text(
            widget.advancedLabel,
            style: const TextStyle(fontSize: 12),
          ),
        ),
      Padding(
        padding: const EdgeInsets.only(right: 8, left: 2),
        child: FilledButton(
          key: const Key('simple-video-done'),
          onPressed: ready && _exporter.isSupported ? _exportAndUse : null,
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 0),
            minimumSize: const Size(0, 34),
            visualDensity: VisualDensity.compact,
          ),
          child: Text(
            widget.doneLabel,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    ];
  }

  Widget _buildInlineHeader(BuildContext context, bool ready) {
    return Container(
      color: const Color(0xFF141418),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(
        children: [
          Text(
            widget.title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          ..._buildHeaderActions(context, ready),
        ],
      ),
    );
  }

  Widget _buildStatusBanner(BuildContext context) {
    return Container(
      width: double.infinity,
      color: _isError
          ? Colors.redAccent.withValues(alpha: 0.2)
          : Colors.white.withValues(alpha: 0.08),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        children: [
          Icon(
            _isError ? Icons.error_outline : Icons.info_outline,
            size: 16,
            color: _isError ? Colors.redAccent : Colors.white70,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _statusMessage!,
              key: const Key('simple-video-status'),
              style: const TextStyle(color: Colors.white, fontSize: 12.5),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 16, color: Colors.white60),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 24, height: 24),
            onPressed: () => setState(() => _statusMessage = null),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewStage(
    BuildContext context,
    VideoCraftRecipe? r,
    bool ready,
  ) {
    if (r == null || !_preview.isReady) {
      return const Center(
        child: CircularProgressIndicator(color: Colors.white70, strokeWidth: 2),
      );
    }

    final currentValues = _trimDraft ??
        RangeValues(r.inFrame.toDouble(), r.outFrame.toDouble());
    final startFrame = currentValues.start.round().clamp(0, r.frameCount - 1);
    final endFrame = currentValues.end.round().clamp(1, r.frameCount);
    final clipDur = r.timeAtFrame(endFrame) - r.timeAtFrame(startFrame);
    final playPos = r.timeAtFrame(_controller.frame);

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: GestureDetector(
                key: const Key('simple-video-preview-tap'),
                onTap: ready ? _togglePlay : null,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: AspectRatio(
                    aspectRatio: _preview.aspectRatio > 0
                        ? _preview.aspectRatio
                        : 16 / 9,
                    child: ColoredBox(
                      color: Colors.black,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          _preview.buildView(context),
                          IgnorePointer(
                            child: Opacity(
                              key: const Key('simple-video-title-opacity'),
                              opacity: _controller.opacity,
                              child: CustomPaint(
                                key: const Key('simple-video-title-overlay'),
                                painter: VideoCraftTitlePainter(title: r.title),
                              ),
                            ),
                          ),
                          AnimatedOpacity(
                            opacity: _preview.isPlaying ? 0.0 : 1.0,
                            duration: const Duration(milliseconds: 180),
                            child: Center(
                              child: Container(
                                width: 56,
                                height: 56,
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.55),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white24,
                                    width: 1,
                                  ),
                                ),
                                child: const Icon(
                                  Icons.play_arrow_rounded,
                                  color: Colors.white,
                                  size: 34,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  '${_formatDuration(playPos)} / ${_formatDuration(r.duration)}',
                  key: const Key('simple-video-time-readout'),
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: Theme.of(context)
                      .colorScheme
                      .primary
                      .withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  widget.maxClipDuration != null
                      ? 'Clip: ${_formatDuration(clipDur)} (máx ${_formatDuration(widget.maxClipDuration!)})'
                      : 'Clip: ${_formatDuration(clipDur)}',
                  key: const Key('simple-video-clip-duration'),
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.primaryContainer,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBottomDock(
    BuildContext context,
    VideoCraftRecipe? r,
    bool ready,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF16161B),
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        border: Border(top: BorderSide(color: Colors.white12)),
      ),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.44,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (r != null)
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                    child: _activeTool == _SimpleVideoTool.trim
                        ? _buildTrimControls(context, r, ready)
                        : _buildTitleControls(context, r, ready),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: _ToolTabButton(
                        key: const Key('simple-video-tab-trim'),
                        icon: Icons.content_cut_rounded,
                        label: 'Recortar',
                        selected: _activeTool == _SimpleVideoTool.trim,
                        accent: colorScheme.primary,
                        onTap: () =>
                            setState(() => _activeTool = _SimpleVideoTool.trim),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _ToolTabButton(
                        key: const Key('simple-video-tab-title'),
                        icon: Icons.title_rounded,
                        label: 'Texto',
                        badge: (r?.title.trim().isNotEmpty ?? false),
                        selected: _activeTool == _SimpleVideoTool.title,
                        accent: colorScheme.primary,
                        onTap: () => setState(
                          () => _activeTool = _SimpleVideoTool.title,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTrimControls(
    BuildContext context,
    VideoCraftRecipe r,
    bool ready,
  ) {
    final values = _trimDraft ??
        RangeValues(r.inFrame.toDouble(), r.outFrame.toDouble());
    final startFrame = values.start.round().clamp(0, r.frameCount - 1);
    final endFrame = values.end.round().clamp(1, r.frameCount);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Playhead quick scrubber row
        Row(
          children: [
            IconButton(
              key: const Key('simple-video-play-toggle'),
              onPressed: ready ? _togglePlay : null,
              style: IconButton.styleFrom(
                backgroundColor: Colors.white.withValues(alpha: 0.1),
                foregroundColor: Colors.white,
              ),
              icon: Icon(
                _preview.isPlaying
                    ? Icons.pause_rounded
                    : Icons.play_arrow_rounded,
              ),
            ),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 7,
                  ),
                ),
                child: Slider(
                  key: const Key('simple-video-playhead-slider'),
                  value: _controller.frame
                      .toDouble()
                      .clamp(0.0, math.max(0.0, (r.frameCount - 1).toDouble())),
                  min: 0,
                  max: math.max(1.0, (r.frameCount - 1).toDouble()),
                  onChanged: ready && r.frameCount > 1
                      ? (v) => unawaited(_seekFrame(v.round()))
                      : null,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        // Dual-handle Trim RangeSlider
        Row(
          children: [
            Flexible(
              child: Text(
                'Inicio ${_formatDuration(r.timeAtFrame(startFrame))}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Recorte',
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.45),
                  fontSize: 11.5,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                'Fin ${_formatDuration(r.timeAtFrame(endFrame))}',
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 8,
            activeTrackColor: Theme.of(context).colorScheme.primary,
            inactiveTrackColor: Colors.white12,
            rangeThumbShape: const RoundRangeSliderThumbShape(
              enabledThumbRadius: 10,
            ),
          ),
          child: RangeSlider(
            key: const Key('simple-video-trim-range'),
            values: RangeValues(
              values.start.clamp(0.0, r.frameCount.toDouble()),
              values.end.clamp(0.0, r.frameCount.toDouble()),
            ),
            min: 0,
            max: r.frameCount.toDouble(),
            onChanged: ready && r.frameCount > 1
                ? (raw) {
                    final prev = _trimDraft ??
                        RangeValues(r.inFrame.toDouble(), r.outFrame.toDouble());
                    final normalized = _normalizeTrim(r, prev, raw);
                    final startMoved =
                        (normalized.start - prev.start).abs() >=
                        (normalized.end - prev.end).abs();
                    setState(() => _trimDraft = normalized);
                    final targetFrame = startMoved
                        ? normalized.start.round()
                        : (normalized.end.round() - 1).clamp(
                            0,
                            r.frameCount - 1,
                          );
                    unawaited(_seekFrame(targetFrame));
                  }
                : null,
            onChangeEnd: ready && r.frameCount > 1
                ? (raw) {
                    final prev = _trimDraft ??
                        RangeValues(r.inFrame.toDouble(), r.outFrame.toDouble());
                    final normalized = _normalizeTrim(r, prev, raw);
                    setState(() => _trimDraft = null);
                    _applyTrimCommit(
                      r,
                      normalized.start.round(),
                      normalized.end.round(),
                    );
                  }
                : null,
          ),
        ),
        const SizedBox(height: 2),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.center,
          children: [
            ActionChip(
              key: const Key('simple-video-trim-start-here'),
              avatar: const Icon(Icons.first_page_rounded, size: 16),
              label: const Text('Desde aquí', style: TextStyle(fontSize: 12)),
              visualDensity: VisualDensity.compact,
              onPressed: ready ? () => _setStartAtPlayhead(r) : null,
            ),
            ActionChip(
              key: const Key('simple-video-trim-end-here'),
              avatar: const Icon(Icons.last_page_rounded, size: 16),
              label: const Text('Hasta aquí', style: TextStyle(fontSize: 12)),
              visualDensity: VisualDensity.compact,
              onPressed: ready ? () => _setEndAtPlayhead(r) : null,
            ),
            ActionChip(
              key: const Key('simple-video-trim-reset'),
              avatar: const Icon(Icons.restart_alt_rounded, size: 16),
              label: const Text('Restablecer', style: TextStyle(fontSize: 12)),
              visualDensity: VisualDensity.compact,
              onPressed: ready ? () => _resetTrim(r) : null,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildTitleControls(
    BuildContext context,
    VideoCraftRecipe r,
    bool ready,
  ) {
    final hasTitle = _titleController.text.trim().isNotEmpty;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const Key('simple-video-title-input'),
          controller: _titleController,
          enabled: ready,
          maxLength: 140,
          textInputAction: TextInputAction.done,
          style: const TextStyle(color: Colors.white, fontSize: 14),
          decoration: InputDecoration(
            hintText: 'Agrega un título sobre el vídeo…',
            hintStyle: const TextStyle(color: Colors.white38),
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.06),
            counterText: '',
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 10,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            suffixIcon: hasTitle
                ? IconButton(
                    key: const Key('simple-video-title-clear'),
                    tooltip: 'Quitar texto',
                    icon: const Icon(Icons.clear, size: 18),
                    onPressed: ready
                        ? () {
                            _titleController.clear();
                            _applyTitle('');
                            setState(() {});
                          }
                        : null,
                  )
                : null,
          ),
          onChanged: (value) {
            _applyTitle(value);
            setState(() {});
          },
          onSubmitted: ready ? _applyTitle : null,
        ),
        const SizedBox(height: 10),
        Text(
          'Aparición del texto',
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.65),
            fontSize: 12,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            _buildPresetChip(
              key: const Key('simple-video-anim-always'),
              label: 'Fijo',
              preset: SimpleVideoTitleAnimation.always,
              enabled: ready && hasTitle,
            ),
            _buildPresetChip(
              key: const Key('simple-video-anim-fade-in'),
              label: 'Aparecer',
              preset: SimpleVideoTitleAnimation.fadeIn,
              enabled: ready && hasTitle,
            ),
            _buildPresetChip(
              key: const Key('simple-video-anim-fade-in-out'),
              label: 'Entrada y salida',
              preset: SimpleVideoTitleAnimation.fadeInOut,
              enabled: ready && hasTitle,
            ),
            _buildPresetChip(
              key: const Key('simple-video-anim-intro'),
              label: 'Solo inicio',
              preset: SimpleVideoTitleAnimation.introOnly,
              enabled: ready && hasTitle,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildPresetChip({
    required Key key,
    required String label,
    required SimpleVideoTitleAnimation preset,
    required bool enabled,
  }) {
    return ChoiceChip(
      key: key,
      label: Text(label, style: const TextStyle(fontSize: 12)),
      selected: _selectedAnimation == preset,
      visualDensity: VisualDensity.compact,
      onSelected: enabled ? (_) => _applyAnimationPreset(preset) : null,
    );
  }

  Widget _buildExportOverlay(BuildContext context) {
    final pct = _exportProgress == null
        ? null
        : (_exportProgress! * 100).round();
    return Positioned.fill(
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.78),
        child: Center(
          child: Container(
            width: 260,
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: const Color(0xFF1D1D24),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: Colors.white12),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  pct == null ? 'Preparando vídeo…' : 'Preparando vídeo ($pct%)',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 14),
                LinearProgressIndicator(value: _exportProgress),
                const SizedBox(height: 14),
                TextButton(
                  key: const Key('simple-video-cancel-export'),
                  onPressed: () {
                    _exportCancellation?.cancel();
                    setState(() {
                      _statusMessage = 'Cancelando exportación…';
                      _isError = false;
                    });
                  },
                  child: const Text('Cancelar'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ToolTabButton extends StatelessWidget {
  const _ToolTabButton({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
    this.badge = false,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;
  final bool badge;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.2)
              : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? accent : Colors.white12,
            width: selected ? 1.2 : 1,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 18,
              color: selected ? Colors.white : Colors.white60,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: selected ? Colors.white : Colors.white70,
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
            if (badge) ...[
              const SizedBox(width: 6),
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: accent,
                  shape: BoxShape.circle,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
