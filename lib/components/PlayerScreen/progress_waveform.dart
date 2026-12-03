import 'dart:math';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';

/// Every tunable of the waveform's drawing. Those of its fetching are in WaveformFetch.
abstract final class ProgressWaveform {
  /// Height of the seek bar when it shows a waveform, with the times on either side.
  static const height = 48.0;

  /// How much taller the seek bar is with a waveform than with the slider (24) and the times below it (6).
  static const extraHeight = height - 30;

  /// Blank space above the waveform, as the normal slider leaves above its thumb.
  static const spaceAbove = 4.0;

  /// Blank space below the waveform, as the normal slider leaves below its track.
  static const spaceBelow = 16.0;

  /// Height of a compact waveform, without the space around it (a short layout, or the player's padding suppressed):
  /// its row keeps the normal slider's blank space above and below it.
  static const compactHeight = height - spaceAbove - spaceBelow;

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
  final i = curve.indexWhere((point) => decibels <= point.$1);
  if (i == 0) {
    return curve.first.$2;
  }
  // Past the curve's last point.
  if (i == -1) {
    return curve.last.$2;
  }

  final (d0, h0) = curve[i - 1];
  final (d1, h1) = curve[i];
  return h0 + (h1 - h0) * (decibels - d0) / (d1 - d0);
}

/// The [percentile] of [values], by nearest rank.
double _percentile(List<double> values, double percentile) {
  final sorted = List.of(values)..sort();
  return sorted[(percentile / 100 * (sorted.length - 1)).round()];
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
    this.height = ProgressWaveform.height,
  });

  final List<double> samples;
  final double progress;
  final double buffered;
  final Widget slider;
  final double height;

  @override
  Widget build(BuildContext context) {
    final iconColor = IconTheme.of(context).color!;
    return SizedBox(
      height: height,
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

  /// The fraction of the track played, from 0 to 1.
  final double progress;

  /// The fraction of the track buffered, from 0 to 1.
  final double buffered;

  final Color playedColor;
  final Color bufferedColor;
  final Color unplayedColor;

  @override
  void paint(Canvas canvas, Size size) {
    final heights = waveformHeights(samples, (size.width / ProgressWaveform.pointSpacing).floor() + 1);
    // Narrower than two points, there is no waveform to draw.
    if (heights.length < 2) {
      return;
    }

    final centre = size.height / 2;
    double x(int i) => i * size.width / (heights.length - 1);
    double halfHeight(int i) => heights[i] * size.height / 2;
    final silhouette = Path()..moveTo(x(0), centre - halfHeight(0));
    for (var i = 1; i < heights.length; i++) {
      silhouette.lineTo(x(i), centre - halfHeight(i));
    }
    for (var i = heights.length - 1; i >= 0; i--) {
      silhouette.lineTo(x(i), centre + halfHeight(i));
    }
    silhouette.close();

    final played = progress.clamp(0.0, 1.0) * size.width;
    final bufferedEnd = max(played, buffered.clamp(0.0, 1.0) * size.width);
    for (final (start, end, color) in [
      (0.0, played, playedColor),
      (played, bufferedEnd, bufferedColor),
      (bufferedEnd, size.width, unplayedColor),
    ]) {
      // The centre line shows the progress where the track is silent too.
      canvas
        ..save()
        ..clipRect(Rect.fromLTRB(start, 0, end, size.height))
        ..drawPath(silhouette, Paint()..color = color)
        ..drawLine(
          Offset(0, centre),
          Offset(size.width, centre),
          Paint()
            ..color = color
            ..strokeWidth = ProgressWaveform.centreLineWidth,
        )
        ..restore();
    }
  }

  @override
  bool shouldRepaint(WaveformPainter oldDelegate) => true;
}
