import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/conversation/conversation_page.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/message.dart';

import '../support/test_read_state.dart';

Room _room() => Room(
  roomId: 'r1',
  name: 'Kaitlyn',
  members: const [
    Member(username: 'me', ed25519PubBase64: 'AAA', x25519PubBase64: 'BBB'),
    Member(
      username: 'kaitlyn',
      ed25519PubBase64: 'CCC',
      x25519PubBase64: 'DDD',
    ),
  ],
  createdAt: DateTime.utc(2026, 6, 13),
);

final _account = LocalAccount(
  username: 'me',
  ed25519PubBase64: 'AAA',
  x25519PubBase64: 'BBB',
  createdAt: DateTime.utc(2026, 6, 13),
);

ProviderContainer _container() => ProviderContainer(
  overrides: [
    accountProvider.overrideWith((_) async => _account),
    hermeticReadStateStore(),
  ],
);

/// Pumps the page as a device set to 24-hour time ([use24h]) or 12-hour.
Future<void> _pump(
  WidgetTester tester,
  ProviderContainer container, {
  bool use24h = false,
  ReactCallback? onReact,
}) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: use24h),
          child: child!,
        ),
        home: ConversationPage(
          room: _room(),
          selfUsername: 'me',
          onSend: (_, _) {},
          onReact: onReact,
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('my message shows its hh:mm timestamp beside the heart', (
    tester,
  ) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);

    // Local time so the rendered hh:mm is machine-timezone independent.
    container
        .read(messageStoreProvider('r1').notifier)
        .add(
          Msg(
            id: 'srv-1',
            from: 'me',
            to: 'r1',
            body: 'hi',
            ts: DateTime(2026, 6, 13, 10, 5),
          ),
        );

    await _pump(tester, container);
    expect(find.text('10:05 AM'), findsOneWidget);
    expect(find.byKey(const Key('status-heart')), findsOneWidget);
  });

  testWidgets('a read message shows the double heart, not the single', (
    tester,
  ) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);

    container
        .read(messageStoreProvider('r1').notifier)
        .add(
          Msg(
            id: 'srv-1',
            from: 'me',
            to: 'r1',
            body: 'miss you',
            ts: DateTime(2026, 6, 13, 10, 5),
            sendStatus: SendStatus.read,
          ),
        );

    await _pump(tester, container);
    expect(find.byKey(const Key('status-double-heart')), findsOneWidget);
    expect(find.byKey(const Key('status-heart')), findsNothing);
    expect(find.byKey(const Key('status-clock')), findsNothing);
  });

  testWidgets('a message sent to me shows its hh:mm timestamp, no marker', (
    tester,
  ) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);

    container
        .read(messageStoreProvider('r1').notifier)
        .add(
          Msg(
            id: 'srv-2',
            from: 'kaitlyn',
            to: 'r1',
            body: 'hey',
            ts: DateTime(2026, 6, 13, 10, 7),
          ),
        );

    await _pump(tester, container);
    expect(find.text('10:07 AM'), findsOneWidget);
    expect(find.byKey(const Key('status-heart')), findsNothing);
    expect(find.byKey(const Key('status-clock')), findsNothing);
  });

  testWidgets('an in-flight message shows its timestamp beside the clock', (
    tester,
  ) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);

    container
        .read(messageStoreProvider('r1').notifier)
        .add(
          Msg(
            id: 'cli-1',
            from: 'me',
            to: 'r1',
            body: 'omw',
            ts: DateTime(2026, 6, 13, 10, 9),
            clientMsgId: 'cli-1',
            sendStatus: SendStatus.sending,
          ),
        );

    await _pump(tester, container);
    expect(find.text('10:09 AM'), findsOneWidget);
    expect(find.byKey(const Key('status-clock')), findsOneWidget);
  });

  /// Today, mine at 09:03 then the partner's at 14:32 after a gap, so the day
  /// separator and the gap header carry those times too.
  void addMorningAndAfternoon(ProviderContainer container) {
    final now = DateTime.now();
    final store = container.read(messageStoreProvider('r1').notifier);
    store.add(
      Msg(
        id: 'srv-3',
        from: 'me',
        to: 'r1',
        body: 'morning',
        ts: DateTime(now.year, now.month, now.day, 9, 3),
      ),
    );
    store.add(
      Msg(
        id: 'srv-4',
        from: 'kaitlyn',
        to: 'r1',
        body: 'afternoon',
        ts: DateTime(now.year, now.month, now.day, 14, 32),
      ),
    );
  }

  testWidgets('a 12-hour device shows 12-hour stamps, matching the '
      'separators', (tester) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);
    addMorningAndAfternoon(container);

    await _pump(tester, container);
    expect(find.text('9:03 AM'), findsOneWidget);
    expect(find.text('2:32 PM'), findsOneWidget);
    // The separators use the same clock as the bubbles.
    expect(find.text('Today 9:03 AM'), findsOneWidget);
    expect(find.text('Today 2:32 PM'), findsOneWidget);
    expect(find.text('09:03'), findsNothing);
    expect(find.text('14:32'), findsNothing);
  });

  testWidgets('a 24-hour device shows 24-hour stamps and separators', (
    tester,
  ) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);
    addMorningAndAfternoon(container);

    await _pump(tester, container, use24h: true, onReact: (_, _, _) {});
    expect(find.text('09:03'), findsOneWidget);
    expect(find.text('14:32'), findsOneWidget);
    expect(find.text('Today 09:03'), findsOneWidget);
    expect(find.text('Today 14:32'), findsOneWidget);
    expect(find.textContaining('PM'), findsNothing);

    // The long-press header follows the same setting.
    await tester.longPress(find.text('afternoon'));
    await tester.pumpAndSettle();
    expect(find.textContaining(' at 14:32'), findsOneWidget);
  });

  testWidgets('separators put the day and time on one line, for older days '
      'too', (tester) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);
    final now = DateTime.now();
    final store = container.read(messageStoreProvider('r1').notifier);
    store.add(
      Msg(
        id: 'srv-y',
        from: 'kaitlyn',
        to: 'r1',
        body: 'night',
        ts: DateTime(now.year, now.month, now.day - 1, 21, 41),
      ),
    );
    store.add(
      Msg(
        id: 'srv-t',
        from: 'me',
        to: 'r1',
        body: 'morning',
        ts: DateTime(now.year, now.month, now.day, 6, 12),
      ),
    );

    await _pump(tester, container);
    expect(find.text('Yesterday 9:41 PM'), findsOneWidget);
    expect(find.text('Today 6:12 AM'), findsOneWidget);
    // No bare day label left over from the old two-part headers.
    expect(find.text('Today'), findsNothing);
    expect(find.text('Yesterday'), findsNothing);
  });

  testWidgets('message bubbles have no hover tooltip', (tester) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);

    container
        .read(messageStoreProvider('r1').notifier)
        .add(
          Msg(
            id: 'srv-5',
            from: 'me',
            to: 'r1',
            body: 'no-tooltip-please',
            ts: DateTime(2026, 6, 13, 10, 0),
          ),
        );

    await _pump(tester, container);
    expect(
      find.ancestor(
        of: find.text('no-tooltip-please'),
        matching: find.byType(Tooltip),
      ),
      findsNothing,
    );
  });

  testWidgets('the meta flows after the text, not in a reserved column', (
    tester,
  ) async {
    final container = _container();
    addTearDown(container.dispose);
    await container.read(accountProvider.future);

    const longBody =
        'this is a much longer message that should wrap across several lines '
        'inside the bubble for sure okay';
    container
        .read(messageStoreProvider('r1').notifier)
        .add(
          Msg(
            id: 'srv-6',
            from: 'me',
            to: 'r1',
            body: longBody,
            ts: DateTime(2026, 6, 13, 10, 6),
          ),
        );

    await _pump(tester, container);
    // A reserved gutter overlaps the meta onto the last text line and carves an
    // empty column down the right. The meta should instead follow the text
    // block — its top at or below the text's bottom.
    final textBottom = tester.getRect(find.text(longBody)).bottom;
    final timeTop = tester.getRect(find.text('10:06 AM')).top;
    expect(timeTop, greaterThanOrEqualTo(textBottom - 1));
  });

  group('full date/time on long-press', () {
    Future<void> pumpWithReactions(
      WidgetTester tester,
      ProviderContainer container,
    ) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: ConversationPage(
              room: _room(),
              selfUsername: 'me',
              onSend: (_, _) {},
              onReact: (_, _, _) {},
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('long-pressing a partner message shows its full date and '
        'time above the actions', (tester) async {
      final container = _container();
      addTearDown(container.dispose);
      await container.read(accountProvider.future);
      container
          .read(messageStoreProvider('r1').notifier)
          .add(
            Msg(
              id: 'srv-1',
              from: 'kaitlyn',
              to: 'r1',
              body: 'miss you',
              // Local time so the label is machine-timezone independent.
              ts: DateTime(2026, 6, 13, 15, 42),
            ),
          );

      await pumpWithReactions(tester, container);
      expect(find.byKey(const Key('message-timestamp')), findsNothing);
      await tester.longPress(find.text('miss you'));
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byKey(const Key('message-timestamp')),
          matching: find.text('Saturday, Jun 13, 2026 at 3:42 PM'),
        ),
        findsOneWidget,
      );
      final stamp = tester.getRect(find.byKey(const Key('message-timestamp')));
      final copy = tester.getRect(find.byKey(const Key('action-copy')));
      expect(stamp.bottom, lessThanOrEqualTo(copy.top + 1));
    });

    testWidgets('the timestamp row grows with the system text size instead of '
        'spilling into the actions', (tester) async {
      final container = _container();
      addTearDown(container.dispose);
      await container.read(accountProvider.future);
      container
          .read(messageStoreProvider('r1').notifier)
          .add(
            Msg(
              id: 'srv-1',
              from: 'kaitlyn',
              to: 'r1',
              body: 'big text',
              ts: DateTime(2026, 9, 30, 12, 59),
            ),
          );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(2.5)),
              child: child!,
            ),
            home: ConversationPage(
              room: _room(),
              selfUsername: 'me',
              onSend: (_, _) {},
              onReact: (_, _, _) {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.longPress(find.text('big text'));
      await tester.pumpAndSettle();

      final row = tester.getRect(find.byKey(const Key('message-timestamp')));
      final text = tester.getRect(
        find.text('Wednesday, Sep 30, 2026 at 12:59 PM'),
      );
      expect(text.top, greaterThanOrEqualTo(row.top));
      expect(text.bottom, lessThanOrEqualTo(row.bottom));
      // It keeps breathing room around the scaled text rather than clamping
      // to a fixed height that the text fills (or spills out of).
      expect(row.height, greaterThanOrEqualTo(text.height + 12));
      // The first action starts below the (taller) timestamp row.
      final copy = tester.getRect(find.byKey(const Key('action-copy')));
      expect(copy.top, greaterThanOrEqualTo(row.bottom));
    });

    testWidgets('my own messages show their full date too', (tester) async {
      final container = _container();
      addTearDown(container.dispose);
      await container.read(accountProvider.future);
      container
          .read(messageStoreProvider('r1').notifier)
          .add(
            Msg(
              id: 'srv-1',
              from: 'me',
              to: 'r1',
              body: 'morning',
              ts: DateTime(2026, 1, 2, 9, 6),
            ),
          );

      await pumpWithReactions(tester, container);
      await tester.longPress(find.text('morning'));
      await tester.pumpAndSettle();
      expect(find.text('Friday, Jan 2, 2026 at 9:06 AM'), findsOneWidget);
    });
  });
}
