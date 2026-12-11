import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:chopper/chopper.dart';
import 'package:finamp/components/PlayerScreen/player_screen_album_image.dart';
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

import 'artist_screen_loading_test.dart' show settings;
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

/// Downloads keeping [stored] as every track's waveform, which store none.
class WaveformDownloads extends Fake implements DownloadsService {
  WaveformDownloads(this.stored);

  final List<double>? stored;
  @override
  final syncBuffer = WaveformSyncBuffer();
  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) =>
      stored == null ? null : DownloadedLoudness(isarId: 0, samples: stored!);
}

class WaveformSyncBuffer extends Fake implements DownloadsSyncService {
  @override
  void storeWaveform(int isarId, List<double> samples) {}
}

/// The providers, with [api] as the server; offline, with [stored] kept as
/// every track's waveform, if given.
Future<ProviderContainer> _providers(FixtureApi api, {List<double>? stored}) async {
  GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
  GetIt.instance.registerSingleton<DownloadsService>(WaveformDownloads(stored));
  addTearDown(GetIt.instance.reset);
  final container = ProviderContainer(
    overrides: [
      finampSettingsProvider.overrideWith((ref) => Stream.value(settings(offline: stored != null))),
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
/// each of 0, -3, -6, -10, -15, -20 and -30 dB then 5 s of silence.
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
  final config = settings(offline: true)
    ..featureChipsConfiguration = const FinampFeatureChipsConfiguration(enabled: false, features: [], migrated: true);
  await Hive.box<FinampSettings>('FinampSettings').put('FinampSettings', config);
  final container = ProviderContainer(
    overrides: [
      localThemeProvider.overrideWithValue(ColorScheme.fromSeed(seedColor: Colors.blue)),
      artwork.currentAlbumImageProvider.overrideWithValue(FinampImage.empty()),
      finampSettingsProvider.overrideWith((ref) => Stream.value(config)),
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

  test('shows offline the waveform stored with a download', () async {
    final container = await _providers(FixtureApi(), stored: fixtureWaveform);
    expect(await container.listen(waveformProvider(_trackId).future, (_, _) {}).read(), fixtureWaveform);
  });

  test('a staircase 0, 3, 6, 10, 15, 20 and 30 dB below the reference falls by the bands', () {
    // One point per sample; each step away from its edges' loudness window.
    final heights = waveformHeights(_fixtures['staircase']!, 750);
    for (final (step, height) in [(0, 1.0), (1, 0.75), (2, 0.575), (3, 0.375), (4, 0.2), (5, 0.075), (6, 0.0)]) {
      expect(heights.sublist(step * 100 + 10, step * 100 + 90), everyElement(closeTo(height, 0.05)), reason: '$step');
    }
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

  // Without a waveform, and with one in a window too short for it.
  for (final (size, waveform) in [(const Size(411, 891), null), (const Size(260, 400), fixtureWaveform)]) {
    testWidgets('keeps the usual seek bar at $size, waveform ${waveform != null}', (tester) async {
      await _showPlayer(tester, size, waveform);
      expect(_waveformPainter, findsNothing);
      expect(find.byType(Slider), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  // A short phone, 360x640, and a short landscape window, 640x340, which
  // give up the space around the waveform: the cover keeps the size it has
  // without one, and the screen overflows unless its layout counts the
  // compact waveform.
  for (final size in [const Size(360, 640), const Size(640, 340)]) {
    testWidgets('with a compact waveform at $size, the cover keeps its size and nothing overflows', (tester) async {
      await _showPlayer(tester, size, null);
      final cover = tester.getRect(find.byType(PlayerScreenAlbumImage));
      await tester.pumpWidget(const SizedBox());
      await GetIt.instance.reset();
      await _showPlayer(tester, size, fixtureWaveform);
      expect(tester.getRect(find.byType(PlayerScreenAlbumImage)), cover);
      expect(tester.getSize(_waveformPainter).height, ProgressWaveform.compactHeight);
      expect(tester.takeException(), isNull);
    });
  }
}
