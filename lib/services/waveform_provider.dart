import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

/// The tunables of fetching the waveforms.
abstract final class WaveformFetch {
  /// How long to wait for a waveform, or for the server to say whether it
  /// has the Waveform plugin, before going without.
  static const timeout = Duration(seconds: 5);

  /// Upcoming tracks whose waveform is fetched ahead.
  static const prefetchedTracks = 1;
}

final _waveformLogger = Logger("Waveform");

/// Whether the server at [address] has the Waveform plugin, or null until it
/// says. Asked when first needed and, until it says, again at each login, on
/// going back online and each time the network settles on a connection; then
/// never again, so that a waveform shown stays and a server without the
/// plugin is asked once.
final _waveformPluginAnswerProvider = FutureProvider.family<bool?, String>((ref, address) async {
  if (ref.state.valueOrNull case final hasPlugin?) {
    return hasPlugin;
  }
  ref.watch(FinampUserHelper.finampCurrentUserProvider.select((user) => user?.accessToken));
  if (ref.watch(finampSettingsProvider.isOffline) ||
      await ref.watch(networkConnectivityProvider.future) == FinampConnectivityState.none) {
    return null;
  }
  try {
    return await GetIt.instance<JellyfinApiHelper>().hasWaveformPlugin().timeout(WaveformFetch.timeout);
  } catch (e) {
    _waveformLogger.warning("Could not ask whether the server has the Waveform plugin: $e");
    return null;
  }
});

/// Whether the current server has the Waveform plugin; no until it says.
final waveformPluginProvider = FutureProvider<bool>((ref) async {
  final address = ref.watch(FinampUserHelper.finampCurrentUserProvider.select((user) => user?.publicAddress));
  if (address == null) {
    return false;
  }
  // Only a new answer fetches the waveforms again.
  return ref.watch(_waveformPluginAnswerProvider(address).selectAsync((hasPlugin) => hasPlugin ?? false));
});

/// Waits for the answer of the current server while it is being asked:
/// waveformPluginProvider keeps the last one meanwhile.
Future<void> waitForWaveformPluginAnswer(ProviderContainer container) async {
  final address = container.read(FinampUserHelper.finampCurrentUserProvider)?.publicAddress;
  if (address != null && container.exists(_waveformPluginAnswerProvider(address))) {
    await container.read(_waveformPluginAnswerProvider(address).future);
  }
}

/// The waveform of a track, stored with its download or from the server's
/// Waveform plugin, or null if there is none.
final waveformProvider = FutureProvider.autoDispose.family<List<double>?, BaseItemId>((ref, itemId) async {
  try {
    final downloads = GetIt.instance<DownloadsService>();
    // Stored with a download, which saves a request online too.
    final downloaded = downloads.getWaveformDownload(itemId: itemId)?.samples;
    if ((downloaded?.length ?? 0) > 1) {
      return downloaded;
    }
    if (ref.watch(finampSettingsProvider.isOffline)) {
      return null;
    }
    if (!await ref.watch(waveformPluginProvider.future)) {
      return null;
    }

    final waveform = await GetIt.instance<JellyfinApiHelper>()
        .getWaveformLoudness(itemId: itemId)
        .timeout(WaveformFetch.timeout);
    // A track downloaded without its waveform keeps it for offline.
    try {
      downloads.syncBuffer.storeWaveform(DownloadStub.getHash(itemId.raw, DownloadItemType.track), waveform);
    } catch (e) {
      _waveformLogger.warning("Could not store the waveform of $itemId: $e");
    }
    return waveform;
  } catch (e) {
    _waveformLogger.fine("No waveform for $itemId: $e");
    return null;
  }
});

/// The waveform of the track playing now, or null while there is none.
final currentTrackWaveformProvider = Provider.autoDispose<List<double>?>((ref) {
  final itemId = ref.watch(currentTrackProvider).valueOrNull?.baseItemId;
  final waveform = itemId == null ? null : ref.watch(waveformProvider(itemId)).valueOrNull;
  // Drawing a waveform takes at least two samples.
  return (waveform?.length ?? 0) >= 2 ? waveform : null;
});

/// Fetches the waveforms of the current and next tracks ahead, and keeps
/// them with the one the seek bar shows.
final upcomingWaveformsProvider = Provider.autoDispose<void>((ref) {
  ref.watch(QueueService.queueProvider);
  for (final track in GetIt.instance<QueueService>().peekQueue(next: WaveformFetch.prefetchedTracks, current: true)) {
    ref.listen(waveformProvider(track.baseItemId), (_, _) {});
  }
  ref.listen(currentTrackWaveformProvider, (_, _) {});
});

/// Keeps upcomingWaveformsProvider from the first time it is read, for as long
/// as the app runs: a seek bar's own listen would end with the player.
final keepUpcomingWaveformsProvider = Provider<void>((ref) {
  ref.listen(upcomingWaveformsProvider, (_, _) {});
});
