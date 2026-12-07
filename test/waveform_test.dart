import 'package:chopper/chopper.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;

const _trackId = BaseItemId('waveform-fixture-track');

final _waveform = [-70.0, -9.5, -21.25];

/// A server with or without the Waveform plugin, which records the
/// waveforms asked for.
class FixtureApi extends Fake implements JellyfinApiHelper {
  FixtureApi({this.hasPlugin = true});

  final bool hasPlugin;
  final requested = <BaseItemId>[];

  @override
  Future<bool> hasWaveformPlugin() async => hasPlugin;

  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) async {
    requested.add(itemId);
    return _waveform;
  }

  @override
  Future<PublicSystemInfoResult?> loadServerPublicInfo({Duration? timeout}) async => PublicSystemInfoResult();

  @override
  Future<PublicUsersResponse> loadPublicUsers() async => PublicUsersResponse(users: []);
}

Future<ProviderContainer> _container(FixtureApi api, {bool isOffline = false}) async {
  GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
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
  // A server without the plugin answers with an error status, which is an answer.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    (200, '<!DOCTYPE html><html><body>Jellyfin</body></html>', false),
    (404, '', false),
    (502, '<html><body>Bad Gateway</body></html>', null),
  ]) {
    test('the plugin info answered $status $body tells $hasPlugin', () {
      final response = Response<dynamic>(http.Response(body, status), null);

      expect(JellyfinApiHelper.waveformPluginAnswer(response), hasPlugin);
    });
  }

  test('gives the waveform of a track from a server with the Waveform plugin', () async {
    final api = FixtureApi();

    expect(await _readWaveform(await _container(api)), _waveform);
    expect(api.requested, [_trackId]);
  });

  test('asks for no waveform from a server without the Waveform plugin', () async {
    final api = FixtureApi(hasPlugin: false);

    expect(await _readWaveform(await _container(api)), isNull);
    expect(api.requested, isEmpty);
  });
}
