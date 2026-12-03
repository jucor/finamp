import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/components/PlayerScreen/progress_slider.dart';
import 'package:finamp/components/PlayerScreen/progress_waveform.dart';
import 'package:finamp/extensions/text_scaler.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/screens/player_screen.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:rxdart/rxdart.dart';

const _trackId = 'waveform-slider-track';
const _duration = Duration(minutes: 4);

final _waveform = WaveformLoudnessDto(
  sampleDuration: 0.25,
  windowDuration: 0.75,
  samples: [-31.5, -12.0, -9.25, -15.5, -24.0, -10.75],
);

class FixtureCache extends Fake implements BaseCacheManager {}

class FixtureAudioHandler extends Fake implements MusicPlayerBackgroundTask {
  @override
  final BehaviorSubject<MediaItem?> mediaItem = BehaviorSubject.seeded(
    const MediaItem(
      id: _trackId,
      title: 'Track',
      duration: _duration,
      extras: {
        'itemJson': {'Id': _trackId},
      },
    ),
  );

  /// Paused, as the position of a playing track moves with the real clock, not the test's.
  @override
  final BehaviorSubject<PlaybackState> playbackState = BehaviorSubject.seeded(
    PlaybackState(playing: false, processingState: AudioProcessingState.ready),
  );

  final seeks = <Duration>[];

  @override
  Future<void> seek(Duration position) async => seeks.add(position);
}

final _waveformPainter = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is WaveformPainter);

