import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:chopper/chopper.dart';
import 'package:finamp/components/PlayerScreen/progress_waveform.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/playon_service.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/server_info_provider.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _trackId = BaseItemId('waveform-fixture-track');

/// Long enough for the providers to update after a change: in the tests' fake time, a pump of no duration does not let
/// Riverpod rebuild the providers that depend on what changed.
const _rebuild = Duration(milliseconds: 1);

final _waveform = [-70.0, -9.5, -21.25];

/// The waveform stored with the downloaded track, different from the server's.
final _downloadedWaveform = [-16.5, -42.0, -8.25, -27.75];

/// Records, each time the app fetches the missing waveforms, the network it is on and the Waveform plugin's answer it
/// gets, as DownloadsSyncService does: once the server info asked again, if it is, has come.
class FixtureSyncBuffer extends Fake implements DownloadsSyncService {
  final fills = <(AsyncValue<FinampConnectivityState>, bool)>[];

  @override
  Future<void> downloadMissingWaveforms() async {
    final container = GetIt.instance<ProviderContainer>();
    final network = container.read(networkConnectivityProvider);
    await waitForWaveformPluginAnswer(container);
    fills.add((network, await container.read(waveformPluginProvider.future)));
  }
}

/// Holds [downloaded] as the stored waveform of [_trackId], if not null.
class FixtureDownloads extends Fake implements DownloadsService {
  FixtureDownloads([this.downloaded, this.damaged = false]);

  @override
  final FixtureSyncBuffer syncBuffer = FixtureSyncBuffer();

  final List<double>? downloaded;

  /// Whether the stored row cannot be read.
  final bool damaged;

  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) {
    if (damaged) {
      throw const FormatException('fixture: damaged row');
    }
    return itemId == _trackId && downloaded != null
        ? DownloadedLoudness(isarId: DownloadStub.getHash(itemId.raw, DownloadItemType.track), samples: downloaded!)
        : null;
  }
}

/// Answers every waveform request with [answer], and records the requested ids. Answers [pluginAnswer] when asked
/// whether the server has the Waveform plugin, and counts how many times it was asked, as for its public info. Its
/// local address cannot be reached.
class FixtureApi extends Fake implements JellyfinApiHelper {
  FixtureApi(this.answer, {this.pluginAnswer = _hasPlugin});

  final Future<List<double>> Function() answer;
  final Future<bool> Function() pluginAnswer;
  final requested = <BaseItemId>[];
  var pluginAsked = 0;
  var publicInfoAsked = 0;

  /// Whether the server's public info, or whether it has the Waveform plugin, can no longer be told.
  var publicInfoFails = false;
  var pluginFails = false;

  /// How long the server takes to give its public info.
  var publicInfoDelay = Duration.zero;

  @override
  Future<bool> hasWaveformPlugin() {
    pluginAsked++;
    return pluginFails ? Future.error(StateError('fixture: status 503')) : pluginAnswer();
  }

  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) {
    requested.add(itemId);
    return answer();
  }

  @override
  Future<PublicSystemInfoResult?> loadServerPublicInfo({Duration? timeout}) async {
    publicInfoAsked++;
    if (publicInfoDelay > Duration.zero) {
      await Future<void>.delayed(publicInfoDelay);
    }
    if (publicInfoFails) {
      throw const SocketException('fixture: network unreachable');
    }
    return PublicSystemInfoResult();
  }

  @override
  Future<PublicSystemInfoResult?> loadCustomServerPublicInfo(Uri baseUrl) => loadServerPublicInfo();

  @override
  Future<PublicUsersResponse> loadPublicUsers() async => PublicUsersResponse(users: []);

  @override
  Future<void> resetNetworkConnections() async {}

  @override
  Future<bool> pingLocalServer() async => false;
}

Future<bool> _hasPlugin() async => true;

/// The user logged in, by default with [_user]'s values.
final _currentUser = StateProvider<FinampUser?>((ref) => _user());

FinampUser _user({
  String id = 'waveform-fixture-user',
  String publicAddress = 'https://waveform-fixture.server',
  bool isLocal = false,
}) => FinampUser(
  id: id,
  publicAddress: publicAddress,
  localAddress: 'http://192.0.2.10:8096',
  preferLocalNetwork: true,
  isLocal: isLocal,
  accessToken: 'waveform-fixture-token',
  serverId: 'waveform-fixture-server',
);

class FixtureUserHelper extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => _user();
}

