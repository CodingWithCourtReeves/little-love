import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/media_upload.dart';
import 'package:littlelove/conversation/link_preview.dart';
import 'package:littlelove/conversation/composer_draft.dart';
import 'package:littlelove/conversation/change_slot.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/conversation/message_search.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/keystore.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/identity/sign_out.dart';
import 'package:littlelove/inbox/inbox_state.dart';
import 'package:littlelove/inbox/read_state_store.dart';
import 'package:littlelove/outbox/outbox_store.dart';
import 'package:littlelove/pairing/pairing_transport.dart';
import 'package:littlelove/profile/own_photo.dart';
import 'package:littlelove/push/push_registration.dart';
import 'package:littlelove/screens/auth/auth_gate.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:littlelove/wire/message.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../outbox/memory_outbox_store.dart';

/// A pairing transport that resolves immediately so HomeScreen's empty state
/// (PairingScreen) renders its static content — no infinite spinner, so
/// `pumpAndSettle` settles for the menu/dialog interactions below.
class _FakeTransport implements PairingTransport {
  @override
  Future<InviteCreatedFrame> createInvite() async => InviteCreatedFrame(
    code: 'abandon-ability-able-about',
    qrPngBase64: '',
    expiresAt: DateTime.utc(2026, 6, 20),
  );
  @override
  Future<InviteConsumedFrame> consumeInvite({
    required String code,
    required Uint8List signature,
  }) async => const InviteConsumedFrame(roomId: 'r1', name: '', members: []);
}

/// No-op ReadStateStore so sign-out doesn't do real file I/O, which never
/// settles under the widget-test fake-async clock.
class _FakeReadStateStore implements ReadStateStore {
  @override
  Future<Map<String, DateTime>> load() async => const {};
  @override
  Future<void> save(Map<String, DateTime> state) async {}
  @override
  Future<void> clear() async {}
}

/// No-op message store so sign-out's `clear()` doesn't hit the keychain/ffi
/// under the widget-test binding.
class _FakeMessageDb implements MessageDb {
  @override
  Future<Map<String, String>> pendingReads() async => const {};
  @override
  Future<void> savePendingRead(String roomId, String upTo) async {}
  @override
  Future<void> removePendingRead(String roomId, String upTo) async {}

  @override
  Future<List<MediaUpload>> uploads() async => const [];
  @override
  Future<void> addUpload(MediaUpload upload) async {}
  @override
  Future<bool> updateUpload(MediaUpload upload) async => false;
  @override
  Future<bool> removeUpload(String clientMsgId) async => false;

  @override
  Future<void> clear() async {}
  @override
  Future<void> upsert(Msg msg, {required String roomId}) async {}
  @override
  Future<List<Msg>> messagesFor(String roomId) async => const [];
  @override
  Future<void> reconcile(String clientMsgId, Msg server) async {}
  @override
  Future<void> applyDelete(String t, {required String requestedBy}) async {}
  @override
  Future<void> deleteForMe(String t) async {}
  @override
  Future<Set<String>> deletedForMeIds() async => const {};
  @override
  Future<Set<String>> roomIds() async => const {};
  @override
  Future<List<AttachmentDescriptor>> purgeRoom(String roomId) async => const [];
  @override
  Future<void> applyReaction(
    String t,
    String u,
    String e, {
    int photo = 0,
    String? changeId,
  }) async {}
  @override
  Future<void> applyEdit(
    String t, {
    required String requestedBy,
    required String text,
    LinkPreview? preview,
    String? changeId,
  }) async {}
  @override
  Future<void> markRead(List<String> ids) async {}
  @override
  Future<String?> highWaterMark(String roomId) async => null;
  @override
  Future<void> advanceHighWaterMark(String roomId, String id) async {}
  @override
  Future<Map<String, String>> unsentBy() async => const {};
  @override
  Future<Map<ChangeSlot, String>> appliedChanges() async => const {};
  @override
  Future<List<SearchHit>> search(
    String query, {
    String? roomId,
    String? from,
    int limit = 50,
    SearchOrder order = SearchOrder.relevance,
  }) async => const [];
  @override
  Future<ComposerDraft?> draftFor(String roomId) async => null;
  @override
  Future<void> saveDraft(String roomId, ComposerDraft draft) async {}
}

class _StubStore implements AccountLocalStore {
  _StubStore(this.value);
  LocalAccount? value;
  @override
  Future<LocalAccount?> load() async => value;
  @override
  Future<void> save(LocalAccount a) async {
    value = a;
  }

  @override
  Future<void> delete() async {
    value = null;
  }
}

