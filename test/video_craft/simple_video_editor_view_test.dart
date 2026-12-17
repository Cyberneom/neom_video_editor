import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neom_video_editor/neom_video_editor.dart';

class _FakePreview extends VideoCraftPreviewBackend {
  _FakePreview({this.clipDuration = const Duration(seconds: 20)});

  final Duration clipDuration;
  @override
  bool isReady = false;
  @override
  bool isPlaying = false;
  @override
  Duration get duration => clipDuration;
  @override
  Duration position = Duration.zero;
  @override
  double get aspectRatio => 9 / 16;
  @override
  String? get error => null;

  @override
  Future<void> open(VideoCraftSource source) async {
    isReady = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    isPlaying = false;
    notifyListeners();
  }

  @override
  Future<void> play() async {
    isPlaying = true;
    notifyListeners();
  }

  @override
  Future<void> seek(Duration value) async {
    position = value;
    notifyListeners();
  }

  @override
  Widget buildView(BuildContext context) =>
      const ColoredBox(color: Colors.black);
}

class _FakeExporter extends VideoCraftControlledExporter {
  _FakeExporter({this.pending});

  final Completer<Uint8List>? pending;
  VideoCraftRecipe? lastRecipe;
  bool cancelled = false;
  final Uint8List output = Uint8List.fromList([
    0, 0, 0, 16, 102, 116, 121, 112, 105, 115, 111, 109, 0, 0, 0, 0,
  ]);

  @override
  bool get isSupported => true;
  @override
  bool get includesAnimatedTitles => true;

  @override
  Future<Uint8List> exportTrim(
    VideoCraftSource source,
    VideoCraftRecipe recipe,
  ) => exportWithOptions(source, recipe);

  @override
  Future<Uint8List> exportWithOptions(
    VideoCraftSource source,
    VideoCraftRecipe recipe, {
    ValueChanged<double>? onProgress,
    VideoCraftExportCancellation? cancellation,
  }) async {
    lastRecipe = recipe;
    onProgress?.call(0.4);
    if (pending != null) {
      cancellation?.addListener(() => cancelled = true);
      final bytes = await pending!.future;
      cancellation?.throwIfCancelled();
      return bytes;
    }
    cancellation?.throwIfCancelled();
    onProgress?.call(1.0);
    return output;
  }
}

