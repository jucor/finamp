import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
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
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/metadata_provider.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/radio_service_helper.dart';
import 'package:finamp/services/theme_provider.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:rxdart/rxdart.dart';
import 'package:visibility_detector/visibility_detector.dart';

final _waveform = [-31.5, -12.0, -9.25, -15.5, -24.0, -10.75];

final _song = BaseItemDto(
  id: const BaseItemId('waveform-player-track'),
  name: 'Waveform fixture',
  type: 'Audio',
  userData: UserItemDataDto(playbackPositionTicks: 0, playCount: 0, isFavorite: false, played: false),
);

/// A queue of one track, 3 min long.
class FixtureQueue extends Fake implements QueueService {
  late final track = FinampQueueItem(
    item: MediaItem(
      id: _song.id.raw,
      title: _song.name!,
      duration: const Duration(minutes: 3),
      extras: {'itemJson': _song.toJson()},
    ),
    source: QueueItemSource.fromBaseItem(_song),
  );
  late final info = FinampQueueInfo(
    id: 'waveform-fixture',
    previousTracks: [],
    currentTrack: track,
    nextUp: [],
    queue: [],
    source: track.source,
    saveState: SavedQueueState.init,
    sourceLibrary: null,
  );
  late final current = BehaviorSubject<FinampQueueItem?>.seeded(track);
  late final queue = BehaviorSubject<FinampQueueInfo?>.seeded(info);
  final order = BehaviorSubject.seeded(FinampPlaybackOrder.linear);
  final loop = BehaviorSubject.seeded(FinampLoopMode.none);
  final speed = BehaviorSubject.seeded(1.0);

  @override
  FinampQueueInfo getQueue() => info;
  @override
  BehaviorSubject<FinampQueueInfo?> getQueueStream() => queue;
  @override
  BehaviorSubject<FinampQueueItem?> getCurrentTrackStream() => current;
  @override
  FinampQueueItem? getCurrentTrack() => track;
  @override
  List<FinampQueueItem> peekQueue({int? next, int previous = 0, bool current = false}) => [];
  @override
  FinampPlaybackOrder get playbackOrder => order.value;
  @override
  FinampLoopMode get loopMode => loop.value;
  @override
  double get playbackSpeed => speed.value;
  @override
  BehaviorSubject<FinampPlaybackOrder> getPlaybackOrderStream() => order;
  @override
  BehaviorSubject<FinampLoopMode> getLoopModeStream() => loop;
  @override
  BehaviorSubject<double> getPlaybackSpeedStream() => speed;
}

/// The player, which records the seeks.
class FixtureAudio extends Fake implements MusicPlayerBackgroundTask {
  final seeks = <Duration>[];
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(null);
  @override
  final playbackState = BehaviorSubject.seeded(PlaybackState());
  @override
  final fadeState = BehaviorSubject.seeded(FadeState(fadeVolume: 1));
  @override
  final ValueNotifier<SleepTimer?> timer = ValueNotifier(null);
  @override
  double get speed => 1;
  @override
  Future<List<FinampOutputRoute>> getRoutes() async => [];
  @override
  Future<void> seek(Duration position) async => seeks.add(position);
}

class FixtureDownloads extends Fake implements DownloadsService {
  @override
  final syncBuffer = FixtureSyncBuffer();
  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) => null;
  @override
  bool? isFavorite(BaseItemDto item) => false;
  @override
  DownloadItemStatus getStatus(DownloadStub stub, int? recursive) => DownloadItemStatus.notNeeded;
  @override
  final statusProvider = Provider.family.autoDispose<DownloadItemStatus, (DownloadStub, int?)>(
    (ref, arguments) => DownloadItemStatus.notNeeded,
  );
}

class FixtureSyncBuffer extends Fake implements DownloadsSyncService {
  @override
  void storeWaveform(int isarId, List<double> samples) {}
}

class FixtureMetadata extends Fake implements MetadataProvider {
  @override
  BaseItemDto get item => _song;
  @override
  bool get hasLyrics => false;
  @override
  bool get qualifiesForPlaybackSpeedControl => false;
}

class FixtureUser extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class FixtureCache extends Fake implements BaseCacheManager {}

class FixtureAudioHelper extends Fake implements AudioServiceHelper {}

class FixtureApi extends Fake implements JellyfinApiHelper {}

/// A server with the Waveform plugin, which records the waveforms asked for.
class WaveformApi extends Fake implements JellyfinApiHelper {
  final requested = <String>[];
  @override
  Future<bool> hasWaveformPlugin() async => true;
  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) async {
    requested.add(itemId.raw);
    return _waveform;
  }
}

FinampQueueItem _queueItem(String id) {
  final item = BaseItemDto(id: BaseItemId(id), name: id, type: 'Audio');
  return FinampQueueItem(
    item: MediaItem(id: id, title: id, duration: const Duration(minutes: 3), extras: {'itemJson': item.toJson()}),
    source: QueueItemSource.fromBaseItem(item),
  );
}

/// Plays [tracks] in turn, from the first.
class PlayingQueue extends Fake implements QueueService {
  PlayingQueue(this.tracks);

