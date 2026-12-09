import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:chopper/chopper.dart';
import 'package:finamp/components/PlayerScreen/control_area.dart';
import 'package:finamp/components/PlayerScreen/player_buttons.dart';
import 'package:finamp/components/PlayerScreen/progress_slider.dart';
import 'package:finamp/components/PlayerScreen/progress_waveform.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/screens/player_screen.dart';
import 'package:finamp/services/current_album_image_provider.dart' as artwork;
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/network_manager.dart';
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
import 'package:http/http.dart' as http;
import 'package:visibility_detector/visibility_detector.dart';

import 'player_output_access_test.dart' as player_test;

const _trackId = BaseItemId('waveform-fixture-track');

final fixtureWaveform = [-70.0, -9.5, -21.25];

/// A server with the Waveform plugin or without, which counts the questions
/// about it, fails all but the first, and records the waveforms asked for.
class FixtureApi extends Fake implements JellyfinApiHelper {
  FixtureApi({this.hasPlugin = true});

  final bool hasPlugin;
  var pluginAsked = 0;
  final requested = <BaseItemId>[];
  @override
  Future<bool> hasWaveformPlugin() async {
    if (pluginAsked++ > 0) {
      throw StateError('fixture: asked again');
    }
    return hasPlugin;
  }

  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) async {
    requested.add(itemId);
    return fixtureWaveform;
  }
}

FinampSettings fixtureSettings({bool isOffline = false}) => FinampSettings(
  downloadLocations: [],
  downloadLocationsMap: {},
  tabSortBy: {},
  tabSortOrder: {},
  homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
  gridImageSize: 160,
  homeScreenImageSize: 160,
  deviceId: 'waveform-test',
  isOffline: isOffline,
);

/// Downloads with no waveform stored, which fail to store one: the waveform
/// shows all the same.
class WaveformDownloads extends Fake implements DownloadsService {
  @override
  final syncBuffer = WaveformSyncBuffer();
  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) => null;
}

class WaveformSyncBuffer extends Fake implements DownloadsSyncService {
  @override
  void storeWaveform(int isarId, List<double> samples) => throw StateError('fixture: the store failed');
}

/// The providers, with [api] as the server.
Future<ProviderContainer> _providers(FixtureApi api) async {
  GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
  GetIt.instance.registerSingleton<DownloadsService>(WaveformDownloads());
  addTearDown(GetIt.instance.reset);
  final container = ProviderContainer(
    overrides: [
      finampSettingsProvider.overrideWith((ref) => Stream.value(fixtureSettings())),
      FinampUserHelper.finampCurrentUserProvider.overrideWithValue(
        FinampUser(
          id: 'waveform-fixture-user',
          publicAddress: 'https://waveform-fixture.server',
          localAddress: 'http://192.0.2.10:8096',
          preferLocalNetwork: false,
          isLocal: false,
          accessToken: 'waveform-fixture-token',
          serverId: 'waveform-fixture-server',
        ),
      ),
      networkConnectivityProvider.overrideWith((ref) async => FinampConnectivityState.localNetwork),
    ],
  );
  addTearDown(container.dispose);
  await container.read(finampSettingsProvider.future);
  return container;
}

/// Pink noise at set levels (ffmpeg's anoisesrc, c=pink, at -14 LUFS for
/// 0 dB), measured as the plugin serves it: ffmpeg's ebur128 momentary
/// loudness every 0.1 s, one decimal, -70 for silence. A staircase, 10 s at
/// each of 0, -3, -6, -10, -15, -20 and -30 dB then 5 s of silence, and 10 s
/// of silence.
final _fixtures = (jsonDecode(File('test/waveform_loudness_fixtures.json').readAsStringSync()) as Map<String, dynamic>)
    .map(
      (name, samples) => MapEntry(name, [for (final sample in samples as List<dynamic>) (sample as num).toDouble()]),
    );

/// The player of upstream's player tests, which also records the seeks.
class SeekingAudio extends player_test.FixtureAudio {
  final seeks = <Duration>[];
  @override
  Future<void> seek(Duration position) async => seeks.add(position);
}

final _waveformPainter = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is WaveformPainter);

