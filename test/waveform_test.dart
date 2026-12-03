import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:chopper/chopper.dart';
import 'package:finamp/components/PlayerScreen/progress_waveform.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rxdart/rxdart.dart';

const _trackId = BaseItemId('waveform-fixture-track');

/// Long enough for the providers to update after a change: in the tests' fake time, a pump of no duration does not let
/// Riverpod rebuild the providers that depend on what changed.
const _rebuild = Duration(milliseconds: 1);

final _waveform = WaveformDto(sampleDuration: 0.25, samples: [0.0, 0.75, 0.375]);

/// The waveform stored with the downloaded track, different from the server's.
final _downloadedWaveform = WaveformDto(sampleDuration: 0.1, samples: [0.5, 0.125, 1.0, 0.25]);

/// Holds [downloaded] as the stored waveform of [_trackId], if not null.
class FixtureDownloads extends Fake implements DownloadsService {
  FixtureDownloads([this.downloaded]);

  final WaveformDto? downloaded;

  @override
  DownloadedWaveform? getWaveformDownload({required BaseItemId itemId}) => itemId == _trackId && downloaded != null
      ? DownloadedWaveform.fromItem(item: downloaded!, isarId: DownloadStub.getHash(itemId.raw, DownloadItemType.track))
      : null;
}

/// Answers every waveform request with [answer], and records the requested ids. Answers [pluginAnswer] when asked
/// whether the server has the Waveform plugin, and counts how many times it was asked.
class FixtureApi extends Fake implements JellyfinApiHelper {
  FixtureApi(this.answer, {this.pluginAnswer = _hasPlugin});

  final Future<WaveformDto?> Function() answer;
  final Future<bool> Function() pluginAnswer;
  final requested = <BaseItemId>[];
  var pluginAsked = 0;

  @override
  Future<bool> hasWaveformPlugin() {
    pluginAsked++;
    return pluginAnswer();
  }

  @override
  Future<WaveformDto?> getWaveform({required BaseItemId itemId}) {
    requested.add(itemId);
    return answer();
  }
}

Future<bool> _hasPlugin() async => true;

/// The user logged in, by default with [_user]'s values.
final _currentUser = StateProvider<FinampUser?>((ref) => _user());

FinampUser _user({
  String serverId = 'waveform-fixture-server',
  String accessToken = 'waveform-fixture-token',
  bool isLocal = false,
}) => FinampUser(
  id: 'waveform-fixture-user',
  publicAddress: 'https://waveform-fixture.server',
  localAddress: 'http://192.0.2.10:8096',
  preferLocalNetwork: true,
  isLocal: isLocal,
  accessToken: accessToken,
  serverId: serverId,
);

FinampQueueItem _queueItem(String id) {
  final item = BaseItemDto(id: BaseItemId(id), name: id, type: 'Audio');
  return FinampQueueItem(
    item: MediaItem(id: id, title: id, extras: {'itemJson': item.toJson()}),
    source: QueueItemSource.fromBaseItem(item),
  );
}

/// A queue playing [current], with [next] after it.
class FixtureQueue extends Fake implements QueueService {
  FixtureQueue(this.current, this.next);

  FinampQueueItem current;
  final List<FinampQueueItem> next;

  FinampQueueInfo get info => FinampQueueInfo(
    id: 'waveform-fixture-queue',
    previousTracks: [],
    currentTrack: current,
    nextUp: [],
    queue: [...next],
    source: current.source,
    saveState: SavedQueueState.init,
    sourceLibrary: null,
  );

  @override
  List<FinampQueueItem> peekQueue({int? next, int previous = 0, bool current = false}) => [
    if (current) this.current,
    ...this.next.take(next ?? this.next.length),
  ];
}

