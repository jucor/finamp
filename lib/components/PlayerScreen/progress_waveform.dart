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

  /// Horizontal distance between two points of the silhouette. Each point is the loudness of its part of the track,
  /// averaged in power.
  static const pointSpacing = 2.0;

  /// The percentile of the points' loudness drawn at full height, the track's reference: the loud parts of every track
  /// fill the waveform, and a short burst louder than the rest, up to a twentieth of the track, does not flatten it.
  /// Anything louder is drawn at full height too.
  static const referencePercentile = 95.0;

  /// Height of the silhouette, as a fraction of the full height, so many decibels below the reference loudness: a
  /// convex curve, straight between these points. The contrast is about that of perceived loudness near the top, and
  /// much stronger below, so that quiet intros and breakdowns stand out: everything from 30 dB down is flat.
  static const heightBelowReference = [
    (0.0, 1.0),
    (3.0, 0.75),
    (6.0, 0.575),
    (10.0, 0.375),
    (15.0, 0.2),
    (20.0, 0.075),
    (30.0, 0.0),
  ];

  /// Loudness of silence, in LUFS: the lowest the server reports. The reference is never closer to it than the
  /// loudness drawn flat, so that silence is always flat, even in a track that is all silence.
  static const silence = -70.0;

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
final waveformProvider = FutureProvider.autoDispose.family<WaveformLoudnessDto?, BaseItemId>((ref, itemId) async {
  // A downloaded track's waveform is stored with it, which also saves a request when online.
  final downloaded = GetIt.instance<DownloadsService>().getWaveformDownload(itemId: itemId)?.loudnessDto;
  if (downloaded != null || ref.watch(finampSettingsProvider.isOffline)) {
    return downloaded;
  }
  try {
    if (await ref.watch(waveformPluginProvider.future) != true) {
      return null;
    }
    return await GetIt.instance<JellyfinApiHelper>()
        .getWaveformLoudness(itemId: itemId)
        .timeout(ProgressWaveform.fetchTimeout);
  } catch (e) {
    _waveformLogger.fine("No waveform for $itemId: $e");
    return null;
  }
});

final _waveformLogger = Logger("ProgressWaveform");

/// The waveform of the track playing now, or null while there is none to show.
final currentTrackWaveformProvider = Provider.autoDispose<WaveformLoudnessDto?>((ref) {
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

/// The height of the waveform, from 0 to 1, at [count] points spread evenly over a track whose loudness is [loudness],
/// in LUFS, or at each sample if there are fewer. Each point is the mean power of its part of the track, drawn by how
/// far below the track's reference loudness it is, with [waveformHeight]. Worked out once for each track and number of
/// points, as the painter is made anew at every position update.
List<double> waveformHeights(List<double> loudness, int count) {
  if (loudness.isEmpty) {
    return const [];
  }
  final known = _heights[loudness];
  if (known != null && known.$1 == count) {
    return known.$2;
  }
  final values = [for (final value in loudness) max(value, ProgressWaveform.silence)];
  final points = min(count, values.length);
  final pointLoudness = [
    for (var i = 0; i < points; i++)
      _meanLoudness(values.sublist(i * values.length ~/ points, (i + 1) * values.length ~/ points)),
  ];
  final reference = max(_percentile(pointLoudness, ProgressWaveform.referencePercentile), _flatReference);
  final heights = List<double>.unmodifiable([for (final point in pointLoudness) waveformHeight(reference - point)]);
  _heights[loudness] = (count, heights);
  return heights;
}

/// The heights last worked out for a track's loudness, with their number of points.
final _heights = Expando<(int, List<double>)>();

/// The height of the waveform, from 0 to 1, where the track is [decibels] below its reference loudness.
double waveformHeight(double decibels) {
  const curve = ProgressWaveform.heightBelowReference;
  if (decibels <= curve.first.$1) {
    return curve.first.$2;
  }
  for (var i = 1; i < curve.length; i++) {
    final (below, height) = curve[i];
    if (decibels <= below) {
      final (previousBelow, previousHeight) = curve[i - 1];
      return previousHeight + (height - previousHeight) * (decibels - previousBelow) / (below - previousBelow);
    }
  }
  return curve.last.$2;
}

/// The lowest reference loudness, at which silence is drawn flat.
final _flatReference = ProgressWaveform.silence + ProgressWaveform.heightBelowReference.last.$1;

/// The [percentile] of [values], interpolated between the closest ranks.
double _percentile(List<double> values, double percentile) {
  final sorted = List.of(values)..sort();
  final rank = percentile / 100 * (sorted.length - 1);
  final below = sorted[rank.floor()];
  return below + (sorted[rank.ceil()] - below) * (rank - rank.floor());
}

/// The loudness of the mean power of [values], in LUFS.
double _meanLoudness(List<double> values) =>
    10 * log(values.map((value) => pow(10, value / 10)).sum / values.length) / ln10;

/// The waveform of a track with [slider] on top of it: the slider, its track and thumb hidden, still handles seeking
/// and semantics, while the waveform shows the progress.
class WaveformSlider extends StatelessWidget {
  const WaveformSlider({super.key, required this.samples, required this.progress, required this.slider});

  /// The track's loudness, in LUFS.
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
/// [playedColor] and the rest in [unplayedColor]. [samples] are the track's loudness, in LUFS.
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
    final heights = waveformHeights(samples, (size.width / ProgressWaveform.pointSpacing).floor() + 1);
    final centre = size.height / 2;
    final silhouette = Path();
    if (heights.length > 1) {
      double x(int i) => i * size.width / (heights.length - 1);
      double halfHeight(int i) => heights[i] * size.height / 2;
      silhouette.moveTo(x(0), centre - halfHeight(0));
      for (var i = 1; i < heights.length; i++) {
        silhouette.lineTo(x(i), centre - halfHeight(i));
      }
      for (var i = heights.length - 1; i >= 0; i--) {
        silhouette.lineTo(x(i), centre + halfHeight(i));
      }
      silhouette.close();
    }
    final playedWidth = progress.clamp(0.0, 1.0) * size.width;
    // The centre line shows the progress where the track is silent too.
    Paint line(Color color) => Paint()
      ..color = color
      ..strokeWidth = ProgressWaveform.centreLineWidth;
    canvas
      ..save()
      ..clipRect(Rect.fromLTRB(0, 0, playedWidth, size.height))
      ..drawPath(silhouette, Paint()..color = playedColor)
      ..restore()
      ..save()
      ..clipRect(Rect.fromLTRB(playedWidth, 0, size.width, size.height))
      ..drawPath(silhouette, Paint()..color = unplayedColor)
      ..restore()
      ..drawLine(Offset(0, centre), Offset(playedWidth, centre), line(playedColor))
      ..drawLine(Offset(playedWidth, centre), Offset(size.width, centre), line(unplayedColor));
  }

  @override
  bool shouldRepaint(WaveformPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      !identical(oldDelegate.samples, samples) ||
      oldDelegate.playedColor != playedColor ||
      oldDelegate.unplayedColor != unplayedColor;
}
