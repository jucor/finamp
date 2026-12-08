import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:isar/isar.dart';

final _waveform = [-70.0, -9.5, -21.25];

/// Records the waveforms asked for.
class FixtureApi extends Fake implements JellyfinApiHelper {
  final requested = <String>[];

  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) async {
    requested.add(itemId.raw);
    return _waveform;
  }
}

class FixtureUserHelper extends Fake implements FinampUserHelper {}

class FixtureTaskQueue extends Fake implements IsarTaskQueue {
  @override
  Future<void> remove(DownloadItem item) async {}
}

class FixtureDownloads extends Fake implements DownloadsService {
  @override
  final downloadTaskQueue = FixtureTaskQueue();

  @override
  void updateItemState(DownloadItem item, DownloadItemState newState, {bool alwaysPut = false}) =>
      GetIt.instance<Isar>().downloadItems.putSync(item..state = newState);

  @override
  late final DownloadsSyncService syncBuffer;

  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) =>
      GetIt.instance<Isar>().downloadedLoudness.getSync(DownloadStub.getHash(itemId.raw, DownloadItemType.track));
}

/// The Isar library the app ships for each desktop platform. Finamp has no
/// other Isar test; Isar's own way downloads one from GitHub at test time.
Map<Abi, String> _isarLibraries() {
  final config = File('.dart_tool/package_config.json').absolute;
  final packages = (jsonDecode(config.readAsStringSync()) as Map<String, dynamic>)['packages'] as List<dynamic>;
  final rootUri = packages.cast<Map<String, dynamic>>().firstWhere((p) => p['name'] == 'isar_flutter_libs')['rootUri'];
  final package = config.uri.resolve(rootUri.toString().endsWith('/') ? '$rootUri' : '$rootUri/');
  final macos = package.resolve('macos/libisar.dylib').toFilePath();
  return {
    Abi.linuxX64: package.resolve('linux/libisar.so').toFilePath(),
    Abi.macosArm64: macos,
    Abi.macosX64: macos,
    Abi.windowsX64: package.resolve('windows/isar.dll').toFilePath(),
  };
}

/// A track in [isar], downloaded or being downloaded.
DownloadItem _track(Isar isar, String id) {
  final track = DownloadStub.fromItem(
    type: DownloadItemType.track,
    item: BaseItemDto(id: BaseItemId(id), name: id, type: 'Audio'),
  ).asItem(null)..state = DownloadItemState.enqueued;
  isar.writeTxnSync(() => isar.downloadItems.putSync(track));
  return track;
}

Future<void> _putSettings({bool isOffline = false, bool requireWifi = true}) =>
    Hive.box<FinampSettings>('FinampSettings').put(
      'FinampSettings',
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {},
        tabSortOrder: {},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 160,
        homeScreenImageSize: 160,
        deviceId: 'waveform-download-test',
        isOffline: isOffline,
        requireWifiForDownloads: requireWifi,
      ),
    );

void main() {
  final isarLibrary = _isarLibraries()[Abi.current()];
  if (isarLibrary == null) {
    test('waveforms of downloaded tracks', () {}, skip: 'Isar ships no library for ${Abi.current()}');
    return;
  }
  late Directory directory;
  late Isar isar;
  late FixtureApi api;
  late FixtureDownloads downloads;
  late DownloadsSyncService sync;
  late ProviderContainer container;
  late bool hasPlugin;
  late FinampConnectivityState network;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('finamp-waveform-download-test-');
    await Isar.initializeIsarCore(libraries: {Abi.current(): isarLibrary});
    isar = await Isar.open(
      [DownloadItemSchema, IsarTaskDataSchema, FinampUserSchema, DownloadedLyricsSchema, DownloadedLoudnessSchema],
      directory: directory.path,
      name: 'waveform-download-test',
    );
    Hive.init(directory.path);
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    await Hive.openBox<FinampSettings>('FinampSettings', bytes: Uint8List(0));
  });

  tearDownAll(() async {
    await isar.close(deleteFromDisk: true);
    await Hive.close();
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await _putSettings();
    isar.writeTxnSync(isar.clearSync);
    api = FixtureApi();
    hasPlugin = true;
    network = FinampConnectivityState.localNetwork;
    container = ProviderContainer(
      overrides: [
        waveformPluginProvider.overrideWith((ref) async => hasPlugin),
        networkConnectivityProvider.overrideWith((ref) async => network),
      ],
    );
    addTearDown(container.dispose);
    container.listen(networkConnectivityProvider, (_, _) {});
    await container.read(networkConnectivityProvider.future);
    GetIt.instance
      ..registerSingleton<Isar>(isar)
      ..registerSingleton<JellyfinApiHelper>(api)
      ..registerSingleton<FinampUserHelper>(FixtureUserHelper())
      ..registerSingleton<ProviderContainer>(container);
    downloads = FixtureDownloads();
    sync = DownloadsSyncService(downloads);
    downloads.syncBuffer = sync;
    GetIt.instance.registerSingleton<DownloadsService>(downloads);
  });

  tearDown(() => GetIt.instance.reset());

  // As on a phone, where the app offers "Require Wi-Fi for downloads".
  for (final (String situation, FinampConnectivityState onNetwork, bool requireWifi, bool plugin, bool fetched) in [
    ('on Wi-Fi', FinampConnectivityState.localNetwork, true, true, true),
    ('on mobile data when downloads require Wi-Fi', FinampConnectivityState.cellular, true, true, false),
    ('on mobile data when they do not', FinampConnectivityState.cellular, false, true, true),
    ('from a server without the Waveform plugin', FinampConnectivityState.localNetwork, true, false, false),
  ]) {
    test('${fetched ? 'stores' : 'asks for no'} waveform with a download $situation', () async {
      final track = _track(isar, 'downloaded-track');
      network = onNetwork;
      container.invalidate(networkConnectivityProvider);
      await container.read(networkConnectivityProvider.future);
      await _putSettings(requireWifi: requireWifi);
      hasPlugin = plugin;

      await sync.downloadWaveform(track.isarId, BaseItemId(track.id));

      expect(api.requested, fetched ? ['downloaded-track'] : isEmpty);
      expect(isar.downloadedLoudness.getSync(track.isarId)?.samples, fetched ? _waveform : isNull);
    });
  }

  test('deleting a downloaded track deletes its waveform', () async {
    final track = _track(isar, 'deleted-track');
    await sync.downloadWaveform(track.isarId, BaseItemId(track.id));
    expect(isar.downloadedLoudness.getSync(track.isarId), isNotNull);

    await DownloadsDeleteService(downloads).deleteDownload(track);

    expect(isar.downloadedLoudness.getSync(track.isarId), isNull);
  });

  test('a track downloaded without its waveform keeps the one it gets online, for offline', () async {
    final track = _track(isar, 'downloaded-before-the-plugin');
    final waveform = container.listen(waveformProvider(BaseItemId(track.id)).future, (_, _) {});

    expect(await waveform.read(), _waveform);
    expect(isar.downloadedLoudness.getSync(track.isarId)?.samples, _waveform);

    await _putSettings(isOffline: true);
    container.invalidate(waveformProvider(BaseItemId(track.id)));

    expect(await waveform.read(), _waveform);
    expect(api.requested, ['downloaded-before-the-plugin']);
  });

  test('a streamed track that is not downloaded keeps no waveform', () async {
    final waveform = container.listen(waveformProvider(const BaseItemId('streamed-track')).future, (_, _) {});

    expect(await waveform.read(), _waveform);
    expect(isar.downloadedLoudness.countSync(), 0);
  });
}
