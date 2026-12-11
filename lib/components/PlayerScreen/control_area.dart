import 'package:finamp/components/Shortcuts/global_shortcut_manager.dart';
import 'package:finamp/components/Shortcuts/music_control_shortcuts.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/screens/player_screen.dart';
import 'package:finamp/utils/platform_helper.dart';
import 'package:flutter/material.dart';

import 'feature_chips.dart';
import 'player_buttons.dart';
import 'progress_slider.dart';
import 'progress_waveform.dart';

class ControlArea extends StatelessWidget {
  const ControlArea(this.controller, {super.key});

  final PlayerHideableController controller;

  @override
  Widget build(BuildContext context) {
    final showWaveformSpacing = controller.shouldShow(PlayerHideable.waveformSpacing);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (controller.shouldShow(PlayerHideable.features)) const FeatureChips(),
        // Around a waveform, the slider's blank space and the small padding.
        if (showWaveformSpacing)
          SizedBox(height: ProgressWaveform.spaceAbove + PlayerHideable.controlsPaddingSmall.height),
        if (controller.shouldShow(PlayerHideable.progressSlider))
          if (isDesktop)
            Tooltip(
              message: AppLocalizations.of(context)!.seekControlHint(
                "${GlobalShortcuts.getDisplay(SeekForwardIntent)} / "
                "${GlobalShortcuts.getDisplay(SeekBackwardIntent)}",
              ),
              triggerMode: TooltipTriggerMode.tap,
              child: ProgressSlider(compactWaveform: !showWaveformSpacing, showWaveform: controller.showWaveform),
            )
          else
            ProgressSlider(compactWaveform: !showWaveformSpacing, showWaveform: controller.showWaveform),
        if (showWaveformSpacing)
          SizedBox(height: ProgressWaveform.spaceBelow + PlayerHideable.controlsPaddingSmall.height),
        PlayerButtons(controller),
      ],
    );
  }
}
