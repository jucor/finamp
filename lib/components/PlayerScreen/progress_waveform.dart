import 'dart:async';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

import '../../models/jellyfin_models.dart';
import '../../services/downloads_service.dart';
import '../../services/finamp_settings_helper.dart';
import '../../services/finamp_user_helper.dart';
import '../../services/jellyfin_api_helper.dart';
import '../../services/music_player_background_task.dart';
import '../../services/queue_service.dart';

/// Every tunable of the waveform seek bar, in one place.
abstract final class ProgressWaveform {
  /// How long to wait for the server's waveform before keeping the normal seek bar, or a downloaded track without one.
  static const fetchTimeout = Duration(seconds: 5);

  /// How long to wait before asking again whether the server has the Waveform plugin, when it could not answer.
  static const pluginRetryDelay = Duration(minutes: 1);

  /// Upcoming tracks whose waveform is fetched ahead while the player is open.
  static const prefetchedTracks = 1;

  /// Height of the seek bar when it shows a waveform, with the times on either side.
  static const height = 48.0;

  /// How much taller the seek bar is with a waveform than with the slider (24) and the times below it (6). The
  /// player screen makes room for it when the current track has a waveform.
  static const extraHeight = height - 30;

  /// Space between the waveform and the time on each side of it.
  static const timeGap = 8.0;

  /// Horizontal distance between two points of the silhouette.
  static const pointSpacing = 2.0;

  /// Peaks averaged on each side of a point to smooth the silhouette.
  static const smoothingRadius = 1;

  /// Height of the silhouette where the track is silent, so that the played part stays visible.
  static const minHeight = 2.0;

  /// Thickness of the line across the middle of the waveform.
  static const centreLineWidth = 1.0;
}

/// Whether the server has the Waveform plugin.  No waveform is requested until it says yes, so that servers without the
/// plugin get no waveform requests.  It is asked once per server and login, and nothing is asked in offline mode.
/// Null while the server cannot tell.
final waveformPluginProvider = FutureProvider<bool?>((ref) async {
  if (ref.watch(finampSettingsProvider.isOffline)) {
    return false;
  }
  final login = ref.watch(
    FinampUserHelper.finampCurrentUserProvider.select(
      (user) => user == null ? null : (user.serverId, user.id, user.accessToken),
    ),
  );
  return login == null ? false : await ref.watch(_waveformPluginOnServerProvider(login).future);
});

/// The answer of a server, for a login, kept until the app closes.  Null when the server could not tell (unreachable,
/// no answer in time, refused session or server error): it is then asked again [ProgressWaveform.pluginRetryDelay]
/// later, or when next needed after that.  Not an error, which the app would show.
final _waveformPluginOnServerProvider = FutureProvider.family<bool?, (String, String, String)>((ref, login) async {
  try {
    return await GetIt.instance<JellyfinApiHelper>().hasWaveformPlugin().timeout(ProgressWaveform.fetchTimeout);
  } catch (e) {
    _waveformLogger.fine("Could not ask the server whether it has the Waveform plugin: $e");
    final retry = Timer(ProgressWaveform.pluginRetryDelay, ref.invalidateSelf);
    ref.onDispose(retry.cancel);
    return null;
  }
});

/// The waveform of a track, stored with its download or from the server's Waveform plugin, or null if there is none to
/// show: offline and not downloaded, no plugin, track not analysed yet, timeout or any other error. The seek bar then
/// stays as it is without one.
final waveformProvider = FutureProvider.autoDispose.family<WaveformDto?, BaseItemId>((ref, itemId) async {
  // A downloaded track's waveform is stored with it, which also saves a request when online.
  final downloaded = GetIt.instance<DownloadsService>().getWaveformDownload(itemId: itemId)?.waveformDto;
  if (downloaded != null || ref.watch(finampSettingsProvider.isOffline)) {
    return downloaded;
  }
  try {
    if (await ref.watch(waveformPluginProvider.future) != true) {
      return null;
    }
    return await GetIt.instance<JellyfinApiHelper>().getWaveform(itemId: itemId).timeout(ProgressWaveform.fetchTimeout);
  } catch (e) {
    _waveformLogger.fine("No waveform for $itemId: $e");
    return null;
  }
});

final _waveformLogger = Logger("ProgressWaveform");

/// The waveform of the track playing now, or null while there is none to show.
final currentTrackWaveformProvider = Provider.autoDispose<WaveformDto?>((ref) {
  final itemId = ref.watch(_currentItemIdProvider).valueOrNull;
  final waveform = itemId == null ? null : ref.watch(waveformProvider(itemId)).valueOrNull;
  // Drawing a waveform takes at least two samples.
  return (waveform?.samples.length ?? 0) >= 2 ? waveform : null;
});

