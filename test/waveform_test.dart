import 'package:chopper/chopper.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;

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

/// The providers, with [api] as the server.
Future<ProviderContainer> _providers(FixtureApi api) async {
  GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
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

void main() {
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
}