  final List<FinampQueueItem> tracks;

  FinampQueueInfo get info => FinampQueueInfo(
    id: 'waveform-fixture-queue',
    previousTracks: [],
    currentTrack: tracks.first,
    nextUp: [],
    queue: tracks.sublist(1),
    source: tracks.first.source,
    saveState: SavedQueueState.init,
    sourceLibrary: null,
  );

  @override
  List<FinampQueueItem> peekQueue({int? next, int previous = 0, bool current = false}) => [
    if (current) tracks.first,
    ...tracks.skip(1).take(next ?? 0),
  ];
}

FinampSettings _settings({bool isOffline = true}) => FinampSettings(
  downloadLocations: [],
  downloadLocationsMap: {},
  tabSortBy: {},
  tabSortOrder: {},
  homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
  featureChipsConfiguration: const FinampFeatureChipsConfiguration(enabled: false, features: [], migrated: true),
  gridImageSize: 160,
  homeScreenImageSize: 160,
  deviceId: 'waveform-player-layout-test',
  isOffline: isOffline,
  hidePlayerBottomActions: false,
  useCoverAsBackground: false,
  enableVibration: false,
);

final _waveformPainter = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is WaveformPainter);

/// The largest overflow on each side of the player screen at [size], the
/// current track's waveform being [waveform], after [check] while it shows.
Future<Map<String, double>> _playerScreen(
  WidgetTester tester,
  Size size,
  List<double>? waveform, [
  Future<void> Function(FixtureAudio audio)? check,
]) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await GetIt.instance.reset();
  final audio = FixtureAudio();
  final queue = FixtureQueue();
  audio.mediaItem.add(queue.track.item);
  GetIt.instance
    ..registerSingleton<MusicPlayerBackgroundTask>(audio)
    ..registerSingleton<QueueService>(queue)
    ..registerSingleton<FinampUserHelper>(FixtureUser())
    ..registerSingleton<DownloadsService>(FixtureDownloads())
    ..registerSingleton<AudioServiceHelper>(FixtureAudioHelper())
    ..registerSingleton<JellyfinApiHelper>(FixtureApi());
  final settings = _settings();
  await Hive.box<FinampSettings>('FinampSettings').put('FinampSettings', settings);
  final container = ProviderContainer(
    overrides: [
      localThemeProvider.overrideWithValue(ColorScheme.fromSeed(seedColor: Colors.blue)),
      artwork.currentAlbumImageProvider.overrideWithValue(FinampImage.empty()),
      finampSettingsProvider.overrideWith((ref) => Stream.value(settings)),
      currentTrackMetadataProvider.overrideWithValue(AsyncValue.data(FixtureMetadata())),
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
    await AudioService.init(builder: BaseAudioHandler.new, cacheManager: FixtureCache());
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

  testWidgets('keeps the waveforms ahead with the player closed, and shows the next one at once', (tester) async {
    final queue = PlayingQueue([
      for (final id in ['track-1', 'track-2', 'track-3']) _queueItem(id),
    ]);
    final api = WaveformApi();
    final audio = FixtureAudio()..mediaItem.add(queue.tracks.first.item);
    GetIt.instance
      ..registerSingleton<MusicPlayerBackgroundTask>(audio)
      ..registerSingleton<QueueService>(queue)
      ..registerSingleton<JellyfinApiHelper>(api)
      ..registerSingleton<DownloadsService>(FixtureDownloads());
    final queueInfo = StateProvider((ref) => queue.info);
    final container = ProviderContainer(
      overrides: [
        finampSettingsProvider.overrideWith((ref) => Stream.value(_settings(isOffline: false))),
        FinampUserHelper.finampCurrentUserProvider.overrideWithValue(
          FinampUser(
            id: 'waveform-player-user',
            publicAddress: 'https://waveform-player.server',
            localAddress: 'http://192.0.2.30:8096',
            preferLocalNetwork: false,
            isLocal: false,
            accessToken: 'waveform-player-token',
            serverId: 'waveform-player-server',
          ),
        ),
        networkConnectivityProvider.overrideWith((ref) async => FinampConnectivityState.localNetwork),
        QueueService.queueProvider.overrideWith((ref) => ref.watch(queueInfo)),
        currentTrackProvider.overrideWith((ref) => Stream.value(ref.watch(queueInfo).currentTrack)),
      ],
    );
    addTearDown(container.dispose);
    Future<void> showSeekBar(bool shown) => tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: shown ? const ProgressSlider() : null),
        ),
      ),
    );
    await showSeekBar(true);
    await tester.pump();

    // The player closes, then the next track starts.
    await showSeekBar(false);
    queue.tracks.removeAt(0);
    audio.mediaItem.add(queue.tracks.first.item);
    container.read(queueInfo.notifier).state = queue.info;
    await tester.pump();
    await showSeekBar(true);

    expect(_waveformPainter, findsOneWidget);
    expect(api.requested, ['track-1', 'track-2', 'track-3']);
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
    testWidgets('the player screen does not overflow with a waveform at $size', (tester) async {
      expect(await _playerScreen(tester, size, _waveform), isEmpty);
    });
  }
}
