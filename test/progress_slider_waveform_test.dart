import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/components/PlayerScreen/control_area.dart';
import 'package:finamp/components/PlayerScreen/player_buttons.dart';
import 'package:finamp/components/PlayerScreen/player_screen_album_image.dart';
import 'package:finamp/components/PlayerScreen/progress_slider.dart';
import 'package:finamp/components/PlayerScreen/progress_waveform.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/screens/player_screen.dart';
import 'package:finamp/services/audio_service_helper.dart';
import 'package:finamp/services/current_album_image_provider.dart' as artwork;
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/radio_service_helper.dart';
import 'package:finamp/services/theme_provider.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:rxdart/rxdart.dart';
import 'package:visibility_detector/visibility_detector.dart';

// The player screen's own test fakes, for its layout at the sizes it is tested at.
import 'player_output_access_test.dart' as player_test;

const _trackId = 'waveform-slider-track';
const _duration = Duration(minutes: 4);

final _waveform = [-31.5, -12.0, -9.25, -15.5, -24.0, -10.75];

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

final _currentTrack = FinampQueueItem(
  item: MediaItem(
    id: _trackId,
    title: 'Track',
    extras: {'itemJson': BaseItemDto(id: const BaseItemId(_trackId), name: 'Track', type: 'Audio').toJson()},
  ),
  source: QueueItemSource.fromBaseItem(BaseItemDto(id: const BaseItemId(_trackId), name: 'Track', type: 'Audio')),
);

/// A queue playing [_trackId], with nothing next.
class FixtureQueue extends Fake implements QueueService {
  @override
  List<FinampQueueItem> peekQueue({int? next, int previous = 0, bool current = false}) => [if (current) _currentTrack];
}

final _waveformPainter = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is WaveformPainter);