class FixturePlayOn extends Fake implements PlayOnService {
  @override
  void closeListener() {}

  @override
  Future<void> reconnectAfterNetworkChange() async {}
}

/// How long the app waits for the network to settle after a change, as networkConnectivityProvider does.
const _settle = Duration(seconds: 7);

/// The network the device is on, which networkConnectivityProvider tells once it has settled.
var _network = FinampConnectivityState.localNetwork;

/// Moves the device to [network], as the app's network automation sees it: at once, then settled after [_settle].
void _moveTo(ProviderContainer container, FinampConnectivityState network) {
  _network = network;
  container.invalidate(networkConnectivityProvider);
}

/// Starts the app's network automation with [container], on Wi-Fi.
Future<void> _startNetworkAutomation(WidgetTester tester, ProviderContainer container) async {
  _network = FinampConnectivityState.localNetwork;
  GetIt.instance
    ..registerSingleton<ProviderContainer>(container)
    ..registerSingleton<FinampUserHelper>(FixtureUserHelper())
    ..registerSingleton<PlayOnService>(FixturePlayOn());
  tester.binding.defaultBinaryMessenger
    ..setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['wifi'])
    ..setMockStreamHandler(
      const EventChannel('dev.fluttercommunity.plus/connectivity_status'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
  await startNetworkAutomation();
}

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
  // Offline mode as set here, never by the network automation.
  autoOfflineListenerActive: false,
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
  Stream<FinampSettings>? settings,
  List<double>? downloaded,
  bool damagedDownload = false,
  FailureRecorder? failures,
}) async {
  GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
  GetIt.instance.registerSingleton<DownloadsService>(FixtureDownloads(downloaded, damagedDownload));
  addTearDown(GetIt.instance.reset);
  final container = ProviderContainer(
    overrides: [
      finampSettingsProvider.overrideWith((ref) => settings ?? Stream.value(_settings(isOffline: isOffline))),
      FinampUserHelper.finampCurrentUserProvider.overrideWith((ref) => ref.watch(_currentUser)),
      networkConnectivityProvider.overrideWith((ref) => Future.delayed(_settle, () => _network)),
    ],
    observers: failures == null ? const [] : [failures],
  );
  addTearDown(container.dispose);
  await container.read(finampSettingsProvider.future);
  return container;
}

/// Reads [waveformProvider] for [_trackId] after [wait], with [api] as the server and [downloaded] as the waveform
/// stored with the downloaded track.
Future<AsyncValue<List<double>?>> _readWaveform(
  WidgetTester tester,
  FixtureApi api, {
  bool isOffline = false,
  Duration wait = Duration.zero,
  List<double>? downloaded,
}) async {
  final container = await _container(api, isOffline: isOffline, downloaded: downloaded);
  final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
  await tester.pump(wait);
  return subscription.read();
}

/// Reads [currentTrackWaveformProvider] while [_trackId] plays, its waveform being [waveform].
Future<List<double>?> _readCurrentWaveform(List<double> waveform) async {
  final container = ProviderContainer(
    overrides: [
      currentTrackProvider.overrideWith((ref) => Stream.value(_queueItem(_trackId.raw))),
      waveformProvider.overrideWith((ref, itemId) async => itemId == _trackId ? waveform : null),
    ],
  );
  addTearDown(container.dispose);
  final subscription = container.listen(currentTrackWaveformProvider, (_, _) {});
  await pumpEventQueue();
  return subscription.read();
}

