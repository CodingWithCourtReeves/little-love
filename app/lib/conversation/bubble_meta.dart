import 'dart:math' as math;

import 'package:flutter/material.dart';

/// The line height every line of a bubble's body gets: the plain text's, so an
/// enlarged inline emoji can't stretch its own line.
StrutStyle bubbleBodyStrut(BuildContext context, TextStyle bodyStyle) =>
    StrutStyle.fromTextStyle(
      DefaultTextStyle.of(context).style.merge(bodyStyle),
      forceStrutHeight: true,
    );

/// Lifts a bubble's meta row (time, "edited", status marker) so that, placed
/// bottom-aligned beside the body, its text shares the body's last baseline.
///
/// A line of body text has more room under its baseline than a line of the much
/// smaller meta text, so lining up their bottoms alone leaves the time hanging
/// below the words. [Wrap] has no baseline alignment, hence the measuring.
class BubbleMetaLift extends StatelessWidget {
  const BubbleMetaLift({
    super.key,
    required this.bodyStyle,
    required this.metaStyle,
    required this.child,
  });

  final TextStyle bodyStyle;
  final TextStyle metaStyle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final bodyRoom = _roomBelowBaseline(
      context,
      bodyStyle,
      strutStyle: bubbleBodyStrut(context, bodyStyle),
    );
    final metaRoom = _roomBelowBaseline(context, metaStyle);
    return Padding(
      padding: EdgeInsets.only(bottom: math.max(0, bodyRoom - metaRoom)),
      child: child,
    );
  }

  /// The space between the baseline and the bottom of one line of [style], at
  /// the current text size.
  static double _roomBelowBaseline(
    BuildContext context,
    TextStyle style, {
    StrutStyle? strutStyle,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: '0',
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      strutStyle: strutStyle,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final room =
        painter.height -
        painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    painter.dispose();
    return room;
  }
}