Future<void> _pumpSlider(
  WidgetTester tester, {
  List<double>? waveform,
  Future<List<double>?>? arriving,
  bool compact = false,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      key: UniqueKey(),
      overrides: [
        currentTrackProvider.overrideWith((ref) => Stream.value(_currentTrack)),
        waveformProvider.overrideWith(
          (ref, itemId) => itemId == const BaseItemId(_trackId) ? arriving ?? Future.value(waveform) : Future.value(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Center(child: ProgressSlider(compactWaveform: compact)),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

/// A waveform drawn at full height all along, over the play button too.
final _loudWaveform = [-12.0, -12.0];

const _screen = ValueKey('player screen');

/// What the player screen shows at [size] and [textScale], the system taking [insets] of it, its padding suppressed if
/// [suppressPadding], the current track's waveform being [waveform]: the largest overflow on each side; whether it
/// shows the seek bar, the waveform and the big play button, and lays out in landscape; the height of its controls and
/// of its waveform; and, if [measure], the blank space between the top of the controls and the first thing drawn in
/// them, and between the last thing drawn over the play button and the button's box.
Future<
  ({
    Map<String, double> overflows,
    bool showsSlider,
    bool showsWaveform,
    bool bigPlayButton,
    bool landscape,
    double controlsHeight,
    double? waveformHeight,
    ({int above, int below})? blank,
  })
>
_playerScreen(
  WidgetTester tester,
  Size size,
  double textScale,
  List<double>? waveform, {
  EdgeInsets insets = EdgeInsets.zero,
  bool measure = false,
  bool suppressPadding = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await GetIt.instance.reset();
  final audio = player_test.FixtureAudio();
  final queue = player_test.FixtureQueue();
  audio.mediaItem.add(queue.track.item);
  GetIt.instance
    ..registerSingleton<MusicPlayerBackgroundTask>(audio)
    ..registerSingleton<QueueService>(queue)
    ..registerSingleton<FinampUserHelper>(player_test.FixtureUser())
    ..registerSingleton<DownloadsService>(player_test.FixtureDownloads())
    ..registerSingleton<AudioServiceHelper>(player_test.FixtureAudioHelper())
    ..registerSingleton<JellyfinApiHelper>(player_test.FixtureApi());
  final settings = FinampSettings(
    downloadLocations: [],
    downloadLocationsMap: {},
    tabSortBy: {},
    tabSortOrder: {},
    homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
    featureChipsConfiguration: const FinampFeatureChipsConfiguration(enabled: false, features: [], migrated: true),
    gridImageSize: 160,
    homeScreenImageSize: 160,
    deviceId: 'waveform-player-layout-test',
    isOffline: true,
    hidePlayerBottomActions: false,
    suppressPlayerPadding: suppressPadding,
    useCoverAsBackground: false,
    enableVibration: false,
  );
  await Hive.box<FinampSettings>('FinampSettings').put('FinampSettings', settings);
  final container = ProviderContainer(
    overrides: [
      localThemeProvider.overrideWithValue(ColorScheme.fromSeed(seedColor: Colors.blue)),
      artwork.currentAlbumImageProvider.overrideWithValue(FinampImage.empty()),
      finampSettingsProvider.overrideWith((ref) => Stream.value(settings)),
      currentTrackMetadataProvider.overrideWithValue(AsyncValue.data(player_test.FixtureMetadata())),
      currentTrackProvider.overrideWith((ref) => Stream.value(queue.track)),
      QueueService.queueProvider.overrideWithValue(queue.info),
      currentRadioAvailabilityStatusProvider.overrideWithValue(RadioModeAvailabilityStatus.disabled),
      radioStateProvider.overrideWithValue(null),
      currentTrackWaveformProvider.overrideWith((ref) => waveform),
    ],
  );
  GetIt.instance.registerSingleton<ProviderContainer>(container);
  await container.read(finampSettingsProvider.future);
  final overflows = <String, double>{};
  final report = FlutterError.onError;
  FlutterError.onError = (details) {
    final overflow = RegExp(r'overflowed by ([0-9.]+) pixels on the (\w+)').firstMatch(details.exceptionAsString());
    if (overflow == null) {
      report!(details);
    } else {
      final pixels = double.parse(overflow[1]!);
      overflows.update(overflow[2]!, (largest) => largest > pixels ? largest : pixels, ifAbsent: () => pixels);
    }
  };
  try {
    await tester.pumpWidget(
      RepaintBoundary(
        key: _screen,
        child: UncontrolledProviderScope(
          container: container,
          child: MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(textScale),
              padding: insets,
              viewPadding: insets,
            ),
            child: MaterialApp(
              locale: const Locale('en'),
              theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue)),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: const PlayerScreen(),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  } finally {
    FlutterError.onError = report;
  }
  final controls = tester.getRect(find.byType(ControlArea));
  final buttons = tester.getRect(find.byType(PlayerButtons));
  ({int above, int below})? blank;
  if (measure) {
    late ByteData pixels;
    late int width;
    await tester.runAsync(() async {
      final image = await tester.renderObject<RenderRepaintBoundary>(find.byKey(_screen)).toImage();
      width = image.width;
      pixels = (await image.toByteData())!;
    });
    int pixel(int x, int y) => pixels.getUint32((y * width + x) * 4);
    final background = pixel(controls.left.ceil() + 1, controls.top.ceil());
    final across = [for (var x = controls.left.ceil(); x < controls.right.floor(); x++) x];
    final overPlay = [for (var x = buttons.center.dx.round() - 31; x < buttons.center.dx.round() + 31; x++) x];
    final above = [for (var y = controls.top.ceil(); y < buttons.top.floor(); y++) y];
    final top = above.firstWhere((y) => across.any((x) => pixel(x, y) != background));
    final bottom = above.lastWhere((y) => overPlay.any((x) => pixel(x, y) != background));
    final box = [
      for (var y = buttons.top.floor(); y < buttons.bottom.ceil(); y++) y,
    ].firstWhere((y) => overPlay.any((x) => pixel(x, y) != background));
    blank = (above: top - controls.top.ceil(), below: box - bottom - 1);
  }
  final shown = (
    overflows: overflows,
    showsSlider: find.byType(ProgressSlider).evaluate().isNotEmpty,
    showsWaveform: find
        .byWidgetPredicate((w) => w is CustomPaint && w.painter is WaveformPainter)
        .evaluate()
        .isNotEmpty,
    // The big play button, 62 px, makes the buttons' row taller than the others, 48 px.
    bigPlayButton: buttons.height > 48,
    landscape: tester.getRect(find.byType(PlayerScreenAlbumImage)).right <= controls.left,
    controlsHeight: controls.height,
    waveformHeight: find.byType(WaveformSlider).evaluate().isEmpty
        ? null
        : tester.getSize(find.byType(WaveformSlider)).height,
    blank: blank,
  );
  await tester.pumpWidget(const SizedBox());
  await tester.pump(Duration.zero);
  container.dispose();
  await audio.mediaItem.close();
  await audio.playbackState.close();
  await audio.fadeState.close();
  audio.timer.dispose();
  for (final subject in [queue.current, queue.queue, queue.order, queue.loop, queue.speed]) {
    await subject.close();
  }
  return shown;
}

void main() {
  late FixtureAudioHandler audioHandler;
  late StreamSubscription<Duration> positionSubscription;
  late Directory hiveDirectory;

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
    // For the player screen: its visibility detectors report at once, and its settings are read from Hive.
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    hiveDirectory = await Directory.systemTemp.createTemp('finamp-waveform-player-test-');
    Hive.init(hiveDirectory.path);
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    await Hive.openBox<FinampSettings>('FinampSettings', bytes: Uint8List(0));
  });

  tearDownAll(() async {
    await positionSubscription.cancel();
    VisibilityDetectorController.instance.updateInterval = const Duration(milliseconds: 500);
    await Hive.close();
    await hiveDirectory.delete(recursive: true);
  });

  setUp(() {
    audioHandler = FixtureAudioHandler();
    GetIt.instance.registerSingleton<MusicPlayerBackgroundTask>(audioHandler);
  });

  tearDown(() => GetIt.instance.reset());

  testWidgets('the player shows the waveform kept ahead on its first frame each time it opens', (tester) async {
    GetIt.instance.registerSingleton<QueueService>(FixtureQueue());
    var requests = 0;
    final container = ProviderContainer(
      overrides: [
        waveformProvider.overrideWith((ref, itemId) {
          requests++;
          return Future.value(itemId == const BaseItemId(_trackId) ? _waveform : null);
        }),
        QueueService.queueProvider.overrideWith((ref) => null),
        currentTrackProvider.overrideWith((ref) => Stream.value(_currentTrack)),
      ],
    );
    addTearDown(container.dispose);
    // As the app does at startup.
    container.listen(upcomingWaveformsProvider, (_, _) {});
    await tester.pump();
    expect(requests, 1);

    for (final opening in ['first', 'second']) {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: Center(child: ProgressSlider())),
          ),
        ),
      );
      expect(_waveformPainter, findsOneWidget, reason: 'the $opening frame of the player');
      // The player closes.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    }
    expect(requests, 1);
    // Let riverpod run the dispose checks it scheduled when the player closed.
    container.dispose();
    await tester.pump(Duration.zero);
  });

  for (final (compact, height) in [(false, ProgressWaveform.height), (true, ProgressWaveform.compactHeight)]) {
    testWidgets('shows the ${compact ? 'compact ' : ''}waveform between the elapsed and total times', (tester) async {
      await _pumpSlider(tester, waveform: _waveform, compact: compact);

      expect(_waveformPainter, findsOneWidget);
      final waveform = tester.getRect(_waveformPainter);
      final elapsed = tester.getRect(find.text('00:00'));
      final total = tester.getRect(find.textContaining('04:00'));
      expect(elapsed.right, lessThanOrEqualTo(waveform.left));
      expect(total.left, greaterThanOrEqualTo(waveform.right));
      expect(elapsed.center.dy, moreOrLessEquals(waveform.center.dy, epsilon: 1));
      expect(total.center.dy, moreOrLessEquals(waveform.center.dy, epsilon: 1));
      expect(waveform.height, height);
      // The compact waveform's row keeps the slider's blank space.
      expect(
        tester.getSize(find.byType(ProgressSlider)).height,
        compact ? height + ProgressWaveform.spaceAbove + ProgressWaveform.spaceBelow : height,
      );
      expect((tester.widget<CustomPaint>(_waveformPainter).painter! as WaveformPainter).samples, same(_waveform));
    });
  }

  testWidgets('shows the buffered part of the track on the waveform, as the slider does', (tester) async {
    audioHandler.playbackState.add(
      PlaybackState(processingState: AudioProcessingState.ready, bufferedPosition: const Duration(minutes: 3)),
    );
    await _pumpSlider(tester, waveform: _waveform);
    expect((tester.widget<CustomPaint>(_waveformPainter).painter! as WaveformPainter).buffered, 0.75);

    // None for a downloaded track, as the slider.
    audioHandler.mediaItem.add(
      const MediaItem(
        id: _trackId,
        title: 'Downloaded track',
        duration: _duration,
        extras: {
          'itemJson': {'Id': _trackId},
          'downloadedTrackPath': '/waveform-fixture/track.flac',
        },
      ),
    );
    await tester.pump();
    expect((tester.widget<CustomPaint>(_waveformPainter).painter! as WaveformPainter).buffered, 0);
  });

  testWidgets('stretches the waveform over the track as long as the server says, to agree with the position', (
    tester,
  ) async {
    // 12 s of loudness, quiet then loud, for a track of 4 minutes.
    await _pumpSlider(tester, waveform: [...List.filled(60, -31.0), ...List.filled(60, -9.5)]);
    final waveform = tester.getRect(_waveformPainter);

    // At 2 minutes, half the track, the loud half starts.
    final gesture = await tester.startGesture(Offset(waveform.left + waveform.width / 2, waveform.center.dy));
    await tester.pump();
    final painter = tester.widget<CustomPaint>(_waveformPainter).painter! as WaveformPainter;
    expect(painter.progress, moreOrLessEquals(0.5, epsilon: 0.001));
    expect(
      (Canvas canvas) => painter.paint(canvas, const Size(300, 48)),
      paints
        ..clipRect(rect: const Rect.fromLTRB(0, 0, 150, 48))
        ..path(
          includes: [const Offset(154, 2), const Offset(299, 2)],
          excludes: [const Offset(1, 2), const Offset(146, 2)],
        ),
    );
    await gesture.up();
    await tester.pump();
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
    final arrival = Completer<List<double>?>();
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
  });

  testWidgets('the seek bar is taller by ProgressWaveform.extraHeight with a compact waveform', (tester) async {
    await _pumpSlider(tester, waveform: null);
    final usual = tester.getSize(find.byType(ProgressSlider)).height;

    await _pumpSlider(tester, waveform: _waveform, compact: true);
    expect(_waveformPainter, findsOneWidget);
    final withWaveform = tester.getSize(find.byType(ProgressSlider)).height;

    expect(withWaveform - usual, ProgressWaveform.extraHeight);
  });

  testWidgets('the player screen makes room for the waveform and the space around it, as its layout counts', (
    tester,
  ) async {
    final without = await _playerScreen(tester, const Size(700, 1400), 1, null);
    final withWaveform = await _playerScreen(tester, const Size(700, 1400), 1, _waveform);

    expect(
      withWaveform.controlsHeight - without.controlsHeight,
      ProgressWaveform.extraHeight + PlayerHideable.waveformSpacing.height,
    );
  });

  for (final size in [const Size(700, 1400), const Size(1400, 700)]) {
    testWidgets('leaves the normal slider\'s space around the waveform, and the player\'s small padding, at $size', (
      tester,
    ) async {
      final slider = await _playerScreen(tester, size, 1, null, measure: true);
      final waveform = await _playerScreen(tester, size, 1, _loudWaveform, measure: true);

      // The info line, when shown, ends at the controls' top.
      final padding = PlayerHideable.controlsPaddingSmall.height;
      expect(waveform.blank!.above, closeTo(slider.blank!.above + padding, 1));
      expect(waveform.blank!.below, closeTo(slider.blank!.below + padding, 1));
    });
  }

  /// That the player screen overflows no more with a waveform than without.
  void expectNoMoreOverflow(Map<String, double> withWaveform, Map<String, double> without) {
    for (final MapEntry(key: side, value: pixels) in withWaveform.entries) {
      expect(pixels, lessThanOrEqualTo(without[side] ?? 0), reason: 'overflow on the $side');
    }
  }

  // The sizes of the player screen's own layout tests, in player_output_access_test.dart.
  for (final size in [const Size(700, 1400), const Size(400, 800), const Size(1400, 700), const Size(480, 280)]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('the player screen fits the waveform at $size, text scale $scale', (tester) async {
        final without = await _playerScreen(tester, size, scale, null);
        final withWaveform = await _playerScreen(tester, size, scale, _waveform);

        // Some of these sizes overflow without a waveform already, in the test's font and window: the waveform must
        // add no overflow, nor make one larger.
        expectNoMoreOverflow(withWaveform.overflows, without.overflows);
        if (withWaveform.showsSlider) {
          expect(withWaveform.showsWaveform, isTrue);
        }
        if (size == const Size(700, 1400)) {
          expect(withWaveform.showsWaveform, isTrue);
        }
      });
    }
  }

  // A phone in landscape, as an S25 (891 x 411, with its status and gesture bars or without), at the sizes and text
  // scales where the waveform's row fits beside the big play button once the space around it is given up: that space
  // goes first, so the big play button stays, as without a waveform.
  const bars = EdgeInsets.only(top: 24, bottom: 16);
  for (final (height, insets, scale) in [
    (370.0, EdgeInsets.zero, 1.0),
    (370.0, EdgeInsets.zero, 1.1),
    (380.0, EdgeInsets.zero, 1.0),
    (380.0, EdgeInsets.zero, 1.1),
    (390.0, EdgeInsets.zero, 1.1),
    (390.0, EdgeInsets.zero, 1.2),
    (390.0, EdgeInsets.zero, 1.3),
    (390.0, bars, 1.0),
    (400.0, bars, 1.0),
    (400.0, bars, 1.1),
    (411.0, bars, 1.0),
    (411.0, bars, 1.1),
  ]) {
    testWidgets('a phone 891 x $height in landscape, insets $insets, text scale $scale, keeps its big play button', (
      tester,
    ) async {
      final without = await _playerScreen(tester, Size(891, height), scale, null, insets: insets);
      final withWaveform = await _playerScreen(tester, Size(891, height), scale, _waveform, insets: insets);

      expect(withWaveform.landscape, isTrue);
      expect(without.bigPlayButton, isTrue);
      expect(withWaveform.bigPlayButton, isTrue);
      expectNoMoreOverflow(withWaveform.overflows, without.overflows);
    });
  }

  testWidgets('where the space around the waveform is given up, the waveform keeps the normal slider\'s in its row', (
    tester,
  ) async {
    // The S25 in landscape with its status and gesture bars.
    const size = Size(891, 411);
    final slider = await _playerScreen(tester, size, 1, null, insets: bars, measure: true);
    final waveform = await _playerScreen(tester, size, 1, _loudWaveform, insets: bars, measure: true);

    expect(waveform.waveformHeight, ProgressWaveform.compactHeight);
    expect(waveform.blank!.above, closeTo(slider.blank!.above, 1));
    expect(waveform.blank!.below, closeTo(slider.blank!.below, 1));
  });

  testWidgets('with the player\'s padding suppressed, the waveform is compact on a tall screen too', (tester) async {
    final shown = await _playerScreen(tester, const Size(700, 1400), 1, _waveform, suppressPadding: true);

    expect(shown.waveformHeight, ProgressWaveform.compactHeight);
  });

  // A narrow computer window with large text, laid out in portrait without a waveform, at the sizes where the
  // waveform's row fits in portrait too: the space around it must not turn the layout to landscape.
  for (final (size, scale) in [
    (const Size(340, 500), 1.5),
    (const Size(340, 520), 1.75),
    (const Size(350, 500), 1.5),
    (const Size(350, 520), 1.75),
    (const Size(350, 540), 2.0),
    (const Size(360, 500), 1.5),
    (const Size(360, 520), 1.75),
    (const Size(360, 540), 2.0),
  ]) {
    testWidgets('a $size window with text scale $scale stays in portrait with a waveform', (tester) async {
      final without = await _playerScreen(tester, size, scale, null);
      final withWaveform = await _playerScreen(tester, size, scale, _waveform);

      expect(without.landscape, isFalse);
      expect(withWaveform.landscape, isFalse);
      expectNoMoreOverflow(withWaveform.overflows, without.overflows);
    });
  }
}