void main() {
  test('asks the server plugin for the loudness of a track', () async {
    final requested = <Uri>[];
    final client = ChopperClient(
      baseUrl: Uri.parse('https://waveform-fixture.server'),
      client: MockClient((request) async {
        requested.add(request.url);
        return http.Response(
          '{"SampleDuration": 0.25, "WindowDuration": 0.75, "Samples": [-31.5, -12.25]}',
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
      services: [JellyfinApi.create(inForeground: true, verboseLogging: false, followRedirects: false)],
    );

    final answer = await client.getService<JellyfinApi>().getWaveformLoudness(
      itemId: const BaseItemId('waveform-fixture-loudness-track'),
    );

    expect(requested.single.path, '/Waveform/waveform-fixture-loudness-track/Loudness');
    expect(answer['Samples'], [-31.5, -12.25]);
  });

  // A server without the plugin answers its info request with an error status, which is an answer, not a failure.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    // A version of the plugin without the loudness.
    (200, '{"SampleDuration": 0.1}', false),
    // What a reverse proxy can answer for a path it does not know.
    (200, '<!DOCTYPE html><html><body>Jellyfin</body></html>', false),
    (404, '', false),
    // A refused session, or a failing server or proxy: nothing about the plugin.
    (401, '', null),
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
        expect(await _readCurrentWaveform(samples), isNull);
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

    testWidgets('gives null instead of an error when the request fails', (tester) async {
      final api = FixtureApi(() async => throw const SocketException('fixture: connection reset'));

      final waveform = await _readWaveform(tester, api);

      expect(waveform, const AsyncData<List<double>?>(null));
    });

    testWidgets('gives null when the server does not answer in time', (tester) async {
      final api = FixtureApi(() => Completer<List<double>>().future);

      final waveform = await _readWaveform(tester, api, wait: WaveformFetch.timeout + const Duration(milliseconds: 1));

      expect(waveform, const AsyncData<List<double>?>(null));
    });

    testWidgets('does not ask the server when offline', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api, isOffline: true);

      expect(api.pluginAsked, 0);
      expect(api.requested, isEmpty);
      expect(waveform, const AsyncData<List<double>?>(null));
    });

    testWidgets('gives the waveform stored with a downloaded track without asking the server', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api, downloaded: _downloadedWaveform);

      expect(api.pluginAsked, 0);
      expect(api.requested, isEmpty);
      expect(waveform.valueOrNull, _downloadedWaveform);
    });

    testWidgets('gives the waveform stored with a downloaded track when offline', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api, isOffline: true, downloaded: _downloadedWaveform);

      expect(api.requested, isEmpty);
      expect(waveform.valueOrNull, _downloadedWaveform);
    });

    testWidgets('asks the server for a track stored with too short a waveform to draw', (tester) async {
      final api = FixtureApi(() async => _waveform);

      final waveform = await _readWaveform(tester, api, downloaded: [-12.5]);

      expect(api.requested, [_trackId]);
      expect(waveform.valueOrNull, same(_waveform));
    });

    testWidgets('takes a stored waveform that cannot be read for none', (tester) async {
      final api = FixtureApi(() async => _waveform);
      final failures = FailureRecorder();
      final container = await _container(api, damagedDownload: true, failures: failures);

      final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
      await tester.pump();

      expect(subscription.read(), const AsyncData<List<double>?>(null));
      // Not an error, which the app would show at every play.
      expect(failures.failures, isEmpty);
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
      expect(waveform, const AsyncData<List<double>?>(null));
    });

    testWidgets('asks again whether the server has the Waveform plugin after another login', (tester) async {
      final api = FixtureApi(() async => _waveform);
      final container = await _container(api);
      container.listen(waveformProvider(_trackId), (_, _) {});
      await tester.pump();
      expect(api.pluginAsked, 1);

      container.read(_currentUser.notifier).state = _user(id: 'waveform-fixture-user-2');
      await tester.pump(_rebuild);
      expect(api.pluginAsked, 2);
      // The same answer: the waveform is not asked for again.
      expect(api.requested, [_trackId]);
    });

    testWidgets('asks again whether the server has the Waveform plugin when the app switches to its local address', (
      tester,
    ) async {
      final api = FixtureApi(() async => _waveform);
      final container = await _container(api);
      container.listen(waveformProvider(_trackId), (_, _) {});
      await tester.pump();

      // The same login on the same server, as the network automation switches it on reaching the local network: the
      // server info is fetched again, as for any change to the login, but not the waveform, as the answer is the same.
      container.read(_currentUser.notifier).state = _user(isLocal: true);
      await tester.pump(_rebuild);
      expect(api.pluginAsked, 2);
      expect(api.requested, [_trackId]);
    });

    for (final address in ['https://Waveform-Fixture.Server', 'https://waveform-fixture.server:443']) {
      testWidgets('asks whether the server has the Waveform plugin at an address typed as $address', (tester) async {
        final api = FixtureApi(() async => _waveform);
        final container = await _container(api);
        container.read(_currentUser.notifier).state = _user(publicAddress: address);
        final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
        await tester.pump();

        expect(api.pluginAsked, 1);
        expect(subscription.read().valueOrNull, same(_waveform));
      });
    }

    testWidgets('takes a stored server address that cannot be read for no Waveform plugin, not an error', (
      tester,
    ) async {
      final api = FixtureApi(() async => _waveform);
      final failures = FailureRecorder();
      final container = await _container(api, failures: failures);
      container.read(_currentUser.notifier).state = _user(publicAddress: 'https://[waveform-fixture');
      final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
      await tester.pump();

      expect(container.read(waveformPluginProvider), const AsyncData(false));
      expect(subscription.read(), const AsyncData<List<double>?>(null));
      expect(failures.failures, isEmpty);
    });

    testWidgets('on reconnecting, asks again whether the server has the plugin, then starts the fill with its answer', (
      tester,
    ) async {
      final answers = [() async => throw const SocketException('fixture: network unreachable'), _hasPlugin];
      final api = FixtureApi(() async => _waveform, pluginAnswer: () => answers.removeAt(0)());
      final container = await _container(api);
      await _startNetworkAutomation(tester, container);
      final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
      // Not again when the network first settles, at startup.
      await tester.pump(_settle);
      expect(api.pluginAsked, 1);
      expect(subscription.read(), const AsyncData<List<double>?>(null));

      // Not when the network is lost.
      _moveTo(container, FinampConnectivityState.none);
      await tester.pump(_settle);
      expect(api.pluginAsked, 1);

      // Once back, when the network has settled, as the app waits for before going offline or online.
      _moveTo(container, FinampConnectivityState.localNetwork);
      await tester.pump(_settle - _rebuild);
      expect(api.pluginAsked, 1);
      await tester.pump(_rebuild * 2);
      expect(api.pluginAsked, 2);
      expect(subscription.read().valueOrNull, same(_waveform));

      // And the fill of the missing waveforms, each time the network settles on a usable connection: on reconnecting,
      // with the answer asked again, not the one kept while it was asked.
      final fills = (GetIt.instance<DownloadsService>() as FixtureDownloads).syncBuffer.fills;
      expect(
        [for (final (network, plugin) in fills) (network.isLoading, network.value, plugin)],
        [(false, FinampConnectivityState.localNetwork, false), (false, FinampConnectivityState.localNetwork, true)],
      );
    });

    testWidgets('leaving offline mode after a network loss, the fill of the restarted queues takes the new answer', (
      tester,
    ) async {
      final answers = [
        () async => throw const SocketException('fixture: network unreachable'),
        () => Future.delayed(const Duration(seconds: 1), () => true),
      ];
      final api = FixtureApi(() async => _waveform, pluginAnswer: () => answers.removeAt(0)());
      final settings = StreamController<FinampSettings>()..add(_settings(isOffline: false));
      final container = await _container(api, settings: settings.stream);
      await _startNetworkAutomation(tester, container);
      container.listen(waveformProvider(_trackId), (_, _) {});
      await tester.pump(_settle);
      expect(container.read(waveformPluginProvider), const AsyncData(false));
      final buffer = (GetIt.instance<DownloadsService>() as FixtureDownloads).syncBuffer;

      // Lost long enough for the network automation to turn offline mode on, as it does by default.
      _moveTo(container, FinampConnectivityState.none);
      await tester.pump(_settle);
      settings.add(_settings(isOffline: true));
      await tester.pump(_rebuild);

      // Back: the network settles while offline mode is still on, which asks nothing, then the automation turns it
      // off, which asks the server again and restarts the queues, whose fill takes the new answer.
      _moveTo(container, FinampConnectivityState.localNetwork);
      await tester.pump(_settle);
      expect(api.pluginAsked, 1);
      settings.add(_settings(isOffline: false));
      await tester.pump(_rebuild);
      unawaited(buffer.downloadMissingWaveforms());
      await tester.pump(const Duration(seconds: 2));
      expect(api.pluginAsked, 2);
      expect(buffer.fills.last.$2, isTrue);
    });

    testWidgets('asks again once the network has settled, however often it changed', (tester) async {
      final api = FixtureApi(() async => _waveform);
      final container = await _container(api);
      await _startNetworkAutomation(tester, container);
      container.listen(waveformProvider(_trackId), (_, _) {});
      await tester.pump(_settle);
      expect(api.pluginAsked, 1);

      for (final network in [FinampConnectivityState.none, FinampConnectivityState.localNetwork]) {
        for (var change = 0; change < 3; change++) {
          _moveTo(container, network);
          await tester.pump(const Duration(seconds: 2));
        }
      }
      await tester.pump(_settle);
      expect(api.pluginAsked, 2);
      expect(api.publicInfoAsked, 2);
      expect(api.requested, [_trackId]);
    });

    testWidgets('takes the Waveform plugin of a server whose info comes after WaveformFetch.timeout', (tester) async {
      final api = FixtureApi(() async => _waveform)
        ..publicInfoDelay = WaveformFetch.timeout + const Duration(seconds: 1);
      final container = await _container(api);
      final subscription = container.listen(waveformProvider(_trackId), (_, _) {});

      await tester.pump(WaveformFetch.timeout + const Duration(seconds: 2));

      expect(subscription.read().valueOrNull, same(_waveform));
    });

    testWidgets('takes the Waveform plugin of a server asked again after it answered too late', (tester) async {
      final answers = [() => Future.delayed(const Duration(seconds: 6), () => true), _hasPlugin];
      final api = FixtureApi(() async => _waveform, pluginAnswer: () => answers.removeAt(0)());
      final container = await _container(api);
      final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
      await tester.pump(const Duration(seconds: 7));

      // As on reconnecting.
      container.invalidate(serverInfoProvider);
      await tester.pump(_rebuild);

      expect(api.pluginAsked, 2);
      expect(subscription.read().valueOrNull, same(_waveform));
    });

    testWidgets('does not keep the server info waiting for a plugin that does not answer', (tester) async {
      final api = FixtureApi(() async => _waveform, pluginAnswer: () => Completer<bool>().future);
      final container = await _container(api);
      final serverInfo = container.listen(currentServerInfoProvider, (_, _) {});
      container.listen(waveformProvider(_trackId), (_, _) {});

      await tester.pump(const Duration(seconds: 6));

      // The drawer shows the server's name.
      expect(serverInfo.read().value, isNotNull);
      expect(container.read(waveformPluginProvider), const AsyncData(false));
    });

    for (final (String failure, void Function(FixtureApi) failing) in [
      ('its public info cannot be fetched', (api) => api.publicInfoFails = true),
      ('it cannot tell whether it has the plugin', (api) => api.pluginFails = true),
    ]) {
      testWidgets('keeps the Waveform plugin of a server asked again when $failure', (tester) async {
        final api = FixtureApi(() async => _waveform);
        final failures = FailureRecorder();
        final container = await _container(api, failures: failures);
        final subscription = container.listen(waveformProvider(_trackId), (_, _) {});
        final serverInfo = container.listen(currentServerInfoProvider, (_, _) {});
        await tester.pump();
        failing(api);

        // As on reconnecting.
        container.invalidate(serverInfoProvider);
        await tester.pump(_rebuild);

        expect(api.publicInfoAsked, 2);
        expect(container.read(waveformPluginProvider), const AsyncData(true));
        // The waveform shown stays, without another request, and the drawer keeps the server's info.
        expect(subscription.read().valueOrNull, same(_waveform));
        expect(api.requested, [_trackId]);
        expect(serverInfo.read().value, isNotNull);
        expect(failures.failures, isEmpty);
      });
    }

    for (final (String description, Future<bool> Function() failure) in [
      ('cannot be reached', () async => throw const SocketException('fixture: network unreachable')),
      ('answers too late', () => Future.delayed(const Duration(hours: 7), () => false)),
    ]) {
      testWidgets('does not ask again on a timer whether the server has the Waveform plugin when it $description', (
        tester,
      ) async {
        final api = FixtureApi(() async => _waveform, pluginAnswer: failure);
        final failures = FailureRecorder();
        final container = await _container(api, failures: failures);
        final subscription = container.listen(waveformProvider(_trackId), (_, _) {});

        await tester.pump(const Duration(hours: 6));
        expect(api.pluginAsked, 1);
        // Off until it is asked again, and not an error to show the user.
        expect(api.requested, isEmpty);
        expect(subscription.read(), const AsyncData<List<double>?>(null));
        expect(container.read(waveformPluginProvider), const AsyncData(false));
        expect(failures.failures, isEmpty);

        // Nor once a late answer has come.
        await tester.pump(const Duration(hours: 2));
        expect(api.pluginAsked, 1);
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

  group('waveformHeight', () {
    // The spec's bands of height for each loudness below the track's reference, and the middle of each, aimed at.
    for (final (double decibels, double low, double high, double middle) in [
      (0, 1, 1, 1),
      (3, 0.65, 0.85, 0.75),
      (6, 0.45, 0.70, 0.575),
      (10, 0.25, 0.50, 0.375),
      (15, 0.10, 0.30, 0.20),
      (20, 0, 0.15, 0.075),
      (30, 0, 0, 0),
    ]) {
      test('is ${middle.toStringAsFixed(3)}, the middle of its band, $decibels dB below the reference', () {
        expect(waveformHeight(decibels), allOf(closeTo(middle, 1e-9), inInclusiveRange(low, high)));
      });
    }

    test('is full height above the reference, and flat 30 dB or more below it', () {
      expect(waveformHeight(-4.5), 1);
      expect(waveformHeight(47.5), 0);
      expect(waveformHeight(double.infinity), 0);
    });

    test('falls continuously, never rises, and falls less and less steeply below the reference', () {
      // Every 0.01 dB, from 5 dB above the reference.
      final heights = [for (var i = -500; i <= 4000; i++) waveformHeight(i / 100)];
      for (var i = 1; i < heights.length; i++) {
        expect(heights[i], inInclusiveRange(0, heights[i - 1]));
        expect(heights[i - 1] - heights[i], lessThan(0.001), reason: 'no jump');
        if (i >= 502) {
          // Convex from the reference down: each step down no larger than the one before.
          expect(heights[i - 1] - heights[i], lessThanOrEqualTo(heights[i - 2] - heights[i - 1] + 1e-12));
        }
      }
    });
  });

  group('waveformHeights', () {
    test('combines the samples of each point by averaging their power', () {
      // The reference is the loudness of the first three points; the last one averages -14 and -24 LUFS in power.
      final heights = waveformHeights([-8.0, -8.0, -8.0, -8.0, -8.0, -8.0, -14.0, -24.0], 4);

      expect(heights, hasLength(4));
      expect(heights.take(3), [1, 1, 1]);
      final average = 10 * log(((pow(10, -1.4) + pow(10, -2.4)) / 2)) / ln10;
      expect(heights[3], closeTo(waveformHeight(-8 - average), 1e-9));
      // Neither the mean of the decibels nor the loudest sample.
      expect(heights[3], isNot(closeTo(waveformHeight(11), 0.01)));
      expect(heights[3], isNot(closeTo(waveformHeight(6), 0.01)));
    });

    test('puts every sample in a point when they do not divide evenly', () {
      // Points of 2, 2 and 3 samples.
      final heights = waveformHeights([-9.0, -9.0, -9.0, -9.0, -19.0, -19.0, -29.0], 3);

      final last = 10 * log((2 * pow(10, -1.9) + pow(10, -2.9)) / 3) / ln10;
      expect(heights, hasLength(3));
      expect(heights[0], 1);
      expect(heights[1], 1);
      expect(heights[2], closeTo(waveformHeight(-9 - last), 1e-9));
    });

    test('works out the heights of a track once for each number of points', () {
      final loudness = [-12.5, -30.0, -18.25, -9.75, -22.0];

      final heights = waveformHeights(loudness, 4);

      // The painter is made anew at every position update, with the same loudness.
      expect(waveformHeights(loudness, 4), same(heights));
      expect(waveformHeights(loudness, 3), hasLength(3));
      expect(waveformHeights(List.of(loudness), 4), heights);
    });

    test('keeps every sample when there are fewer than asked for', () {
      expect(waveformHeights([-9.0, -19.0], 10), hasLength(2));
    });
  });

  // Acceptance tests, on the loudness that ffmpeg's ebur128 filter measures, as the server does, in pink noise at set
  // levels, measured as in a 300 px waveform. test/waveform_loudness_fixtures.json holds the series, in the server's
  // form: value k is the filter's M at (k + 3) x 0.1 s, one decimal, -70 for silence and below; the first value and
  // the last ones, past whole windows, are those of the nearest whole window. Each fixture is segments of pink noise,
  // the i-th at a level of L dB, and of silence, then 48 kHz stereo in 32-bit float WAV, so that nothing clips:
  //   anoisesrc=d=10:c=pink:r=48000:a=0.25:s=<1000 + i>,volume=<L + 12.65>dB[si];
  //   anullsrc=r=48000:cl=mono,atrim=duration=5[si]; [s0]...[sn]concat=n=<n + 1>:v=0:a=1,aformat=channel_layouts=stereo
  //   ffmpeg -i <wav> -af ebur128=framelog=info -f null -
  // +12.65 dB brings the noise to the reference level, -14 LUFS. 'pulsing' adds tremolo=f=2:d=0.8 after the concat.
  group('a waveform drawn from the loudness', () {
    final fixtures =
        (jsonDecode(File('test/waveform_loudness_fixtures.json').readAsStringSync()) as Map<String, dynamic>).map(
          (name, samples) =>
              MapEntry(name, [for (final sample in samples as List<dynamic>) (sample as num).toDouble()]),
        );
    final count = (300 / ProgressWaveform.pointSpacing).floor() + 1;

    /// The heights of the points drawn from [samples] in a 300 px waveform, between [from] and [to] seconds, leaving out
    /// the loudness window around each change of level.
    List<double> heightsBetween(List<double> samples, double from, double to) {
      final heights = waveformHeights(samples, count);
      return [
        for (var i = 0; i < heights.length; i++)
          if (i * samples.length ~/ heights.length * 0.1 >= from + 0.5 &&
              (i + 1) * samples.length ~/ heights.length * 0.1 <= to - 0.5)
            heights[i],
      ];
    }

    double median(List<double> values) => (List.of(values)..sort())[values.length ~/ 2];

    test('a staircase 0, 3, 6, 10, 15, 20 and 30 dB below the reference, then silence, falls by the bands', () {
      final staircase = fixtures['staircase']!;
      final medians = <double>[];
      for (final (int step, double low, double high, double middle) in [
        (0, 1, 1, 1),
        (1, 0.65, 0.85, 0.75),
        (2, 0.45, 0.70, 0.575),
        (3, 0.25, 0.50, 0.375),
        (4, 0.10, 0.30, 0.20),
        (5, 0, 0.15, 0.075),
        (6, 0, 0, 0),
      ]) {
        final heights = heightsBetween(staircase, step * 10, step * 10 + 10);
        expect(heights, hasLength(greaterThan(10)));
        expect(heights, everyElement(closeTo(middle, 0.05)), reason: 'step $step');
        // The bands of 0 and 30 dB are single values, which the noise wavers around.
        if (step > 0 && step < 6) {
          expect(heights, everyElement(inInclusiveRange(low - 1e-9, high + 1e-9)), reason: 'step $step');
        }
        medians.add(median(heights));
      }
      expect(medians.first, greaterThan(0.99));
      expect(medians.last, lessThan(0.005));
      for (var i = 1; i < medians.length; i++) {
        expect(medians[i], lessThan(medians[i - 1]), reason: 'step $i');
      }
      expect(heightsBetween(staircase, 70, 75), everyElement(0));
    });

    test('a quiet intro 20 dB below the rest stands out, and ends where it ends', () {
      final quietIntro = fixtures['quietIntro']!;

      expect(heightsBetween(quietIntro, 0, 15), everyElement(lessThanOrEqualTo(0.15)));
      expect(heightsBetween(quietIntro, 15, 75), everyElement(greaterThanOrEqualTo(0.9)));
      // Drawn 300 px wide and 48 high, 15 s of 75 s is at 60 px, and a point every 2 px: the silhouette crosses half
      // height within a point of 60 px, under it at 58 px and over 0.9 of the height from 62 px, and the intro is drawn
      // under 0.15 of the height up to 56 px.
      final painter = WaveformPainter(
        samples: quietIntro,
        progress: 0,
        buffered: 0,
        playedColor: const Color(0xFFE0A030),
        bufferedColor: const Color(0x80101820),
        unplayedColor: const Color(0x59101820),
      );
      expect(
        (Canvas canvas) => painter.paint(canvas, const Size(300, 48)),
        paints..path(
          includes: [
            for (final x in [62.0, 100.0, 200.0, 299.5]) ...[Offset(x, 2.5), Offset(x, 45.5)],
          ],
          excludes: [
            for (final x in [0.5, 20.0, 40.0, 56.0]) ...[Offset(x, 20.3), Offset(x, 27.7)],
            ...[const Offset(58, 12.5), const Offset(58, 35.5)],
          ],
        ),
      );
    });

    test('a loud part that pulses with a beat fills the waveform', () {
      // A beat a second, the noise falling to a tenth between beats, drawn as a 4-minute track is in 300 px: 1.6 s a
      // point, so each point averages more than a beat. A reference taken from the loudness before averaging, louder
      // than any point, would draw it at about three quarters of the height.
      final pulsing = fixtures['pulsing']!;

      final heights = waveformHeights(pulsing, (pulsing.length * 0.1 / 1.6).round());

      expect(median(heights), greaterThanOrEqualTo(0.9));
    });

    test('a half-second burst 10 dB above the rest does not flatten it', () {
      final spike = fixtures['spike']!;

      expect([
        ...heightsBetween(spike, 0, 29.25),
        ...heightsBetween(spike, 31.25, 60),
      ], everyElement(greaterThanOrEqualTo(0.8)));
    });

    test('the same music 15 dB quieter draws the same', () {
      final quieter = waveformHeights(fixtures['staircase15dBQuieter']!, count);

      expect(quieter.reduce(max), greaterThan(0.95));
      expect(
        quieter,
        pairwiseCompare<double, double>(
          waveformHeights(fixtures['staircase']!, count),
          (expected, actual) => (expected - actual).abs() <= 0.05,
          'within 0.05 of',
        ),
      );
    });

    test('the painter draws each point at its height, mirrored, in the played, buffered and other colours', () {
      // 10 s at the reference, then 10 s 12 dB below it.
      final loudness = [...List.filled(100, -12.0), ...List.filled(100, -24.0)];
      const size = Size(300, 48);
      const played = Color(0xFFE0A030);
      const buffered = Color(0x80101820);
      const unplayed = Color(0x59101820);
      final painter = WaveformPainter(
        samples: loudness,
        progress: 0.25,
        buffered: 0.5,
        playedColor: played,
        bufferedColor: buffered,
        unplayedColor: unplayed,
      );
      // Half of 0.305 x 48 above and below the centre line after 150 px, the full height before.
      final half = waveformHeight(12) * size.height / 2;
      final inside = [
        for (final x in [10.0, 60.0, 140.0]) ...[Offset(x, 0.5), Offset(x, 47.5)],
        for (final x in [160.0, 220.0, 290.0]) ...[Offset(x, 24 - half + 0.5), Offset(x, 24 + half - 0.5)],
      ];
      final outside = [
        for (final x in [160.0, 220.0, 290.0]) ...[Offset(x, 24 - half - 0.5), Offset(x, 24 + half + 0.5)],
      ];

      expect(
        (Canvas canvas) => painter.paint(canvas, size),
        paints
          ..save()
          ..clipRect(rect: const Rect.fromLTRB(0, 0, 75, 48))
          ..path(color: played, includes: inside, excludes: outside)
          ..restore()
          ..save()
          ..clipRect(rect: const Rect.fromLTRB(75, 0, 150, 48))
          ..path(color: buffered, includes: inside, excludes: outside)
          ..restore()
          ..save()
          ..clipRect(rect: const Rect.fromLTRB(150, 0, 300, 48))
          ..path(color: unplayed, includes: inside, excludes: outside)
          ..restore(),
      );
      expect(half, closeTo(7.32, 0.01));
    });

    test('the painter draws nothing narrower than two points', () {
      final painter = WaveformPainter(
        samples: [-12.0, -24.0],
        progress: 0.5,
        buffered: 0.5,
        playedColor: const Color(0xFFE0A030),
        bufferedColor: const Color(0x80101820),
        unplayedColor: const Color(0x59101820),
      );

      expect(
        (Canvas canvas) => painter.paint(canvas, const Size(ProgressWaveform.pointSpacing - 0.5, 48)),
        paintsNothing,
      );
    });

    test('a silent track draws only the centre line', () {
      final silence = fixtures['silence']!;
      expect(silence, everyElement(-70));
      final heights = waveformHeights(silence, count);
      expect(heights, hasLength(silence.length));
      expect(heights, everyElement(0));

      const size = Size(300, 48);
      const played = Color(0xFFE0A030);
      const buffered = Color(0x80101820);
      const unplayed = Color(0x59101820);
      final painter = WaveformPainter(
        samples: silence,
        progress: 0.25,
        buffered: 0.5,
        playedColor: played,
        bufferedColor: buffered,
        unplayedColor: unplayed,
      );
      final offCentre = [
        for (var x = 1.0; x < size.width; x += 10) ...[Offset(x, 23.4), Offset(x, 24.6)],
      ];

      expect(
        (Canvas canvas) => painter.paint(canvas, size),
        paints
          ..clipRect(rect: const Rect.fromLTRB(0, 0, 75, 48))
          ..path(color: played, excludes: offCentre)
          ..line(color: played)
          ..clipRect(rect: const Rect.fromLTRB(75, 0, 150, 48))
          ..path(color: buffered, excludes: offCentre)
          ..line(color: buffered)
          ..clipRect(rect: const Rect.fromLTRB(150, 0, 300, 48))
          ..path(color: unplayed, excludes: offCentre)
          ..line(color: unplayed),
      );
    });
  });
}
