import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/conversation/message_store.dart';
import 'package:littlelove/conversation/room_key_cache.dart';
import 'package:littlelove/identity/keypair.dart';
import 'package:littlelove/inbox/room.dart';
import 'package:littlelove/outbox/outbox_drain.dart';
import 'package:littlelove/outbox/outbox_refusal.dart';
import 'package:littlelove/outbox/outbox_rehydrate.dart';
import 'package:littlelove/outbox/outbox_retry.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/message.dart';

import 'memory_outbox_store.dart';

Msg _sending(String id) => Msg(
  id: id,
  from: 'court',
  to: 'r1',
  body: 'hi',
  ts: DateTime.utc(2027, 1, 1),
  clientMsgId: id,
  sendStatus: SendStatus.sending,
);

void main() {
  late ProviderContainer container;
  late MemoryOutboxStore store;
  late List<String> sent;
  late OutboxDrain drain;

  MessageStore messages(String roomId) =>
      container.read(messageStoreProvider(roomId).notifier);
  SendStatus statusOf(String id) => container
      .read(messageStoreProvider('r1'))
      .singleWhere((m) => m.id == id)
      .sendStatus;
  Future<void> enqueue(String id, {String body = 'ct', int second = 0}) async {
    await store.enqueue(
      clientMsgId: id,
      roomId: 'r1',
      bodies: {'k': body},
      createdAt: DateTime.utc(2027, 1, 1, 0, 0, second),
    );
    messages('r1').add(_sending(id));
  }

  OutboxDrain newDrain() => OutboxDrain(
    store: store,
    send: (frame) => sent.add(frame.clientMsgId),
    messages: messages,
  );

  setUp(() {
    container = ProviderContainer();
    addTearDown(container.dispose);
    store = MemoryOutboxStore();
    sent = [];
    drain = newDrain();
  });

  final tooLarge = 'x' * (SendFrame.maxBodyBytes + 1);

  test('a refused send shows as failed and keeps its outbox row', () async {
    await enqueue('a');
    await refuseOutboxSend(
      store: store,
      messages: messages,
      clientMsgId: 'a',
      code: 'Internal',
    );
    expect(statusOf('a'), SendStatus.failed);
    expect((await store.lookup('a'))!.refused, isTrue);
  });

  test(
    'a refusal for a send that already left the outbox is ignored',
    () async {
      messages('r1').add(_sending('a'));
      await refuseOutboxSend(
        store: store,
        messages: messages,
        clientMsgId: 'a',
        code: 'Internal',
      );
      expect(statusOf('a'), SendStatus.sending);
    },
  );

  test('a body over the limit fails without being sent, and the sends behind '
      'it still go out', () async {
    await enqueue('big', body: tooLarge);
    await enqueue('next', second: 1);
    await drain.runOnce();
    expect(sent, ['next']);
    expect(statusOf('big'), SendStatus.failed);
    expect(statusOf('next'), SendStatus.sending);
  });

  test('retrying a body over the limit lands back on failed', () async {
    await enqueue('big', body: tooLarge);
    await drain.runOnce();
    await retryOutboxSend(
      store: store,
      drain: drain,
      messages: messages,
      clientMsgId: 'big',
    );
    expect(sent, isEmpty);
    expect(statusOf('big'), SendStatus.failed);
  });

  test('a refused send that goes out again on a reconnect shows as sending, so '
      'it can\'t also be retried by hand and arrive twice', () async {
    await enqueue('a');
    await refuseOutboxSend(
      store: store,
      messages: messages,
      clientMsgId: 'a',
      code: 'Internal',
    );
    await newDrain().runOnce();
    expect(sent, ['a']);
    expect(statusOf('a'), SendStatus.sending);
    expect((await store.lookup('a'))!.refused, isFalse);
  });

  group('after a restart', () {
    Future<SendStatus> rehydrated(
      Map<String, String> Function(String) bodies, {
      String? refusedWith,
    }) async {
      final me = await deriveIdentity(Uint8List(16));
      final self = base64.encode(me.x25519PublicKey);
      await store.enqueue(clientMsgId: 'a', roomId: 'r1', bodies: bodies(self));
      if (refusedWith != null) {
        await refuseOutboxSend(
          store: store,
          messages: messages,
          clientMsgId: 'a',
          code: refusedWith,
        );
      }
      await rehydrateOutbox(
        store: store,
        me: 'court',
        identity: me,
        keyCache: container.read(roomKeyCacheProvider),
        rooms: [
          Room(
            roomId: 'r1',
            name: '',
            members: [
              Member(
                username: 'court',
                ed25519PubBase64: base64.encode(me.ed25519PublicKey),
                x25519PubBase64: self,
              ),
            ],
            createdAt: DateTime.utc(2027, 1, 1),
          ),
        ],
        getMessageStore: messages,
        decrypt: (_, _) async => 'hi',
      );
      return statusOf('a');
    }

    test('a refused send comes back as failed', () async {
      expect(
        await rehydrated((self) => {self: 'ct'}, refusedWith: 'Internal'),
        SendStatus.failed,
      );
    });

    test(
      'a send stuck over the limit by an older build comes back as failed',
      () async {
        expect(await rehydrated((self) => {self: tooLarge}), SendStatus.failed);
      },
    );
  });
}