Future<void> _pumpSlider(
  WidgetTester tester, {
  WaveformLoudnessDto? waveform,
  Future<WaveformLoudnessDto?>? arriving,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      key: UniqueKey(),
      overrides: [
        waveformProvider.overrideWith(
          (ref, itemId) => itemId == const BaseItemId(_trackId) ? arriving ?? Future.value(waveform) : Future.value(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: Center(child: ProgressSlider())),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  late FixtureAudioHandler audioHandler;
  late StreamSubscription<Duration> positionSubscription;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // ProgressSlider reads AudioService.position, which needs an initialized audio_service.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.audio_service.client.methods'),
      (call) async => <String, dynamic>{},
    );
    await AudioService.init(builder: BaseAudioHandler.new, cacheManager: FixtureCache());
    // audio_service keeps its position timer after the last listener; start it outside the test's fake clock.
    positionSubscription = AudioService.position.listen((_) {});
  });

  tearDownAll(() => positionSubscription.cancel());

  setUp(() {
    audioHandler = FixtureAudioHandler();
    GetIt.instance.registerSingleton<MusicPlayerBackgroundTask>(audioHandler);
  });

  tearDown(() => GetIt.instance.reset());

  testWidgets('shows the waveform between the elapsed and total times', (tester) async {
    await _pumpSlider(tester, waveform: _waveform);

    expect(_waveformPainter, findsOneWidget);
    final waveform = tester.getRect(_waveformPainter);
    final elapsed = tester.getRect(find.text('00:00'));
    final total = tester.getRect(find.textContaining('04:00'));
    expect(elapsed.right, lessThanOrEqualTo(waveform.left));
    expect(total.left, greaterThanOrEqualTo(waveform.right));
    expect(elapsed.center.dy, moreOrLessEquals(waveform.center.dy, epsilon: 1));
    expect(total.center.dy, moreOrLessEquals(waveform.center.dy, epsilon: 1));
    expect(waveform.height, ProgressWaveform.height);
    expect((tester.widget<CustomPaint>(_waveformPainter).painter! as WaveformPainter).samples, same(_waveform.samples));
  });

  testWidgets('hides the slider track and thumb behind the waveform', (tester) async {
    await _pumpSlider(tester, waveform: _waveform);

    expect(_waveformPainter, findsOneWidget);
    expect(tester.getRect(find.byType(Slider)), tester.getRect(_waveformPainter));
    final sliderTheme = SliderTheme.of(tester.element(find.byType(Slider)));
    expect(sliderTheme.thumbShape, isA<HiddenThumbComponentShape>());
    expect(sliderTheme.activeTrackColor, Colors.transparent);
    expect(sliderTheme.inactiveTrackColor, Colors.transparent);
    expect(sliderTheme.secondaryActiveTrackColor, Colors.transparent);
  });

  testWidgets('tapping the waveform seeks to that point of the track', (tester) async {
    await _pumpSlider(tester, waveform: _waveform);
    expect(_waveformPainter, findsOneWidget);
    final waveform = tester.getRect(_waveformPainter);

    await tester.tapAt(Offset(waveform.left + waveform.width * 0.3, waveform.center.dy));
    await tester.pump();

    expect(audioHandler.seeks, hasLength(1));
    expect(audioHandler.seeks.single.inMilliseconds / _duration.inMilliseconds, moreOrLessEquals(0.3, epsilon: 0.01));
  });

  testWidgets('dragging across the waveform fills it up to the finger, then seeks there', (tester) async {
    await _pumpSlider(tester, waveform: _waveform);
    expect(_waveformPainter, findsOneWidget);
    final waveform = tester.getRect(_waveformPainter);

    final gesture = await tester.startGesture(Offset(waveform.left + waveform.width * 0.2, waveform.center.dy));
    await gesture.moveTo(Offset(waveform.left + waveform.width * 0.4, waveform.center.dy));
    await gesture.moveTo(Offset(waveform.left + waveform.width * 0.7, waveform.center.dy));
    await tester.pump();
    final painter = tester.widget<CustomPaint>(_waveformPainter).painter! as WaveformPainter;
    expect(painter.progress, moreOrLessEquals(0.7, epsilon: 0.01));
    expect(audioHandler.seeks, isEmpty);

    await gesture.up();
    await tester.pump();

    expect(audioHandler.seeks, hasLength(1));
    expect(audioHandler.seeks.single.inMilliseconds / _duration.inMilliseconds, moreOrLessEquals(0.7, epsilon: 0.01));
  });

  testWidgets('a drag cut short by the waveform arriving does not leave the time stuck', (tester) async {
    final arrival = Completer<WaveformLoudnessDto?>();
    await _pumpSlider(tester, arriving: arrival.future);
    expect(_waveformPainter, findsNothing);
    final slider = tester.getRect(find.byType(Slider));
    final gesture = await tester.startGesture(Offset(slider.left + slider.width * 0.5, slider.center.dy));
    await gesture.moveTo(Offset(slider.left + slider.width * 0.75, slider.center.dy));
    await tester.pump();
    expect(find.text('03:00'), findsOneWidget);

    arrival.complete(_waveform);
    await tester.pump();
    await tester.pump();
    expect(_waveformPainter, findsOneWidget);
    await gesture.up();
    await tester.pump();

    expect(find.text('00:00'), findsOneWidget);
    expect((tester.widget<CustomPaint>(_waveformPainter).painter! as WaveformPainter).progress, 0);
  });

  testWidgets('the waveform keeps its width when the elapsed time passes an hour', (tester) async {
    audioHandler.mediaItem.add(
      const MediaItem(
        id: _trackId,
        title: 'Long track',
        duration: Duration(minutes: 90),
        extras: {
          'itemJson': {'Id': _trackId},
        },
      ),
    );
    await _pumpSlider(tester, waveform: _waveform);
    expect(_waveformPainter, findsOneWidget);
    final atStart = tester.getRect(_waveformPainter);

    final gesture = await tester.startGesture(Offset(atStart.left + atStart.width * 0.6, atStart.center.dy));
    await tester.pump();
    final at54Minutes = tester.getRect(_waveformPainter);
    await gesture.moveTo(Offset(atStart.left + atStart.width * 0.8, atStart.center.dy));
    await tester.pump();
    final at72Minutes = tester.getRect(_waveformPainter);
    await gesture.up();
    await tester.pump();

    expect(at54Minutes, atStart);
    expect(at72Minutes, atStart);
  });

  testWidgets('keeps the usual seek bar when the server has no waveform', (tester) async {
    await _pumpSlider(tester, waveform: null);

    expect(_waveformPainter, findsNothing);
    final slider = tester.getRect(find.byType(Slider));
    expect(slider.height, 24);
    expect(tester.getRect(find.text('00:00')).top, greaterThanOrEqualTo(slider.bottom));
    expect(tester.getRect(find.textContaining('04:00')).top, greaterThanOrEqualTo(slider.bottom));
    expect(SliderTheme.of(tester.element(find.byType(Slider))).thumbShape, isA<RoundSliderThumbShape>());
  });

  testWidgets('the seek bar is taller by ProgressWaveform.extraHeight with a waveform', (tester) async {
    await _pumpSlider(tester, waveform: null);
    final usual = tester.getSize(find.byType(ProgressSlider)).height;

    await _pumpSlider(tester, waveform: _waveform);
    expect(_waveformPainter, findsOneWidget);
    final withWaveform = tester.getSize(find.byType(ProgressSlider)).height;

    expect(withWaveform - usual, ProgressWaveform.extraHeight);
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('the player screen makes room for the waveform only when there is one, text scale $scale', (
      tester,
    ) async {
      final settings = FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {},
        tabSortOrder: {},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 160,
        homeScreenImageSize: 160,
        deviceId: 'waveform-layout-test',
      );
      // Tall enough that no control is hidden, so they get the most padding: 40% of their predicted height.
      const screen = Size(400, 2000);
      final textScaler = TextScaler.linear(scale);
      Future<double> controlsHeight(WaveformLoudnessDto? waveform) async {
        final controller = PlayerHideableController();
        final container = ProviderContainer(
          overrides: [
            finampSettingsProvider.overrideWith((ref) => Stream.value(settings)),
            currentTrackWaveformProvider.overrideWith((ref) => waveform),
            upcomingWaveformsProvider.overrideWith((ref) {}),
          ],
        );
        addTearDown(container.dispose);
        await container.read(finampSettingsProvider.future);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MediaQuery(
              data: MediaQueryData(textScaler: textScaler),
              child: Consumer(
                builder: (context, ref, _) {
                  controller.setSize(screen, Orientation.portrait, ref);
                  return const SizedBox();
                },
              ),
            ),
          ),
        );
        expect(controller.shouldShow(PlayerHideable.progressSlider), isTrue);
        return controller.controlsSize.height;
      }

      final usual = await controlsHeight(null);
      final withWaveform = await controlsHeight(_waveform);

      // The times sit beside the waveform, so the seek bar no longer grows with the text scale.
      final timesTextAdjustment = textScaler.heightAdjustment(PlayerHideable.progressSlider.textHeight.single);
      expect(withWaveform - usual, moreOrLessEquals(1.4 * (ProgressWaveform.extraHeight - timesTextAdjustment)));
      // Let riverpod run the dispose checks it scheduled when the Consumers were unmounted.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(Duration.zero);
    });
  }
}
