import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:chopper/chopper.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;

const _trackId = BaseItemId('waveform-fixture-track');
const _nextTrackId = BaseItemId('waveform-fixture-next-track');

final _waveform = [-70.0, -9.5, -21.25];

Future<bool> _yes() async => true;
Future<bool> _no() async => false;
Future<bool> _fails() async => throw StateError('fixture: no answer');

/// A server whose answers about the Waveform plugin are [answers], in turn,
/// the last one again after that, and which records the waveforms asked for.
class FixtureApi extends Fake implements JellyfinApiHelper {
  FixtureApi(this.answers);

  final List<Future<bool> Function()> answers;
  var pluginAsked = 0;
  final requested = <BaseItemId>[];
  var sendsWaveforms = true;

  @override
  Future<bool> hasWaveformPlugin() => answers[min(pluginAsked++, answers.length - 1)]();

  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) {
    requested.add(itemId);
    return sendsWaveforms ? Future.value(_waveform) : Completer<List<double>>().future;
  }
}

/// The user logged in; each login gives a new token.
final _user = StateProvider<FinampUser?>((ref) => _login('waveform-fixture-token'));

FinampUser _login(String token) => FinampUser(
  id: 'waveform-fixture-user',
  publicAddress: 'https://waveform-fixture.server',
  localAddress: 'http://192.0.2.10:8096',
  preferLocalNetwork: false,
  isLocal: false,
  accessToken: token,
  serverId: 'waveform-fixture-server',
);

/// A queue playing [_trackId], then [_nextTrackId].
class FixtureQueue extends Fake implements QueueService {
  @override
  List<FinampQueueItem> peekQueue({int? next, int previous = 0, bool current = false}) => [
    for (final id in [
      if (current) _trackId,
      ...[_nextTrackId].take(next ?? 1),
    ])
      FinampQueueItem(
        item: MediaItem(
          id: id.raw,
          title: id.raw,
          extras: {'itemJson': BaseItemDto(id: id, type: 'Audio').toJson()},
        ),
        source: QueueItemSource.fromBaseItem(BaseItemDto(id: id, name: id.raw, type: 'Audio')),
      ),
  ];
}

Future<ProviderContainer> _container(FixtureApi api, {bool isOffline = false}) async {
  GetIt.instance
    ..registerSingleton<JellyfinApiHelper>(api)
    ..registerSingleton<QueueService>(FixtureQueue());
  addTearDown(GetIt.instance.reset);
  final settings = FinampSettings(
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
  final container = ProviderContainer(
    overrides: [
      finampSettingsProvider.overrideWith((ref) => Stream.value(settings)),
      FinampUserHelper.finampCurrentUserProvider.overrideWith((ref) => ref.watch(_user)),
      networkConnectivityProvider.overrideWith((ref) async => FinampConnectivityState.localNetwork),
      QueueService.queueProvider.overrideWithValue(null),
      currentTrackProvider.overrideWith((ref) => Stream.value(null)),
    ],
  );
  addTearDown(container.dispose);
  await container.read(finampSettingsProvider.future);
  return container;
}

/// The waveform [container] gives for [_trackId].
Future<List<double>?> _readWaveform(ProviderContainer container) =>
    container.listen(waveformProvider(_trackId).future, (_, _) {}).read();

void main() {
  // A server without the plugin answers 404; a captive portal, a proxy or a
  // failing server tells nothing.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    (404, '', false),
    (200, '<!DOCTYPE html><html><body>Sign in to the Wi-Fi</body></html>', null),
    (302, '', null),
    (407, '', null),
    (502, '<html><body>Bad Gateway</body></html>', null),
  ]) {
    test('the plugin info answered $status $body tells $hasPlugin', () {
      final response = Response<dynamic>(http.Response(body, status), null);

      expect(JellyfinApiHelper.waveformPluginAnswer(response), hasPlugin);
    });
  }

  test('gives the waveform of a track from a server with the Waveform plugin', () async {
    final api = FixtureApi([_yes]);

    expect(await _readWaveform(await _container(api)), _waveform);
    expect(api.requested, [_trackId]);
  });

  test('asks for no waveform from a server without the Waveform plugin', () async {
    final api = FixtureApi([_no]);

    expect(await _readWaveform(await _container(api)), isNull);
    expect(api.requested, isEmpty);
  });

  test('asks a server once, so that a waveform shown stays when the network changes', () async {
    final api = FixtureApi([_yes, _fails]);
    final container = await _container(api);
    expect(await _readWaveform(container), _waveform);

    container.invalidate(networkConnectivityProvider);
    await pumpEventQueue();

    expect(container.read(waveformProvider(_trackId)).valueOrNull, _waveform);
    expect(api.pluginAsked, 1);
  });

  test('asks again a server that could not say, once the network settles', () async {
    final api = FixtureApi([_fails, _yes]);
    final container = await _container(api);
    expect(await _readWaveform(container), isNull);

    container.invalidate(networkConnectivityProvider);
    await pumpEventQueue();

    expect(container.read(waveformProvider(_trackId)).valueOrNull, _waveform);
  });

  test('asks again a server that could not say once the user logs in again', () async {
    final api = FixtureApi([_fails, _yes]);
    final container = await _container(api);
    expect(await _readWaveform(container), isNull);

    container.read(_user.notifier).state = _login('waveform-fixture-new-token');
    await pumpEventQueue();

    expect(container.read(waveformProvider(_trackId)).valueOrNull, _waveform);
  });

  for (final (String slow, Future<bool> Function() answer) in [
    ('the plugin question', () => Completer<bool>().future),
    ('the waveform', _yes),
  ]) {
    testWidgets('goes without a waveform when $slow takes longer than WaveformFetch.timeout', (tester) async {
      final api = FixtureApi([answer])..sendsWaveforms = false;
      final container = await _container(api);
      container.listen(waveformProvider(_trackId), (_, _) {});

      await tester.pump(WaveformFetch.timeout + const Duration(milliseconds: 1));

      expect(container.read(waveformProvider(_trackId)), const AsyncData<List<double>?>(null));
    });
  }

  test('fetches the waveforms of the current and next tracks ahead', () async {
    final api = FixtureApi([_yes]);
    final container = await _container(api);

    container.listen(upcomingWaveformsProvider, (_, _) {});
    await pumpEventQueue();

    expect(api.requested, [_trackId, _nextTrackId]);
  });
}