void main() {
  test('buildTitleOpacityKeys generates valid keyframes for all presets', () {
    final recipe = VideoCraftRecipe(
      sourceName: 'clip.mp4',
      duration: const Duration(seconds: 12),
      frameRate: CraftFrameRate(30, 1),
      inFrame: 30,
      outFrame: 300,
      title: 'Hola',
    );

    for (final preset in SimpleVideoTitleAnimation.values) {
      final keys = SimpleVideoEditorView.buildTitleOpacityKeys(recipe, preset);
      expect(keys, isNotEmpty);
      final updated = recipe.copyWith(opacityKeys: keys);
      expect(updated.opacityKeys, isNotEmpty);
      for (final entry in updated.opacityKeys.entries) {
        expect(entry.key, inInclusiveRange(0, recipe.frameCount - 1));
        expect(entry.value, inInclusiveRange(0.0, 1.0));
      }
    }

    final fadeInOut = SimpleVideoEditorView.buildTitleOpacityKeys(
      recipe,
      SimpleVideoTitleAnimation.fadeInOut,
    );
    expect(fadeInOut[30], 0.0);
    expect(fadeInOut[299], 0.0);
    expect(fadeInOut.values.any((v) => v == 1.0), isTrue);
  });

  testWidgets(
    'renders cleanly on narrow 360x640 smartphone without overflow, trims, titles, and exports in one tap',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final preview = _FakePreview(clipDuration: const Duration(seconds: 20));
      final exporter = _FakeExporter();
      final controller = VideoCraftController();
      addTearDown(controller.dispose);
      Uint8List? delivered;
      var advancedTapped = false;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: SimpleVideoEditorView(
            source: VideoCraftSource.bytes(exporter.output, name: 'clip.mp4'),
            controller: controller,
            previewBackend: preview,
            trimExporter: exporter,
            maxClipDuration: const Duration(seconds: 60),
            onOpenAdvanced: () => advancedTapped = true,
            onExportVideo: (bytes) async => delivered = bytes,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('simple-video-trim-range')), findsOneWidget);
      expect(find.byKey(const Key('simple-video-open-advanced')), findsOneWidget);
      expect(find.byKey(const Key('simple-video-done')), findsOneWidget);

      // Seek to second 3 and tap "Desde aquí", then seek to second 10 and tap "Hasta aquí".
      controller.setFrame(90);
      await tester.pump();
      await tester.tap(find.byKey(const Key('simple-video-trim-start-here')));
      await tester.pumpAndSettle();
      expect(controller.recipe!.inFrame, 90);
      // Undo button now appears in narrow 360px AppBar — ensure no overflow!
      expect(find.byKey(const Key('simple-video-undo')), findsOneWidget);
      expect(tester.takeException(), isNull);

      controller.setFrame(299);
      await tester.pump();
      await tester.tap(find.byKey(const Key('simple-video-trim-end-here')));
      await tester.pumpAndSettle();
      expect(controller.recipe!.outFrame, 300);

      // Switch to Texto tab, add a title, pick Entrada y salida preset.
      await tester.tap(find.byKey(const Key('simple-video-tab-title')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('simple-video-title-input')),
        'Lectura en vivo',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('simple-video-anim-fade-in-out')));
      await tester.pumpAndSettle();

      expect(controller.recipe!.title, 'Lectura en vivo');
      expect(controller.recipe!.opacityKeys[90], 0.0);
      expect(controller.recipe!.opacityKeys[299], 0.0);
      expect(tester.takeException(), isNull);

      // Tap Avanzado callback.
      await tester.tap(find.byKey(const Key('simple-video-open-advanced')));
      await tester.pump();
      expect(advancedTapped, isTrue);

      // Export in 1 tap via Listo.
      await tester.tap(find.byKey(const Key('simple-video-done')));
      await tester.pumpAndSettle();

      expect(delivered, orderedEquals(exporter.output));
      expect(exporter.lastRecipe!.inFrame, 90);
      expect(exporter.lastRecipe!.outFrame, 300);
      expect(exporter.lastRecipe!.title, 'Lectura en vivo');
    },
  );

  testWidgets('clamps long >60s clip to maxClipDuration on open and supports export cancel', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final pending = Completer<Uint8List>();
    final preview = _FakePreview(clipDuration: const Duration(seconds: 95));
    final exporter = _FakeExporter(pending: pending);
    final controller = VideoCraftController();
    addTearDown(controller.dispose);
    Uint8List? delivered;

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: SimpleVideoEditorView(
          source: VideoCraftSource.bytes(exporter.output, name: 'long.mp4'),
          controller: controller,
          previewBackend: preview,
          trimExporter: exporter,
          maxClipDuration: const Duration(seconds: 60),
          onExportVideo: (bytes) async => delivered = bytes,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final clipDuration =
        controller.recipe!.timeAtFrame(controller.recipe!.outFrame) -
        controller.recipe!.timeAtFrame(controller.recipe!.inFrame);
    expect(clipDuration <= const Duration(seconds: 60), isTrue);

    await tester.tap(find.byKey(const Key('simple-video-done')));
    await tester.pump();
    expect(find.byKey(const Key('simple-video-cancel-export')), findsOneWidget);

    await tester.tap(find.byKey(const Key('simple-video-cancel-export')));
    await tester.pump();
    pending.complete(exporter.output);
    await tester.pumpAndSettle();

    expect(exporter.cancelled, isTrue);
    expect(delivered, isNull);
  });
}