void main() {
  // ProfileScreen (reached for the sign-out flow) embeds the wallpaper picker,
  // which reads SharedPreferences.
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('null account renders the choice screen', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountLocalStoreProvider.overrideWithValue(_StubStore(null)),
        ],
        child: const MaterialApp(home: AuthGate()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Get started'), findsOneWidget);
    expect(find.text('I have a recovery phrase'), findsOneWidget);
  });

  testWidgets('populated account renders the inbox shell', (tester) async {
    final acc = LocalAccount(
      username: 'court',
      ed25519PubBase64: 'AAAA',
      x25519PubBase64: 'BBBB',
      createdAt: DateTime.utc(2026),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountLocalStoreProvider.overrideWithValue(_StubStore(acc)),
          // Pretend the room list has synced so HomeScreen shows the empty
          // pairing state rather than the "still syncing" blank canvas.
          inboxSyncedProvider.overrideWith((ref) => true),
          liveConnectionProvider.overrideWith(
            (_) => Completer<LiveConnection>().future,
          ),
          pairingTransportProvider.overrideWithValue(_FakeTransport()),
        ],
        child: const MaterialApp(home: AuthGate()),
      ),
    );
    await tester.pumpAndSettle();
    // HomeScreen renders the empty-rooms pairing placeholder when no rooms are
    // registered.
    expect(find.textContaining('PAIR WITH YOUR PARTNER'), findsOneWidget);
  });

  testWidgets('sign out wipes the account and returns to the choice screen', (
    tester,
  ) async {
    final acc = LocalAccount(
      username: 'court',
      ed25519PubBase64: 'AAAA',
      x25519PubBase64: 'BBBB',
      createdAt: DateTime.utc(2026),
    );
    final store = _StubStore(acc);
    final keystore = InMemoryKeystore();
    await keystore.write('llove.master.court', 'seed');
    final wiping = Completer<void>();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountLocalStoreProvider.overrideWithValue(store),
          keystoreProvider.overrideWithValue(keystore),
          readStateStoreProvider.overrideWithValue(_FakeReadStateStore()),
          outboxStoreProvider.overrideWith((_) async => MemoryOutboxStore()),
          messageDbProvider.overrideWith((_) async => _FakeMessageDb()),
          // No real socket.
          liveConnectionProvider.overrideWith(
            (_) => Completer<LiveConnection>().future,
          ),
          pairingTransportProvider.overrideWithValue(_FakeTransport()),
          inboxSyncedProvider.overrideWith((ref) => true),
          // Real file I/O never completes in the fake-async zone.
          attachmentCacheWipeProvider.overrideWithValue(() => wiping.future),
          ownPhotoWipeProvider.overrideWithValue(() async {}),
          // No platform to unregister from.
          pushUnregisterProvider.overrideWithValue(() async {}),
        ],
        child: const MaterialApp(home: AuthGate()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('PAIR WITH YOUR PARTNER'), findsOneWidget);

    // Open the profile (top-left avatar) and sign out from there.
    await tester.tap(find.byKey(const Key('home-open-profile')));
    await tester.pumpAndSettle();
    final picking = Completer<String?>();
    const picker = MethodChannel('plugins.flutter.io/image_picker');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      picker,
      (_) => picking.future,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        picker,
        null,
      ),
    );
    await tester.tap(find.byKey(const Key('profile-avatar')));
    final signOutBtn = find.byKey(const Key('profile-sign-out'));
    await tester.ensureVisible(signOutBtn);
    await tester.pumpAndSettle();
    await tester.tap(signOutBtn);
    await tester.pumpAndSettle();
    // The spinner never settles.
    Future<void> busy() => tester.pumpFrames(
      tester.widget(find.byType(ProviderScope)),
      const Duration(seconds: 1),
    );
    await tester.tap(find.byKey(const Key('confirm-signout')));
    await busy();

    // Until it's done there is no going back, where a chat could be opened and
    // left on screen for the next account.
    await tester.pageBack();
    await busy();
    expect(find.text('Profile'), findsOneWidget);
    // Nor saving anything: it would write the deleted account back.
    final name = find.byKey(const Key('profile-display-name'));
    await tester.ensureVisible(name);
    await busy();
    await tester.enterText(name, 'Court');
    await tester.tap(
      find.byKey(const Key('profile-save-name')),
      warnIfMissed: false,
    );
    await tester.pump();
    expect(store.value?.displayName, isNull);
    wiping.complete();
    // A photo picked before the sign-out arrives while the screen slides away.
    for (var i = 0; i < 20 && store.value != null; i++) {
      await tester.pump();
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Profile'), findsOneWidget);
    picking.complete('/not/there.jpg');
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    expect(
      find.text("Couldn't update photo"),
      findsNothing,
      reason: 'it tried to save it',
    );
    await tester.pumpAndSettle();

    // The local identity is gone...
    expect(store.value, isNull);
    expect(await keystore.read('llove.master.court'), isNull);
    // ...and we're back at the signup choice screen.
    expect(find.text('Get started'), findsOneWidget);
  });
}
