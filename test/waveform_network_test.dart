import 'dart:async';
import 'dart:io';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/playon_service.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

const _trackId = BaseItemId('waveform-fixture-track');

final _waveform = [-70.0, -9.5, -21.25];

/// How long the app waits for the network to settle after a change.
const _settle = Duration(seconds: 7);

/// Long enough for the providers to rebuild after a change, in fake time.
const _rebuild = Duration(milliseconds: 1);

/// A server whose answers about the Waveform plugin are [pluginAnswers], in
/// turn, and which counts its requests.
class FixtureApi extends Fake implements JellyfinApiHelper {
  FixtureApi([List<Future<bool> Function()>? pluginAnswers]) : pluginAnswers = pluginAnswers ?? [];

  final List<Future<bool> Function()> pluginAnswers;
  final requested = <BaseItemId>[];
  var pluginAsked = 0;

  @override
  Future<bool> hasWaveformPlugin() {
    pluginAsked++;
    return pluginAnswers.isEmpty ? Future.value(true) : pluginAnswers.removeAt(0)();
  }

  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) async {
    requested.add(itemId);
    return _waveform;
  }

  @override
  Future<void> resetNetworkConnections() async {}

  @override
  Future<bool> pingLocalServer() async => false;
}

final _user = FinampUser(
  id: 'waveform-fixture-user',
  publicAddress: 'https://waveform-fixture.server',
  localAddress: 'http://192.0.2.10:8096',
  preferLocalNetwork: false,
  isLocal: false,
  accessToken: 'waveform-fixture-token',
  serverId: 'waveform-fixture-server',
);

class FixtureUserHelper extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => _user;
}

class FixturePlayOn extends Fake implements PlayOnService {
  @override
  void closeListener() {}

  @override
  Future<void> reconnectAfterNetworkChange() async {}
}

/// Records, each time the app fetches the missing waveforms, the network
/// it is on and the plugin's answer it gets, waiting as the real one does.
class FixtureSyncBuffer extends Fake implements DownloadsSyncService {
  final fills = <(FinampConnectivityState?, bool)>[];

  @override
  Future<void> downloadMissingWaveforms() async {
    final container = GetIt.instance<ProviderContainer>();
    final network = container.read(networkConnectivityProvider).value;
    await waitForWaveformPluginAnswer(container);
    fills.add((network, await container.read(waveformPluginProvider.future)));
  }

  @override
  void storeWaveform(int isarId, List<double> samples) {}
}

class FixtureDownloads extends Fake implements DownloadsService {
  @override
  final FixtureSyncBuffer syncBuffer = FixtureSyncBuffer();

  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) => null;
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
  // Offline mode as the tests set it, not the network automation.
  autoOfflineListenerActive: false,
);

/// The network the device is on, once it has settled.
var _network = FinampConnectivityState.localNetwork;

/// Moves the device to [network], which settles after [_settle].
void _moveTo(ProviderContainer container, FinampConnectivityState network) {
  _network = network;
  container.invalidate(networkConnectivityProvider);
}

/// The providers, and the app's network automation, on Wi-Fi.
Future<ProviderContainer> _start(WidgetTester tester, FixtureApi api, [Stream<FinampSettings>? settings]) async {
  _network = FinampConnectivityState.localNetwork;
  addTearDown(GetIt.instance.reset);
  final container = ProviderContainer(
    overrides: [
      finampSettingsProvider.overrideWith((ref) => settings ?? Stream.value(_settings(isOffline: false))),
      FinampUserHelper.finampCurrentUserProvider.overrideWithValue(_user),
      networkConnectivityProvider.overrideWith((ref) => Future.delayed(_settle, () => _network)),
    ],
  );
  addTearDown(container.dispose);
  await container.read(finampSettingsProvider.future);
  GetIt.instance
    ..registerSingleton<JellyfinApiHelper>(api)
    ..registerSingleton<DownloadsService>(FixtureDownloads())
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
  return container;
}

void main() {
  testWidgets('fetching the missing waveforms once the network settles takes the answer asked for then', (
    tester,
  ) async {
    final api = FixtureApi([() async => throw const SocketException('fixture: network unreachable')]);
    final container = await _start(tester, api);
    container.listen(waveformProvider(_trackId), (_, _) {});
    await tester.pump(_settle);

    _moveTo(container, FinampConnectivityState.localNetwork);
    await tester.pump(_settle + _rebuild);

    final fills = (GetIt.instance<DownloadsService>() as FixtureDownloads).syncBuffer.fills;
    expect(fills, [(FinampConnectivityState.localNetwork, false), (FinampConnectivityState.localNetwork, true)]);
  });

  testWidgets('leaving offline mode after a network loss, the fill of the restarted queues takes the new answer', (
    tester,
  ) async {
    final api = FixtureApi([
      () async => throw const SocketException('fixture: network unreachable'),
      () => Future.delayed(const Duration(seconds: 1), () => true),
    ]);
    final settings = StreamController<FinampSettings>()..add(_settings(isOffline: false));
    final container = await _start(tester, api, settings.stream);
    container.listen(waveformProvider(_trackId), (_, _) {});
    await tester.pump(_settle);
    final buffer = (GetIt.instance<DownloadsService>() as FixtureDownloads).syncBuffer;

    // Lost long enough for the network automation to turn offline mode on.
    _moveTo(container, FinampConnectivityState.none);
    await tester.pump(_settle);
    settings.add(_settings(isOffline: true));
    await tester.pump(_rebuild);

    // Back: it settles while offline mode is still on, which asks nothing;
    // then offline mode goes off, which asks again and restarts the queues.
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
}
