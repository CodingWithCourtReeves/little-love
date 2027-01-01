import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:littlelove/conversation/conversation_page.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/read_state_store.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/theme/app_palette.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/message.dart';

Room _roomA() => Room(
  roomId: 'roomA',
  name: 'Kaitlyn',
  members: const [
    Member(username: 'court', ed25519PubBase64: 'AAA', x25519PubBase64: 'BBB'),
    Member(
      username: 'kaitlyn',
      ed25519PubBase64: 'CCC',
      x25519PubBase64: 'DDD',
    ),
  ],
  createdAt: DateTime.utc(2026, 6, 9),
);

final _account = LocalAccount(
  username: 'court',
  ed25519PubBase64: 'AAA',
  x25519PubBase64: 'BBB',
  createdAt: DateTime.utc(2026, 6, 9),
);

final _readStateStore = ReadStateStore(
  homeDirectory: Directory.systemTemp.createTempSync('conv_layout_rs'),
);

Future<void> _pump(WidgetTester tester, ProviderContainer container) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildAppTheme(AppPalette.light),
        home: ConversationPage(
          room: _roomA(),
          selfUsername: 'court',
          onSend: (_, _) {},
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'body is a Column with an Expanded message region above the composer',
    (tester) async {
      final container = ProviderContainer(
        overrides: [
          accountProvider.overrideWith((_) async => _account),
          httpClientProvider.overrideWithValue(http.Client()),
          readStateStoreProvider.overrideWithValue(_readStateStore),
        ],
      );
      addTearDown(container.dispose);
      container.read(inboxStateProvider.notifier).setRooms([_roomA()]);
      container.read(messageStoreProvider('roomA').notifier).setAll([
        Msg(
          id: '1',
          from: 'kaitlyn',
          to: 'court',
          body: 'hi',
          ts: DateTime.utc(2026, 6, 9, 17, 3),
        ),
      ]);

      await _pump(tester, container);

      // The composer field and the message list both render...
      expect(find.byKey(const Key('composer')), findsOneWidget);
      expect(find.text('hi'), findsOneWidget);

      // ...and the message list sits in an Expanded inside a Column (push-down
      // layout), not in a full-bleed Stack behind a floating composer.
      final listView = find.byType(ListView);
      expect(listView, findsOneWidget);
      expect(
        find.ancestor(of: listView, matching: find.byType(Expanded)),
        findsOneWidget,
      );
    },
  );

  testWidgets('composer field caps at 10 lines', (tester) async {
    final container = ProviderContainer(
      overrides: [
        accountProvider.overrideWith((_) async => _account),
        httpClientProvider.overrideWithValue(http.Client()),
        readStateStoreProvider.overrideWithValue(_readStateStore),
      ],
    );
    addTearDown(container.dispose);
    container.read(inboxStateProvider.notifier).setRooms([_roomA()]);
    await _pump(tester, container);

    final field = tester.widget<TextField>(find.byKey(const Key('composer')));
    expect(field.maxLines, 10);
  });

  // Inline emoji are drawn larger than the words, which must not push their
  // line apart from the ones around it. Checked at a larger Dynamic Type size
  // too, since the fixed line height has to scale with the text.
  for (final textScale in [1.0, 1.5]) {
    testWidgets(
      'an emoji does not make its line taller in a bubble (${textScale}x text)',
      (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = textScale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final container = ProviderContainer(
          overrides: [
            accountProvider.overrideWith((_) async => _account),
            httpClientProvider.overrideWithValue(http.Client()),
            readStateStoreProvider.overrideWithValue(_readStateStore),
          ],
        );
        addTearDown(container.dispose);
        container.read(inboxStateProvider.notifier).setRooms([_roomA()]);
        const plain = 'one\ntwo\nthree';
        const withEmoji = 'one\ntwo 😍\nthree';
        container.read(messageStoreProvider('roomA').notifier).setAll([
          Msg(
            id: '1',
            from: 'kaitlyn',
            to: 'court',
            body: plain,
            ts: DateTime.utc(2026, 6, 9, 17, 3),
          ),
          Msg(
            id: '2',
            from: 'kaitlyn',
            to: 'court',
            body: withEmoji,
            ts: DateTime.utc(2026, 6, 9, 17, 4),
          ),
        ]);
        await _pump(tester, container);

        final plainHeight = tester.getSize(find.text(plain)).height;
        expect(tester.getSize(find.text(withEmoji)).height, plainHeight);
        // Three lines of 17pt body text at the theme's 1.43 line height. A
        // strut built from the theme's 14pt default would shrink both bubbles
        // equally and slip past the check above.
        expect(plainHeight, greaterThan(3 * 17 * 1.4 * textScale));
      },
    );
  }

  // The time is much smaller than the words, so lining up the two boxes'
  // bottoms leaves it hanging below them.
  for (final textScale in [1.0, 1.5]) {
    for (final from in ['kaitlyn', 'court']) {
      for (final body in ['one', 'one 😍']) {
        testWidgets('the time sits on the same baseline as "$body" from $from '
            '(${textScale}x text)', (tester) async {
          tester.platformDispatcher.textScaleFactorTestValue = textScale;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          final container = ProviderContainer(
            overrides: [
              accountProvider.overrideWith((_) async => _account),
              httpClientProvider.overrideWithValue(http.Client()),
              readStateStoreProvider.overrideWithValue(_readStateStore),
            ],
          );
          addTearDown(container.dispose);
          container.read(inboxStateProvider.notifier).setRooms([_roomA()]);
          container.read(messageStoreProvider('roomA').notifier).setAll([
            Msg(
              id: '1',
              from: from,
              to: from == 'court' ? 'kaitlyn' : 'court',
              body: body,
              ts: DateTime.utc(2026, 6, 9, 17, 3),
            ),
          ]);
          await _pump(tester, container);

          final bubble = find.byKey(const Key('bubble-bg-1'));
          double baseline(Finder text) {
            final box = tester.renderObject<RenderBox>(text);
            return box.localToGlobal(Offset.zero).dy +
                box.getDryBaseline(box.constraints, TextBaseline.alphabetic)!;
          }

          final words = find.descendant(of: bubble, matching: find.text(body));
          final time = find.descendant(
            of: bubble,
            matching: find.textContaining(RegExp(r'^\d+:\d\d')),
          );
          // Side by side, or the baselines would have nothing to share.
          expect(
            tester.getTopLeft(time).dx,
            greaterThan(tester.getTopRight(words).dx),
          );
          expect(baseline(time), moreOrLessEquals(baseline(words)));
        });
      }
    }
  }
}
