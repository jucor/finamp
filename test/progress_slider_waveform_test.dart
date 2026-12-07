import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/components/PlayerScreen/progress_slider.dart';
import 'package:finamp/components/PlayerScreen/progress_waveform.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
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
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'player_output_access_test.dart' as player_test;

final _waveform = [-31.5, -12.0, -9.25, -15.5, -24.0, -10.75];

/// Records the seeks.
class SeekingAudio extends player_test.FixtureAudio {
  final seeks = <Duration>[];

  @override
  Future<void> seek(Duration position) async => seeks.add(position);
}

final _waveformPainter = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is WaveformPainter);

/// The largest overflow on each side of the player screen at [size], the
/// current track's waveform being [waveform], after [check] while it shows.
Future<Map<String, double>> _playerScreen(
  WidgetTester tester,
  Size size,
  List<double>? waveform, [
  Future<void> Function(SeekingAudio audio)? check,
]) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await GetIt.instance.reset();
  final audio = SeekingAudio();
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
      overflows[overflow[2]!] = max(overflows[overflow[2]!] ?? 0, double.parse(overflow[1]!));
    }
  };
  try {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue)),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  } finally {
    FlutterError.onError = report;
  }
  await check?.call(audio);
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
  return overflows;
}

void main() {
  late StreamSubscription<Duration> positionSubscription;
  late Directory hiveDirectory;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // ProgressSlider reads AudioService.position.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.audio_service.client.methods'),
      (call) async => <String, dynamic>{},
    );
    await AudioService.init(builder: BaseAudioHandler.new, cacheManager: player_test.FixtureCache());
    // Its position timer, started outside the tests' fake clock.
    positionSubscription = AudioService.position.listen((_) {});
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

  tearDown(() => GetIt.instance.reset());

  testWidgets('shows the waveform between the elapsed and total times, and seeks where tapped', (tester) async {
    await _playerScreen(tester, const Size(411, 891), _waveform, (audio) async {
      expect(_waveformPainter, findsOneWidget);
      final waveform = tester.getRect(_waveformPainter);
      expect(tester.getRect(find.text('00:00')).right, lessThanOrEqualTo(waveform.left));
      expect(tester.getRect(find.textContaining('03:00')).left, greaterThanOrEqualTo(waveform.right));
      expect(waveform.height, ProgressWaveform.height);

      await tester.tapAt(Offset(waveform.left + waveform.width * 0.3, waveform.center.dy));
      await tester.pump();

      expect([for (final seek in audio.seeks) seek.inSeconds / 180], [closeTo(0.3, 0.01)]);
    });
  });

  testWidgets('the waveform keeps its width when the elapsed time passes an hour', (tester) async {
    await _playerScreen(tester, const Size(411, 891), _waveform, (audio) async {
      audio.mediaItem.add(audio.mediaItem.value!.copyWith(duration: const Duration(minutes: 90)));
      await tester.pump();
      final atStart = tester.getRect(_waveformPainter);

      final drag = await tester.startGesture(Offset(atStart.left + atStart.width * 0.5, atStart.center.dy));
      await drag.moveTo(Offset(atStart.left + atStart.width * 0.8, atStart.center.dy));
      await tester.pump();

      // About 72 minutes in.
      expect(find.textContaining(RegExp(r'^01:1\d:\d\d$')), findsOneWidget);
      expect(tester.getRect(_waveformPainter), atStart);
      await drag.up();
    });
  });

  testWidgets('keeps the usual seek bar without a waveform', (tester) async {
    await _playerScreen(tester, const Size(411, 891), null, (audio) async {
      expect(_waveformPainter, findsNothing);
      expect(find.byType(ProgressSlider), findsOneWidget);
    });
  });

  // A phone, the same in landscape, and a short computer window: sizes where
  // the screen overflows unless its layout counts the waveform.
  for (final size in [const Size(360, 640), const Size(640, 340), const Size(720, 340)]) {
    testWidgets('the player screen overflows no more with a waveform at $size', (tester) async {
      final without = await _playerScreen(tester, size, null);
      final withWaveform = await _playerScreen(tester, size, _waveform);

      for (final MapEntry(key: side, value: pixels) in withWaveform.entries) {
        expect(pixels, lessThanOrEqualTo(without[side] ?? 0), reason: 'overflow on the $side');
      }
    });
  }
}
