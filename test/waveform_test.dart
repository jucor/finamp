import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:chopper/chopper.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/waveform_provider.dart';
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

final _waveform = WaveformLoudnessDto(sampleDuration: 0.25, windowDuration: 0.75, samples: [-70.0, -9.5, -21.3]);

/// Answers every waveform request with [answer], and records the requested ids. Answers [pluginAnswer] when asked
/// whether the server has the Waveform plugin, and counts how many times it was asked.
class FixtureApi extends Fake implements JellyfinApiHelper {
  FixtureApi(this.answer, {this.pluginAnswer = _hasPlugin});

  final Future<WaveformLoudnessDto?> Function() answer;
  final Future<bool> Function() pluginAnswer;
  final requested = <BaseItemId>[];
  var pluginAsked = 0;

  @override
  Future<bool> hasWaveformPlugin() {
    pluginAsked++;
    return pluginAnswer();
  }

  @override
  Future<WaveformLoudnessDto?> getWaveformLoudness({required BaseItemId itemId}) {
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

/// The providers, with [api] as the server, their errors recorded by [failures].
Future<ProviderContainer> _container(FixtureApi api, {bool isOffline = false, FailureRecorder? failures}) async {
  GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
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

/// Reads [waveformProvider] for [_trackId] after [wait], with [api] as the server.
Future<AsyncValue<WaveformLoudnessDto?>> _readWaveform(
  WidgetTester tester,
  FixtureApi api, {
  bool isOffline = false,
  Duration wait = Duration.zero,
}) async {
  final container = await _container(api, isOffline: isOffline);
  final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
  await tester.pump(wait);
  return subscription.read();
}

/// The providers with the waveforms ahead kept as the app keeps them, while [_trackId] plays with another track next,
/// [api] as the server.
Future<ProviderContainer> _keptAhead(WidgetTester tester, FixtureApi api) async {
  final queue = FixtureQueue(_queueItem(_trackId.raw), [_queueItem('waveform-fixture-next-track')]);
  GetIt.instance
    ..registerSingleton<JellyfinApiHelper>(api)
    ..registerSingleton<QueueService>(queue)
    ..registerSingleton<MusicPlayerBackgroundTask>(FixtureAudioHandler());
  addTearDown(GetIt.instance.reset);
  final container = ProviderContainer(
    overrides: [
      finampSettingsProvider.overrideWith((ref) => Stream.value(_settings(isOffline: false))),
      FinampUserHelper.finampCurrentUserProvider.overrideWith((ref) => ref.watch(_currentUser)),
      QueueService.queueProvider.overrideWith((ref) => queue.info),
    ],
  );
  addTearDown(container.dispose);
  await container.read(finampSettingsProvider.future);
  keepUpcomingWaveforms(container);
  await tester.pump(_rebuild);
  return container;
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
Future<WaveformLoudnessDto?> _readCurrentWaveform(WaveformLoudnessDto waveform) async {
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
  test('parses the loudness served by the server plugin', () {
    final waveform = WaveformLoudnessDto.fromJson({
      'SampleDuration': 0.25,
      'WindowDuration': 0.75,
      'Samples': [-70, -23.5, -9, -14.25],
    });

    expect(waveform.sampleDuration, 0.25);
    expect(waveform.windowDuration, 0.75);
    expect(waveform.samples, [-70.0, -23.5, -9.0, -14.25]);
  });

  // A track the plugin has not measured answers 404, which is an answer; any other failure tells nothing about it.
  for (final (int status, String body, String outcome) in [
    (200, '{"SampleDuration": 0.25, "WindowDuration": 0.75, "Samples": [-31.5, -12.2]}', 'its loudness'),
    // Not measured yet, or not a track the user may see.
    (404, '', 'that it has none'),
    // A refused session, a failing server or proxy, or the page that a reverse proxy can give.
    (401, '', 'nothing'),
    (500, '', 'nothing'),
    (200, '<!DOCTYPE html><html><body>Jellyfin</body></html>', 'nothing'),
  ]) {
    test(
      'the loudness request answered $status ${body.isEmpty ? '' : '$body '}tells $outcome about the track',
      () async {
        final requested = <Uri>[];
        final client = ChopperClient(
          baseUrl: Uri.parse('https://waveform-fixture.server'),
          client: MockClient((request) async {
            requested.add(request.url);
            return http.Response(
              body,
              status,
              headers: {'content-type': body.startsWith('{') ? 'application/json; charset=utf-8' : 'text/html'},
            );
          }),
          services: [JellyfinApi.create(inForeground: true, verboseLogging: false, followRedirects: false)],
        );

        final response = await client.getService<JellyfinApi>().getWaveformLoudness(
          itemId: const BaseItemId('waveform-fixture-loudness-track'),
        );
        Object? answer;
        try {
          answer = JellyfinApiHelper.waveformLoudnessAnswer(response);
        } catch (e) {
          answer = e;
        }

        expect(requested.single.path, '/Waveform/waveform-fixture-loudness-track/Loudness');
        expect(answer, switch (outcome) {
          'its loudness' => isA<WaveformLoudnessDto>().having((waveform) => waveform.samples, 'samples', [
            -31.5,
            -12.2,
          ]),
          'that it has none' => isNull,
          _ => isNot(anyOf(isNull, isA<WaveformLoudnessDto>())),
        });
      },
    );
  }

  // A server without the plugin answers its info request with an error status, which is an answer, not a failure.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    // A version of the plugin without the loudness.
    (200, '{"SampleDuration": 0.1}', false),
    // What a reverse proxy can answer for a path it does not know.
    (200, '<!DOCTYPE html><html><body>Jellyfin</body></html>', false),
    (200, '{"SampleDuration": "0.1", "LoudnessWindowDuration": "0.4"}', false),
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
      ('a single sample', [-18.5]),
    ]) {
      test('gives null for a waveform with $description, which cannot be drawn', () async {
        expect(
          await _readCurrentWaveform(WaveformLoudnessDto(sampleDuration: 0.2, windowDuration: 0.6, samples: samples)),
          isNull,
        );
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
      // What JellyfinApiHelper.getWaveformLoudness returns on a 404: no plugin, or the track is not analysed yet.
      final api = FixtureApi(() async => null);

      final waveform = await _readWaveform(tester, api);

      expect(waveform, const AsyncData<WaveformLoudnessDto?>(null));
    });

    testWidgets('gives null instead of an error when the request fails', (tester) async {
      final api = FixtureApi(() async => throw const SocketException('fixture: connection reset'));

      final waveform = await _readWaveform(tester, api);

      expect(waveform, const AsyncData<WaveformLoudnessDto?>(null));
    });

    testWidgets('gives null when the server does not answer in time', (tester) async {
      final api = FixtureApi(() => Completer<WaveformLoudnessDto?>().future);

      final waveform = await _readWaveform(tester, api, wait: WaveformFetch.timeout + const Duration(milliseconds: 1));

      expect(waveform, const AsyncData<WaveformLoudnessDto?>(null));
    });

    testWidgets('does not ask the server when offline', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api, isOffline: true);

      expect(api.pluginAsked, 0);
      expect(api.requested, isEmpty);
      expect(waveform, const AsyncData<WaveformLoudnessDto?>(null));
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
      expect(waveform, const AsyncData<WaveformLoudnessDto?>(null));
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

        await tester.pump(WaveformFetch.timeout + const Duration(milliseconds: 1));
        expect(api.requested, isEmpty);
        expect(subscription.read(), const AsyncData<WaveformLoudnessDto?>(null));
        // Unknown, which is not an error to show the user.
        expect(container.read(waveformPluginProvider), const AsyncData<bool?>(null));
        expect(failures.failures, isEmpty);

        await tester.pump(WaveformFetch.pluginRetryDelay);
        await tester.pump(_rebuild);
        expect(api.pluginAsked, 2);
        expect(api.requested, [_trackId]);
        expect(subscription.read().valueOrNull, same(_waveform));
      });
    }
  });

  test('upcomingWaveformsProvider fetches ahead again whenever the queue changes', () async {
    // With one track fetched ahead.
    expect(WaveformFetch.prefetchedTracks, 1);
    final queue = FixtureQueue(_queueItem('playing-now'), [_queueItem('next-1'), _queueItem('next-2')]);
    final queueInfo = StateProvider<FinampQueueInfo?>((ref) => queue.info);
    GetIt.instance.registerSingleton<QueueService>(queue);
    final api = FixtureApi(() async => _waveform);
    GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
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

  testWidgets('the waveform of the track playing now is there at once when the player opens, and stays', (
    tester,
  ) async {
    final api = FixtureApi(() async => _waveform);
    final container = await _keptAhead(tester, api);

    expect(api.requested, [_trackId, const BaseItemId('waveform-fixture-next-track')]);
    // The player opens: its first read has the waveform.
    expect(container.read(currentTrackWaveformProvider), same(_waveform));
    // It closes, and opens again later.
    await tester.pump(_rebuild);
    expect(container.read(currentTrackWaveformProvider), same(_waveform));
    expect(api.requested, hasLength(2));
  });
}