/// Shows the player screen at [size], [waveform] being the current track's,
/// with the fixtures of upstream's player tests.
Future<SeekingAudio> _showPlayer(WidgetTester tester, Size size, List<double>? waveform) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final audio = SeekingAudio();
  final queue = player_test.FixtureQueue();
  audio.mediaItem.add(queue.track.item);
  GetIt.instance
    ..registerSingleton<MusicPlayerBackgroundTask>(audio)
    ..registerSingleton<QueueService>(queue)
    ..registerSingleton<DownloadsService>(player_test.FixtureDownloads())
    ..registerSingleton<JellyfinApiHelper>(player_test.FixtureApi());
  addTearDown(GetIt.instance.reset);
  final settings = fixtureSettings(isOffline: true)
    ..featureChipsConfiguration = const FinampFeatureChipsConfiguration(enabled: false, features: [], migrated: true);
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
  addTearDown(container.dispose);
  GetIt.instance.registerSingleton<ProviderContainer>(container);
  await container.read(finampSettingsProvider.future);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const PlayerScreen(),
      ),
    ),
  );
  await tester.pump(const Duration(seconds: 1));
  return audio;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // ProgressSlider reads AudioService.position, whose timer starts here,
    // outside the tests' fake clock.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.audio_service.client.methods'),
      (call) async => <String, dynamic>{},
    );
    await AudioService.init(builder: BaseAudioHandler.new, cacheManager: player_test.FixtureCache());
    AudioService.position.listen((_) {});
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    Hive
      ..registerAdapters()
      ..registerAdapter(ThemeModeAdapter());
    await Hive.openBox<FinampSettings>('FinampSettings', bytes: Uint8List(0));
  });

  // 404 is no plugin; a failing server or proxy tells nothing.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    (404, '', false),
    (502, '', null),
  ]) {
    test('the plugin info answered $status tells $hasPlugin', () {
      expect(JellyfinApiHelper.waveformPluginAnswer(Response<dynamic>(http.Response(body, status), null)), hasPlugin);
    });
  }

  for (final hasPlugin in [true, false]) {
    test('asks a server once whether it has the plugin, and for the waveform only if so: $hasPlugin', () async {
      final api = FixtureApi(hasPlugin: hasPlugin);
      final container = await _providers(api);
      final waveform = container.listen(waveformProvider(_trackId).future, (_, _) {});
      expect(await waveform.read(), hasPlugin ? fixtureWaveform : isNull);
      expect(api.requested, hasPlugin ? [_trackId] : isEmpty);
      // Once it has said, a network change does not ask it again, which would
      // fail, and a waveform shown stays.
      container.invalidate(networkConnectivityProvider);
      await pumpEventQueue();
      expect(await waveform.read(), hasPlugin ? fixtureWaveform : isNull);
      expect(api.pluginAsked, 1);
      expect(api.requested, hasPlugin ? [_trackId] : isEmpty);
    });
  }

  test('shows a waveform that the downloads fail to store', () async {
    final container = await _providers(FixtureApi());
    expect(await container.listen(waveformProvider(_trackId).future, (_, _) {}).read(), fixtureWaveform);
  });

  test('a staircase 0, 3, 6, 10, 15, 20 and 30 dB below the reference falls by the bands', () {
    // One point per sample; each step away from its edges' loudness window.
    final heights = waveformHeights(_fixtures['staircase']!, 750);
    for (final (step, height) in [(0, 1.0), (1, 0.75), (2, 0.575), (3, 0.375), (4, 0.2), (5, 0.075), (6, 0.0)]) {
      expect(heights.sublist(step * 100 + 10, step * 100 + 90), everyElement(closeTo(height, 0.05)), reason: '$step');
    }
  });

  test('a silent track draws only the centre line', () {
    expect(waveformHeights(_fixtures['silence']!, 151), everyElement(0.0));
  });

  testWidgets('shows the waveform between the elapsed and total times, and seeks where tapped', (tester) async {
    final audio = await _showPlayer(tester, const Size(411, 891), fixtureWaveform);
    expect(_waveformPainter, findsOneWidget);
    final waveform = tester.getRect(_waveformPainter);
    expect(tester.getRect(find.text('00:00')).right, lessThanOrEqualTo(waveform.left));
    expect(tester.getRect(find.textContaining('03:00')).left, greaterThanOrEqualTo(waveform.right));
    await tester.tapAt(Offset(waveform.left + waveform.width * 0.3, waveform.center.dy));
    await tester.pump();
    expect([for (final seek in audio.seeks) seek.inSeconds / 180], [closeTo(0.3, 0.01)]);
  });

  testWidgets('keeps the usual seek bar without a waveform', (tester) async {
    final audio = await _showPlayer(tester, const Size(411, 891), null);
    // An hour-long track's times as upstream prints them.
    audio.mediaItem.add(audio.mediaItem.value!.copyWith(duration: const Duration(minutes: 90)));
    await tester.pump();
    expect(find.text('00:00'), findsOneWidget);
    expect(_waveformPainter, findsNothing);
    expect(find.byType(Slider), findsOneWidget);
    // Nor the space around a waveform, above and below the slider.
    final slider = tester.getRect(find.byType(ProgressSlider));
    expect(slider.top, tester.getRect(find.byType(ControlArea)).top);
    expect(slider.bottom, tester.getRect(find.byType(PlayerButtons)).top);
  });

  testWidgets('the waveform keeps its width as the times pass an hour', (tester) async {
    final audio = await _showPlayer(tester, const Size(411, 891), fixtureWaveform);
    audio.mediaItem.add(audio.mediaItem.value!.copyWith(duration: const Duration(minutes: 90)));
    await tester.pump();
    final atStart = tester.getRect(_waveformPainter);
    // The times show where the slider is dragged: 54 minutes in, with less
    // than an hour left, then 72 minutes in. The time on the right counts
    // down on Apple hosts only: elsewhere, this checks the elapsed time.
    final drag = await tester.startGesture(atStart.centerLeft + Offset(atStart.width * 0.4, 0));
    for (final (minutes, elapsed) in [(54, r'^00:5\d:\d\d$'), (72, r'^01:1\d:\d\d$')]) {
      await drag.moveTo(atStart.centerLeft + Offset(atStart.width * minutes / 90, 0));
      await tester.pump();
      expect(find.textContaining(RegExp(elapsed)), findsOneWidget, reason: '$minutes minutes in');
      expect(tester.getRect(_waveformPainter), atStart, reason: '$minutes minutes in');
    }
    await drag.up();
  });

  // A phone, and the same in landscape, both short enough to give up the
  // space around the waveform: the screen overflows unless its layout counts
  // the compact waveform.
  for (final size in [const Size(360, 640), const Size(640, 340)]) {
    testWidgets('the player screen does not overflow with a compact waveform at $size', (tester) async {
      await _showPlayer(tester, size, fixtureWaveform);
      expect(tester.getSize(_waveformPainter).height, ProgressWaveform.compactHeight);
      expect(tester.takeException(), isNull);
    });
  }
}
