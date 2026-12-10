import 'dart:math';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';

/// The tunables of drawing the waveform. Those of fetching it are in
/// WaveformFetch.
abstract final class ProgressWaveform {
  /// Height of the seek bar with a waveform, the times on either side.
  static const height = 41.0;

  /// What a waveform adds to the seek bar's height in the player's layout,
  /// which counts the space around it separately (`waveformSpacing`): the
  /// compact waveform's row, 48, less the slider and the times below it, 24
  /// and 6.
  static const extraHeight = compactHeight + spaceAbove + spaceBelow - 30;

  /// Blank space above the waveform, as the slider leaves above its thumb.
  static const spaceAbove = 4.0;

  /// Blank space below the waveform, as the slider leaves below its track.
  static const spaceBelow = 16.0;

  /// Height of a waveform whose row keeps that blank space itself.
  static const compactHeight = 28.0;

  /// Space between the waveform and the time on each side.
  static const timeGap = 8.0;

  /// Horizontal distance between two points of the silhouette.
  static const pointSpacing = 2.0;

  /// The percentile of the points drawn at full height: a burst up to a
  /// twentieth of the track does not flatten the rest.
  static const referencePercentile = 95.0;

  /// The silhouette's height, as a fraction of the full height, so many dB
  /// below the reference; straight lines in between.
  static const heightBelowReference = [
    (0.0, 1.0),
    (3.0, 0.75),
    (6.0, 0.575),
    (10.0, 0.375),
    (15.0, 0.2),
    (20.0, 0.075),
    (30.0, 0.0),
  ];

  /// Silence in LUFS, as the server reports it. The reference stays loud
  /// enough to draw it flat.
  static const silence = -70.0;

  /// Thickness of the line across the middle, which shows the progress.
  static const centreLineWidth = 1.0;

  /// Opacity of the grey silhouette not played yet.
  static const unplayedOpacity = 0.22;
}

/// The waveform's heights, from 0 to 1, at [count] points over a track of
/// [loudness] in LUFS, or one per sample if fewer: the mean power of each
/// part, by [waveformHeight]. Kept for each track, for the last count.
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

/// The waveform's height, from 0 to 1, [decibels] below the reference.
double waveformHeight(double decibels) {
  const curve = ProgressWaveform.heightBelowReference;
  final i = curve.indexWhere((point) => decibels <= point.$1);
  if (i == 0) {
    return curve.first.$2;
  }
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

/// The waveform of a track over its duration, with [slider] on top:
/// invisible, it still seeks.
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
    final theme = Theme.of(context);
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
              // The slider's colours, on a neutral silhouette.
              playedColor: SliderTheme.of(context).activeTrackColor ?? theme.colorScheme.primary,
              bufferedColor: iconColor.withValues(alpha: 0.6),
              unplayedColor: iconColor.withValues(alpha: 0.35),
              silhouetteColor: theme.colorScheme.onSurface.withValues(alpha: ProgressWaveform.unplayedOpacity),
            ),
          ),
          Opacity(opacity: 0, alwaysIncludeSemantics: true, child: slider),
        ],
      ),
    );
  }
}

/// Paints a waveform as a silhouette mirrored around a centre line. The
/// silhouette shows what is played; the line, as the slider's track, what
/// is played and buffered.
class WaveformPainter extends CustomPainter {
  WaveformPainter({
    required this.samples,
    required this.progress,
    required this.buffered,
    required this.playedColor,
    required this.bufferedColor,
    required this.unplayedColor,
    required this.silhouetteColor,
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

  /// The silhouette's colour where the track is not played yet.
  final Color silhouetteColor;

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
    for (final (start, end, color) in [(0.0, played, playedColor), (played, size.width, silhouetteColor)]) {
      canvas
        ..save()
        ..clipRect(Rect.fromLTRB(start, 0, end, size.height))
        ..drawPath(silhouette, Paint()..color = color)
        ..restore();
    }
    // Over the silhouette, and where the track is silent too.
    for (final (start, end, color) in [
      (0.0, played, playedColor),
      (played, bufferedEnd, bufferedColor),
      (bufferedEnd, size.width, unplayedColor),
    ]) {
      canvas.drawLine(
        Offset(start, centre),
        Offset(end, centre),
        Paint()
          ..color = color
          ..strokeWidth = ProgressWaveform.centreLineWidth,
      );
    }
  }

  @override
  bool shouldRepaint(WaveformPainter oldDelegate) => true;
}
