import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:isar/isar.dart';

import 'waveform_test.dart' show FixtureApi, fixtureSettings, fixtureWaveform;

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

/// The Isar library the app ships for this desktop, if any: Finamp has no
/// other Isar test, and Isar's own way downloads one from GitHub at test time.
String? _isarLibrary() {
  final config = File('.dart_tool/package_config.json').absolute;
  final packages = (jsonDecode(config.readAsStringSync()) as Map<String, dynamic>)['packages'] as List<dynamic>;
  final root = packages.cast<Map<String, dynamic>>().firstWhere((p) => p['name'] == 'isar_flutter_libs')['rootUri'];
  final library = switch (Abi.current()) {
    Abi.linuxX64 => 'linux/libisar.so',
    Abi.macosArm64 || Abi.macosX64 => 'macos/libisar.dylib',
    Abi.windowsX64 => 'windows/isar.dll',
    _ => null,
  };
  return library == null ? null : config.uri.resolve('$root/').resolve(library).toFilePath();
}

void main() {
  final library = _isarLibrary();
  if (library == null) {
    test('waveforms of downloaded tracks', () {}, skip: 'Isar ships no library for ${Abi.current()}');
    return;
  }
  late Isar isar;
  late FixtureApi api;
  late FixtureDownloads downloads;
  late DownloadsSyncService sync;
  late ProviderContainer container;
  late Directory directory;
  var network = FinampConnectivityState.localNetwork;
  var hasPlugin = true;

  /// A track in Isar, being downloaded.
  DownloadItem track(String id) {
    final track = DownloadStub.fromItem(
      type: DownloadItemType.track,
      item: BaseItemDto(id: BaseItemId(id), name: id, type: 'Audio'),
    ).asItem(null)..state = DownloadItemState.enqueued;
    isar.writeTxnSync(() => isar.downloadItems.putSync(track));
    return track;
  }

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('finamp-waveform-download-test-');
    await Isar.initializeIsarCore(libraries: {Abi.current(): library});
    isar = await Isar.open(
      [DownloadItemSchema, IsarTaskDataSchema, DownloadedLyricsSchema, DownloadedLoudnessSchema],
      directory: directory.path,
      name: 'waveform-download-test',
    );
    Hive
      ..registerAdapters()
      ..registerAdapter(ThemeModeAdapter());
    await Hive.openBox<FinampSettings>('FinampSettings', bytes: Uint8List(0));
  });

  setUp(() async {
    // As on a phone, where "Require Wi-Fi for downloads" is on by default.
    await Hive.box<FinampSettings>('FinampSettings').put('FinampSettings', fixtureSettings());
    isar.writeTxnSync(isar.clearSync);
    api = FixtureApi();
    network = FinampConnectivityState.localNetwork;
    hasPlugin = true;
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

  tearDown(GetIt.instance.reset);

  tearDownAll(() async {
    await isar.close(deleteFromDisk: true);
    await directory.delete(recursive: true);
  });

  test('stores the waveform with a download on Wi-Fi only, and deletes it with the track', () async {
    final onWifi = track('downloaded-on-wifi');
    await sync.downloadWaveform(onWifi.isarId, BaseItemId(onWifi.id));
    network = FinampConnectivityState.cellular;
    container.invalidate(networkConnectivityProvider);
    await container.read(networkConnectivityProvider.future);
    final onMobileData = track('downloaded-on-mobile-data');
    await sync.downloadWaveform(onMobileData.isarId, BaseItemId(onMobileData.id));
    expect(api.requested, [onWifi.id]);
    expect(isar.downloadedLoudness.getSync(onWifi.isarId)?.samples, fixtureWaveform);
    await DownloadsDeleteService(downloads).deleteDownload(onWifi);
    expect(isar.downloadedLoudness.getSync(onWifi.isarId), isNull);
  });

  test('asks for no waveform from a server without the Waveform plugin', () async {
    hasPlugin = false;
    final downloaded = track('downloaded-without-the-plugin');
    await sync.downloadWaveform(downloaded.isarId, BaseItemId(downloaded.id));
    expect(api.requested, isEmpty);
  });

  test('an old download keeps the waveform it streams, for offline; a track not downloaded keeps none', () async {
    final downloaded = track('downloaded-before-the-plugin');
    for (final id in [downloaded.id, 'streamed-track']) {
      expect(await container.listen(waveformProvider(BaseItemId(id)).future, (_, _) {}).read(), fixtureWaveform);
    }
    expect(isar.downloadedLoudness.where().isarIdProperty().findAllSync(), [downloaded.isarId]);
    FinampSetters.setIsOffline(true);
    container.invalidate(waveformProvider(BaseItemId(downloaded.id)));
    expect(
      await container.listen(waveformProvider(BaseItemId(downloaded.id)).future, (_, _) {}).read(),
      fixtureWaveform,
    );
    expect(api.requested, [downloaded.id, 'streamed-track']);
  });
}
