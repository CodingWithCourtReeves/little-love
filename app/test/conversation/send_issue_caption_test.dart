import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/conversation/send_issue_caption.dart';
import 'package:littlelove/theme/app_palette.dart';
import 'package:littlelove/wallpaper/wallpaper_selection.dart';
import 'package:littlelove/wire/live_connection.dart';

/// WCAG contrast ratio between two opaque colors.
double _contrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

void main() {
  for (final (name, online, failed) in [
    ('failed', true, true),
    ('still sending', true, false),
    ('waiting for connection', false, true),
  ]) {
    testWidgets('the $name caption passes 4.5:1 at every point of every '
        'wallpaper', (tester) async {
      for (final wallpaper in WallpaperGradient.values) {
        final container = ProviderContainer(
          overrides: [connectionUpProvider.overrideWithValue(online)],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            key: ValueKey(wallpaper),
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(AppPalette.of(wallpaper.brightness)),
              home: Scaffold(body: SendIssueCaption(failed: failed)),
            ),
          ),
        );
        final caption = find.byKey(const Key('send-issue-caption'));
        final text = tester.widget<Text>(caption).style!.color!;
        final pill = find.ancestor(
          of: caption,
          matching: find.byType(Container),
        );
        final fill = pill.evaluate().isEmpty
            ? Colors.transparent
            : (tester.widget<Container>(pill.first).decoration!
                      as BoxDecoration)
                  .color!;
        for (final spot in [...wallpaper.colors, wallpaper.base]) {
          // With and without the doodle strokes drawn over that spot.
          for (final ground in [
            spot,
            Color.alphaBlend(wallpaper.doodleInk, spot),
          ]) {
            expect(
              _contrast(text, Color.alphaBlend(fill, ground)),
              greaterThanOrEqualTo(4.5),
              reason: '${wallpaper.label} at $ground',
            );
          }
        }
      }
    });
  }
}
