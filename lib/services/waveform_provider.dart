import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/server_info_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

/// The tunables of fetching the waveforms.
abstract final class WaveformFetch {
  /// How long to wait for a waveform, and with a download for the plugin's
  /// answer, before going without.
  static const timeout = Duration(seconds: 5);

  /// Upcoming tracks whose waveform is fetched ahead.
  static const prefetchedTracks = 1;
}

final _waveformLogger = Logger("Waveform");

/// Whether the current server has the Waveform plugin, by its server info.
final waveformPluginProvider = FutureProvider<bool>((ref) async {
  // Unchanged when the app switches to the server's local address.
  final address = ref.watch(FinampUserHelper.finampCurrentUserProvider.select((user) => user?.publicAddress));
  final server = address == null ? null : Uri.tryParse(address);
  if (server == null) {
    return false;
  }

  // Only a new answer fetches the waveforms again.
  final serverInfo = serverInfoProvider(server);
  return ref.watch(serverInfo.selectAsync((info) => info?.supportedFeatures.contains(ServerFeature.waveform) ?? false));
});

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
    downloads.syncBuffer.storeWaveform(DownloadStub.getHash(itemId.raw, DownloadItemType.track), waveform);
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
