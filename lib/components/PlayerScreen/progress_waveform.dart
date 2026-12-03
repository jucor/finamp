import 'dart:math';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';

/// Every tunable of the waveform's drawing. Those of its fetching are in WaveformFetch.
abstract final class ProgressWaveform {
  /// Height of the seek bar when it shows a waveform, with the times on either side.
  static const height = 48.0;

  /// How much taller the seek bar is with a waveform than with the slider (24) and the times below it (6).
  static const extraHeight = height - 30;

  /// Space between the waveform and the time on each side of it.
  static const timeGap = 8.0;

  /// Horizontal distance between two points of the silhouette, each the loudness of its part of the track.
  static const pointSpacing = 2.0;

  /// The percentile of the points' loudness drawn at full height: a burst up to a twentieth of the track is ignored.
  static const referencePercentile = 95.0;

  /// Height of the silhouette, as a fraction of the full height, so many dB below the reference: straight in between.
  static const heightBelowReference = [
    (0.0, 1.0),
    (3.0, 0.75),
    (6.0, 0.575),
    (10.0, 0.375),
    (15.0, 0.2),
    (20.0, 0.075),
    (30.0, 0.0),
  ];

  /// Loudness of silence in LUFS, as the server reports it. The reference stays loud enough to draw it flat.
  static const silence = -70.0;

  /// Thickness of the line across the middle of the waveform.
  static const centreLineWidth = 1.0;

  /// Opacity of the part buffered but not played yet, a little more than that of the rest (0.35).
  static const bufferedOpacity = 0.5;
}

/// The heights of the waveform, from 0 to 1, at [count] points over a track whose loudness is [loudness], in LUFS, or
/// one per sample if there are fewer: the mean power of each part, by [waveformHeight]. Kept for each track and count.
List<double> waveformHeights(List<double> loudness, int count) {
  final known = _heights[loudness];
  if (known != null && known.$1 == count) {
    return known.$2;
  }
  final points = min(count, loudness.length);
  final pointLoudness = [
    for (var i = 0; i < points; i++)
      _meanLoudness(loudness.sublist(i * loudness.length ~/ points, (i + 1) * loudness.length ~/ points)),
  ];
  final reference = max(
    _percentile(pointLoudness, ProgressWaveform.referencePercentile),
    ProgressWaveform.silence + ProgressWaveform.heightBelowReference.last.$1,
  );
  final heights = List<double>.unmodifiable([for (final point in pointLoudness) waveformHeight(reference - point)]);
  _heights[loudness] = (count, heights);
  return heights;
}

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

/// The waveform of a track, stretched over its duration, with [slider] on top: invisible, it still seeks.
class WaveformSlider extends StatelessWidget {
  const WaveformSlider({
    super.key,
    required this.samples,
    required this.progress,
    required this.buffered,
    required this.slider,
  });

  /// The track's loudness, in LUFS.
  final List<double> samples;

  /// The fractions of the track played and buffered, from 0 to 1.
  final double progress, buffered;

  final Widget slider;

  @override
  Widget build(BuildContext context) {
    final iconColor = IconTheme.of(context).color!;
    return SizedBox(
      height: ProgressWaveform.height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          CustomPaint(
            painter: WaveformPainter(
              samples: samples,
              progress: progress,
              buffered: buffered,
              // The colours of the slider's tracks
              playedColor: SliderTheme.of(context).activeTrackColor ?? Theme.of(context).colorScheme.primary,
              bufferedColor: iconColor.withValues(alpha: ProgressWaveform.bufferedOpacity),
              unplayedColor: iconColor.withValues(alpha: 0.35),
            ),
          ),
          Opacity(opacity: 0, alwaysIncludeSemantics: true, child: slider),
        ],
      ),
    );
  }
}

/// Paints a waveform as a silhouette mirrored around a thin centre line, in a colour for each part of the track.
class WaveformPainter extends CustomPainter {
  WaveformPainter({
    required this.samples,
    required this.progress,
    required this.buffered,
    required this.playedColor,
    required this.bufferedColor,
    required this.unplayedColor,
  });

  /// The track's loudness, in LUFS.
  final List<double> samples;

  /// The fractions of the track played and buffered, from 0 to 1.
  final double progress, buffered;

  final Color playedColor, bufferedColor, unplayedColor;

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
    final played = progress.clamp(0.0, 1.0) * size.width;
    final bufferedEnd = max(played, buffered.clamp(0.0, 1.0) * size.width);
    for (final (start, end, color) in [
      (0.0, played, playedColor),
      (played, bufferedEnd, bufferedColor),
      (bufferedEnd, size.width, unplayedColor),
    ]) {
      canvas
        ..save()
        ..clipRect(Rect.fromLTRB(start, 0, end, size.height))
        ..drawPath(silhouette, Paint()..color = color)
        ..restore();
    }
    // The centre line shows the progress where the track is silent too.
    Paint line(Color color) => Paint()
      ..color = color
      ..strokeWidth = ProgressWaveform.centreLineWidth;
    canvas
      ..drawLine(Offset(0, centre), Offset(played, centre), line(playedColor))
      ..drawLine(Offset(played, centre), Offset(size.width, centre), line(unplayedColor));
  }

  @override
  bool shouldRepaint(WaveformPainter oldDelegate) => true;
}