FinampSettings _settings({required bool isOffline}) => FinampSettings(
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

/// Records the errors of the providers, which the app shows to the user (FinampProviderObserver).
class FailureRecorder extends ProviderObserver {
  final failures = <Object>[];

  @override
  void providerDidFail(
    ProviderBase<Object?> provider,
    Object error,
    StackTrace stackTrace,
    ProviderContainer container,
  ) {
    failures.add(error);
  }
}

/// The providers, with [api] as the server and [downloaded] as the waveform stored with the downloaded track, their
/// errors recorded by [failures].
Future<ProviderContainer> _container(
  FixtureApi api, {
  bool isOffline = false,
  WaveformDto? downloaded,
  FailureRecorder? failures,
}) async {
  GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
  GetIt.instance.registerSingleton<DownloadsService>(FixtureDownloads(downloaded));
  addTearDown(GetIt.instance.reset);
  final container = ProviderContainer(
    overrides: [
      finampSettingsProvider.overrideWith((ref) => Stream.value(_settings(isOffline: isOffline))),
      FinampUserHelper.finampCurrentUserProvider.overrideWith((ref) => ref.watch(_currentUser)),
    ],
    observers: failures == null ? const [] : [failures],
  );
  addTearDown(container.dispose);
  await container.read(finampSettingsProvider.future);
  return container;
}

/// Reads [waveformProvider] for [_trackId] after [wait], with [api] as the server and [downloaded] as the waveform
/// stored with the downloaded track.
Future<AsyncValue<WaveformDto?>> _readWaveform(
  WidgetTester tester,
  FixtureApi api, {
  bool isOffline = false,
  Duration wait = Duration.zero,
  WaveformDto? downloaded,
}) async {
  final container = await _container(api, isOffline: isOffline, downloaded: downloaded);
  final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
  await tester.pump(wait);
  return subscription.read();
}

/// Plays [_trackId].
class FixtureAudioHandler extends Fake implements MusicPlayerBackgroundTask {
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(
    MediaItem(
      id: _trackId.raw,
      title: 'Track',
      extras: {
        'itemJson': {'Id': _trackId.raw},
      },
    ),
  );
}

/// Reads [currentTrackWaveformProvider] while [_trackId] plays, its waveform being [waveform].
Future<WaveformDto?> _readCurrentWaveform(WaveformDto waveform) async {
  GetIt.instance.registerSingleton<MusicPlayerBackgroundTask>(FixtureAudioHandler());
  addTearDown(GetIt.instance.reset);
  final container = ProviderContainer(
    overrides: [waveformProvider.overrideWith((ref, itemId) async => itemId == _trackId ? waveform : null)],
  );
  addTearDown(container.dispose);
  final subscription = container.listen(currentTrackWaveformProvider, (_, _) {});
  await pumpEventQueue();
  return subscription.read();
}

void main() {
  test('parses the waveform served by the server plugin', () {
    final waveform = WaveformDto.fromJson({
      'SampleDuration': 0.25,
      'Samples': [0, 0.5, 1, 0.125],
    });

    expect(waveform.sampleDuration, 0.25);
    expect(waveform.samples, [0.0, 0.5, 1.0, 0.125]);
  });

  // A server without the plugin answers its info request with an error status, which is an answer, not a failure.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1}', true),
    // What a reverse proxy can answer for a path it does not know.
    (200, '<!DOCTYPE html><html><body>Jellyfin</body></html>', false),
    (200, '{"SampleDuration": "0.1"}', false),
    (200, '{}', false),
    (404, '', false),
    (400, '', false),
    // A refused session, a timeout or rate limit, or a failing server or proxy: nothing about the plugin.
    (401, '', null),
    (403, '', null),
    (408, '', null),
    (429, '', null),
    (500, '', null),
    (502, '<html><body>Bad Gateway</body></html>', null),
  ]) {
    test(
      'the plugin info request answered $status $body tells ${switch (hasPlugin) {
        true => 'that the plugin is there',
        false => 'that the plugin is not there',
        null => 'nothing about the plugin',
      }}',
      () async {
        final requested = <Uri>[];
        final client = ChopperClient(
          baseUrl: Uri.parse('https://waveform-fixture.server'),
          client: MockClient((request) async {
            requested.add(request.url);
            return http.Response(body, status);
          }),
          services: [JellyfinApi.create(inForeground: true, verboseLogging: false, followRedirects: false)],
        );

        final answer = await client.getService<JellyfinApi>().getWaveformInfo().then<Object?>(
          (response) => response,
          onError: (Object error) => error,
        );

        expect(requested.single.path, '/Waveform/Info');
        expect(answer, isA<Response<dynamic>>().having((response) => response.statusCode, 'statusCode', status));
        expect(JellyfinApiHelper.waveformPluginAnswer(answer! as Response<dynamic>), hasPlugin);
      },
    );
  }

  group('currentTrackWaveformProvider', () {
    test('gives the waveform of the track playing now', () async {
      expect(await _readCurrentWaveform(_waveform), same(_waveform));
    });

    for (final (description, samples) in [
      ('no sample', <double>[]),
      ('a single sample', [0.5]),
    ]) {
      test('gives null for a waveform with $description, which cannot be drawn', () async {
        expect(await _readCurrentWaveform(WaveformDto(sampleDuration: 0.1, samples: samples)), isNull);
      });
    }
  });

  group('waveformProvider', () {
    testWidgets('gives the server waveform of the track', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api);

      expect(api.requested, [_trackId]);
      expect(waveform.valueOrNull, same(_waveform));
    });

    testWidgets('gives null when the server has no waveform for the track', (tester) async {
      // What JellyfinApiHelper.getWaveform returns on a 404: no plugin, or the track is not analysed yet.
      final api = FixtureApi(() async => null);

      final waveform = await _readWaveform(tester, api);

      expect(waveform, const AsyncData<WaveformDto?>(null));
    });

    testWidgets('gives null instead of an error when the request fails', (tester) async {
      final api = FixtureApi(() async => throw const SocketException('fixture: connection reset'));

      final waveform = await _readWaveform(tester, api);

      expect(waveform, const AsyncData<WaveformDto?>(null));
    });

    testWidgets('gives null when the server does not answer in time', (tester) async {
      final api = FixtureApi(() => Completer<WaveformDto?>().future);

      final waveform = await _readWaveform(
        tester,
        api,
        wait: ProgressWaveform.fetchTimeout + const Duration(milliseconds: 1),
      );

      expect(waveform, const AsyncData<WaveformDto?>(null));
    });

    testWidgets('does not ask the server when offline', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api, isOffline: true);

      expect(api.pluginAsked, 0);
      expect(api.requested, isEmpty);
      expect(waveform, const AsyncData<WaveformDto?>(null));
    });

    testWidgets('gives the waveform stored with a downloaded track without asking the server', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api, downloaded: _downloadedWaveform);

      expect(api.pluginAsked, 0);
      expect(api.requested, isEmpty);
      expect(waveform.valueOrNull?.samples, _downloadedWaveform.samples);
    });

    testWidgets('gives the waveform stored with a downloaded track when offline', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api, isOffline: true, downloaded: _downloadedWaveform);

      expect(api.requested, isEmpty);
      expect(waveform.valueOrNull?.samples, _downloadedWaveform.samples);
    });

    testWidgets('asks the server once whether it has the Waveform plugin, for every track', (tester) async {
      final api = FixtureApi(() async => _waveform);
      final container = await _container(api);

      container.listen(waveformProvider(_trackId), (_, _) {});
      container.listen(waveformProvider(const BaseItemId('waveform-fixture-other-track')), (_, _) {});
      await tester.pump();

      expect(api.pluginAsked, 1);
      expect(api.requested, [_trackId, const BaseItemId('waveform-fixture-other-track')]);
    });

    testWidgets('asks for no waveform when the server has no Waveform plugin', (tester) async {
      final api = FixtureApi(() async => _waveform, pluginAnswer: () async => false);

      final waveform = await _readWaveform(tester, api);

      expect(api.pluginAsked, 1);
      expect(api.requested, isEmpty);
      expect(waveform, const AsyncData<WaveformDto?>(null));
    });

    testWidgets('asks again whether the server has the Waveform plugin after a login, or on another server', (
      tester,
    ) async {
      final api = FixtureApi(() async => _waveform);
      final container = await _container(api);
      container.listen(waveformProvider(_trackId), (_, _) {});
      await tester.pump();
      expect(api.pluginAsked, 1);

      // The same login, reaching the server at its local address.
      container.read(_currentUser.notifier).state = _user(isLocal: true);
      await tester.pump(_rebuild);
      expect(api.pluginAsked, 1);

      container.read(_currentUser.notifier).state = _user(accessToken: 'waveform-fixture-token-2');
      await tester.pump(_rebuild);
      expect(api.pluginAsked, 2);

      container.read(_currentUser.notifier).state = _user(
        serverId: 'waveform-fixture-server-2',
        accessToken: 'waveform-fixture-token-2',
      );
      await tester.pump(_rebuild);
      expect(api.pluginAsked, 3);
    });

    for (final (String description, Future<bool> Function() failure) in [
      ('cannot be reached', () async => throw const SocketException('fixture: network unreachable')),
      ('does not answer in time', () => Completer<bool>().future),
    ]) {
      testWidgets('asks again later whether the server has the Waveform plugin when it $description', (tester) async {
        final answers = [failure, _hasPlugin];
        final api = FixtureApi(() async => _waveform, pluginAnswer: () => answers.removeAt(0)());
        final failures = FailureRecorder();
        final container = await _container(api, failures: failures);
        final subscription = container.listen(waveformProvider(_trackId), (_, _) {});

        await tester.pump(ProgressWaveform.fetchTimeout + const Duration(milliseconds: 1));
        expect(api.requested, isEmpty);
        expect(subscription.read(), const AsyncData<WaveformDto?>(null));
        // Unknown, which is not an error to show the user.
        expect(container.read(waveformPluginProvider), const AsyncData<bool?>(null));
        expect(failures.failures, isEmpty);

        await tester.pump(ProgressWaveform.pluginRetryDelay);
        await tester.pump(_rebuild);
        expect(api.pluginAsked, 2);
        expect(api.requested, [_trackId]);
        expect(subscription.read().valueOrNull, same(_waveform));
      });
    }
  });

  test('upcomingWaveformsProvider fetches ahead again whenever the queue changes', () async {
    // With one track fetched ahead.
    expect(ProgressWaveform.prefetchedTracks, 1);
    final queue = FixtureQueue(_queueItem('playing-now'), [_queueItem('next-1'), _queueItem('next-2')]);
    final queueInfo = StateProvider<FinampQueueInfo?>((ref) => queue.info);
    GetIt.instance.registerSingleton<QueueService>(queue);
    final api = FixtureApi(() async => _waveform);
    GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
    GetIt.instance.registerSingleton<DownloadsService>(FixtureDownloads());
    addTearDown(GetIt.instance.reset);
    final container = ProviderContainer(
      overrides: [
        finampSettingsProvider.overrideWith((ref) => Stream.value(_settings(isOffline: false))),
        FinampUserHelper.finampCurrentUserProvider.overrideWith((ref) => ref.watch(_currentUser)),
        QueueService.queueProvider.overrideWith((ref) => ref.watch(queueInfo)),
      ],
    );
    addTearDown(container.dispose);
    await container.read(finampSettingsProvider.future);
    List<String> requested() => [for (final id in api.requested) id.raw];

    container.listen(upcomingWaveformsProvider, (_, _) {});
    await pumpEventQueue();
    expect(requested(), ['playing-now', 'next-1']);

    // The next track starts: its waveform was kept, only the one after it is fetched.
    queue.current = queue.next.removeAt(0);
    container.read(queueInfo.notifier).state = queue.info;
    await pumpEventQueue();
    expect(requested(), ['playing-now', 'next-1', 'next-2']);

    // Another track is put to play next.
    queue.next.insert(0, _queueItem('played-next'));
    container.read(queueInfo.notifier).state = queue.info;
    await pumpEventQueue();
    expect(requested(), ['playing-now', 'next-1', 'next-2', 'played-next']);
  });

  group('waveformPeaks', () {
    test('keeps the loudest sample of each slice', () {
      expect(waveformPeaks([0.1, 0.9, 0.2, 0.4, 0.3, 0.8, 0.0, 0.6], 4, smoothingRadius: 0), [0.9, 0.4, 0.8, 0.6]);
    });

    test('puts every sample in a slice when they do not divide evenly', () {
      expect(waveformPeaks([0.5, 0.1, 0.2, 0.7, 0.3, 0.4, 0.6], 3, smoothingRadius: 0), [0.5, 0.7, 0.6]);
    });

    test('averages each peak with its neighbours', () {
      expect(
        waveformPeaks([0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0], 7, smoothingRadius: 2),
        _closeToAll([0.2, 0.2, 0.2, 0.2, 0.2, 0.0, 0.0]),
      );
    });

    test('repeats the first and last peaks when averaging at the edges', () {
      expect(waveformPeaks([1.0, 0.0, 0.0, 0.0], 4, smoothingRadius: 2), _closeToAll([0.6, 0.4, 0.2, 0.0]));
    });

    test('keeps every sample when there are fewer than asked for', () {
      expect(waveformPeaks([0.25, 0.5], 10, smoothingRadius: 0), [0.25, 0.5]);
    });

    test('clamps values outside 0..1', () {
      expect(waveformPeaks([1.5, -0.5], 2, smoothingRadius: 0), [1.0, 0.0]);
    });

    test('gives nothing for no samples', () {
      expect(waveformPeaks([], 5, smoothingRadius: 2), isEmpty);
    });
  });
}

Matcher _closeToAll(List<double> expected) =>
    pairwiseCompare<double, double>(expected, (expected, actual) => (expected - actual).abs() < 1e-9, 'within 1e-9 of');