final _currentItemIdProvider = StreamProvider.autoDispose<BaseItemId?>(
  (ref) => GetIt.instance<MusicPlayerBackgroundTask>().mediaItem.map((mediaItem) {
    final item = mediaItem?.extras?["itemJson"];
    final id = item is Map ? item["Id"] : null;
    return id is String ? BaseItemId(id) : null;
  }).distinct(),
);

/// Fetches the waveforms of the current and next tracks ahead, so that the seek bar does not change shape a moment
/// after a track starts. Watched by the player screen's layout.
final upcomingWaveformsProvider = Provider.autoDispose<void>((ref) {
  ref.watch(QueueService.queueProvider);
  final queueService = GetIt.instance<QueueService>();
  for (final track in queueService.peekQueue(next: ProgressWaveform.prefetchedTracks, current: true)) {
    ref.listen(waveformProvider(track.baseItemId), (_, _) {});
  }
});

/// Reduces [samples] to at most [count] peaks, each the loudest sample of its slice of the track, then smooths
/// them with a moving average over [smoothingRadius] peaks on each side. Values are clamped to 0..1.
List<double> waveformPeaks(List<double> samples, int count, {int smoothingRadius = ProgressWaveform.smoothingRadius}) {
  final slices = min(count, samples.length);
  final peaks = [
    for (var i = 0; i < slices; i++)
      samples.sublist(i * samples.length ~/ slices, (i + 1) * samples.length ~/ slices).reduce(max).clamp(0.0, 1.0),
  ];
  return [
    for (var i = 0; i < slices; i++)
      [for (var j = i - smoothingRadius; j <= i + smoothingRadius; j++) peaks[j.clamp(0, slices - 1)]].sum /
          (2 * smoothingRadius + 1),
  ];
}

/// The waveform of a track with [slider] on top of it: the slider, its track and thumb hidden, still handles seeking
/// and semantics, while the waveform shows the progress.
class WaveformSlider extends StatelessWidget {
  const WaveformSlider({super.key, required this.samples, required this.progress, required this.slider});

  final List<double> samples;

  /// The fraction of the track already played, from 0 to 1.
  final double progress;

  final Widget slider;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: ProgressWaveform.height,
      child: Stack(
        children: [
          Positioned.fill(
            child: CustomPaint(
              painter: WaveformPainter(
                samples: samples,
                progress: progress,
                // The colours of the slider's active and inactive tracks
                playedColor: SliderTheme.of(context).activeTrackColor ?? Theme.of(context).colorScheme.primary,
                unplayedColor: IconTheme.of(context).color!.withValues(alpha: 0.35),
              ),
            ),
          ),
          slider,
        ],
      ),
    );
  }
}

/// Paints a waveform as a silhouette mirrored around a thin centre line, the part already played in
/// [playedColor] and the rest in [unplayedColor].
class WaveformPainter extends CustomPainter {
  WaveformPainter({
    required this.samples,
    required this.progress,
    required this.playedColor,
    required this.unplayedColor,
  });

  final List<double> samples;

  /// The fraction of the track already played, from 0 to 1.
  final double progress;

  final Color playedColor;
  final Color unplayedColor;

  @override
  void paint(Canvas canvas, Size size) {
    final peaks = waveformPeaks(samples, (size.width / ProgressWaveform.pointSpacing).floor() + 1);
    final centre = size.height / 2;
    final silhouette = Path();
    if (peaks.length > 1) {
      double x(int i) => i * size.width / (peaks.length - 1);
      double halfHeight(int i) => max(ProgressWaveform.minHeight, peaks[i] * size.height) / 2;
      silhouette.moveTo(x(0), centre - halfHeight(0));
      for (var i = 1; i < peaks.length; i++) {
        silhouette.lineTo(x(i), centre - halfHeight(i));
      }
      for (var i = peaks.length - 1; i >= 0; i--) {
        silhouette.lineTo(x(i), centre + halfHeight(i));
      }
      silhouette.close();
    }
    final playedWidth = progress.clamp(0.0, 1.0) * size.width;
    canvas
      ..save()
      ..clipRect(Rect.fromLTRB(0, 0, playedWidth, size.height))
      ..drawPath(silhouette, Paint()..color = playedColor)
      ..restore()
      ..save()
      ..clipRect(Rect.fromLTRB(playedWidth, 0, size.width, size.height))
      ..drawPath(silhouette, Paint()..color = unplayedColor)
      ..restore()
      ..drawLine(
        Offset(0, centre),
        Offset(size.width, centre),
        Paint()
          ..color = unplayedColor
          ..strokeWidth = ProgressWaveform.centreLineWidth,
      );
  }

  @override
  bool shouldRepaint(WaveformPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      !identical(oldDelegate.samples, samples) ||
      oldDelegate.playedColor != playedColor ||
      oldDelegate.unplayedColor != unplayedColor;
}
