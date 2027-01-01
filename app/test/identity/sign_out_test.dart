import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/app_lock/app_lock_settings.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/media_upload.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:littlelove/attachment/staged_attachment.dart';
import 'package:littlelove/conversation/link_preview.dart';
import 'package:littlelove/conversation/composer_draft.dart';
import 'package:littlelove/conversation/draft_preview_state.dart';
import 'package:littlelove/conversation/room_hydration_state.dart';
import 'package:littlelove/conversation/room_message_router.dart';
import 'package:littlelove/attachment/attachment_download.dart';
import 'package:littlelove/attachment/media_uploader.dart';
import 'package:littlelove/profile/profile_publish_cache.dart';
import 'package:littlelove/conversation/message_db.dart';
import 'package:littlelove/conversation/staged_media_store.dart';
import 'package:littlelove/conversation/message_search.dart';
import 'package:littlelove/identity/account_local.dart';
import 'package:littlelove/identity/keystore.dart';
import 'package:littlelove/identity/providers.dart';
import 'package:littlelove/identity/sign_out.dart';
import 'package:littlelove/inbox/read_report.dart';
import 'package:littlelove/inbox/read_state_store.dart';
import 'package:littlelove/inbox/server_unread.dart';
import 'package:littlelove/outbox/outbox_store.dart';
import 'package:littlelove/push/push_bootstrap.dart';
import 'package:littlelove/push/push_registration.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:littlelove/pairing/deep_link.dart';
import 'package:littlelove/wire/message.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_push.dart';

/// Pure-async stores (no `dart:io`): real file I/O never completes inside the
/// `testWidgets` fake-async zone, which would hang `signOut`'s awaits. These
/// keep the wipe steps microtask-only so `pump()` deterministically settles
/// everything except the gated outbox clear we're actually probing.
class _NoopAccountStore extends AccountLocalStore {
  _NoopAccountStore() : super(homeDirectory: Directory.systemTemp);
  @override
  Future<LocalAccount?> load() async => null;
  @override
  Future<void> delete() async {}
}

/// An account file that can't be deleted.
class _StuckAccountStore extends _NoopAccountStore {
  @override
  Future<void> delete() async => throw const FileSystemException('stuck');
}

class _StuckKeystore extends InMemoryKeystore {
  @override
  Future<void> delete(String key) async =>
      throw const FileSystemException('stuck');
}

class _NoopReadStateStore extends ReadStateStore {
  _NoopReadStateStore() : super(homeDirectory: Directory.systemTemp);
  @override
  Future<void> clear() async {}
}

/// Outbox whose `clear()` blocks on an external gate, so a test can observe
/// whether `signOut` waits for the wipe to finish before completing.
class _GatedOutbox implements OutboxStore {
  _GatedOutbox(this._gate);
  final Future<void> _gate;
  bool cleared = false;

  @override
  Future<void> clear() async {
    await _gate;
    cleared = true;
  }

  @override
  Future<void> enqueue({
    required String clientMsgId,
    required String roomId,
    required Map<String, String> bodies,
    DateTime? createdAt,
    SendNotify? notify,
    String? unsends,
  }) async {}

  @override
  Future<List<OutboxRow>> pending() async => const [];

  @override
  Future<OutboxRow?> lookup(String clientMsgId) async => null;

  @override
  Future<bool> remove(String clientMsgId) async => false;

  @override
  Future<void> markAttempt(
    String clientMsgId, {
    String? error,
    bool reset = false,
  }) async {}
}

/// Records whether sign-out wiped the local message store. Like the outbox,
/// the message DB is device-global (not account-scoped), so it MUST be cleared
/// or a new account on this device could read the previous user's decrypted
/// messages.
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

  bool cleared = false;

  @override
  Future<void> clear() async => cleared = true;

  @override
  Future<void> upsert(Msg msg, {required String roomId}) async {}
  @override
  Future<List<Msg>> messagesFor(String roomId) async => const [];
  @override
  Future<void> reconcile(String clientMsgId, Msg server) async {}
  @override
  Future<void> applyDelete(
    String targetId, {
    required String requestedBy,
  }) async {}
  @override
  Future<void> deleteForMe(String targetId) async {}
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
  }) async {}
  @override
  Future<void> applyEdit(
    String targetId, {
    required String requestedBy,
    required String text,
    LinkPreview? preview,
  }) async {}
  @override
  Future<void> markRead(List<String> ids) async {}
  @override
  Future<String?> highWaterMark(String roomId) async => null;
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

/// Notes when sign-out stops and starts it.
class _RecordingRouter extends RoomMessageRouter {
  _RecordingRouter(this.log, {required super.ref});
  final List<String> log;
  @override
  Future<void> stop() async => log.add('stop');
  @override
  void start() => log.add('start');
}

class _LoggingMessageDb extends _FakeMessageDb {
  _LoggingMessageDb(this.log);
  final List<String> log;
  @override
  Future<void> clear() async => log.add('wipe');
}

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

/// Mount a trivial Consumer purely to capture a real [WidgetRef] for
/// [signOut], which the production caller (HomeScreen) passes from a widget.
Future<WidgetRef> _mountRef(WidgetTester t, List<Override> overrides) async {
  late WidgetRef captured;
  await t.pumpWidget(
    ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        home: Consumer(
          builder: (context, ref, _) {
            captured = ref;
            return const SizedBox();
          },
        ),
      ),
    ),
  );
  return captured;
}

void main() {
  // signOut clears the SharedPreferences-backed profile avatar cache; the mock
  // makes getInstance() resolve on a microtask instead of hanging the fake-async
  // zone (real platform-channel I/O never completes here).
  setUp(() => SharedPreferences.setMockInitialValues({}));

  List<Override> baseOverrides(
    OutboxStore outbox,
    MessageDb messageDb, {
    bool realMediaWipe = false,
    bool rebuildReadStateStore = false,
    bool realPush = false,
  }) => [
    // Real file I/O never completes in the testWidgets fake-async zone.
    if (!realMediaWipe)
      attachmentCacheWipeProvider.overrideWithValue(() async {}),
    if (!realPush) pushUnregisterProvider.overrideWithValue(() async {}),
    keystoreProvider.overrideWithValue(InMemoryKeystore()),
    accountLocalStoreProvider.overrideWithValue(_NoopAccountStore()),
    if (rebuildReadStateStore)
      readStateStoreProvider.overrideWith((_) => _NoopReadStateStore())
    else
      readStateStoreProvider.overrideWithValue(_NoopReadStateStore()),
    outboxStoreProvider.overrideWith((_) async => outbox),
    messageDbProvider.overrideWith((_) async => messageDb),
  ];

  testWidgets('signOut does not complete until the outbox clear resolves', (
    t,
  ) async {
    final gate = Completer<void>();
    final outbox = _GatedOutbox(gate.future);
    final ref = await _mountRef(t, baseOverrides(outbox, _FakeMessageDb()));

    var done = false;
    final fut = signOut(ref).then((_) => done = true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 10));

    // Outbox wipe is still gated, so sign-out must not have completed: a new
    // account could otherwise re-send the previous user's queued messages.
    expect(done, isFalse, reason: 'sign-out must await the outbox clear');
    expect(outbox.cleared, isFalse);

    gate.complete();
    await t.pumpAndSettle();
    await fut;

    expect(outbox.cleared, isTrue);
    expect(done, isTrue);
  });

  testWidgets('signOut clears the local message store', (t) async {
    final messageDb = _FakeMessageDb();
    final ref = await _mountRef(
      t,
      baseOverrides(_GatedOutbox(Future<void>.value()), messageDb),
    );

    await signOut(ref);
    await t.pumpAndSettle();

    expect(messageDb.cleared, isTrue);
  });

  testWidgets('signOut stops notifications before anything is wiped, and only '
      'the next account starts them again', (t) async {
    LocalAccount account(String username) => LocalAccount(
      username: username,
      ed25519PubBase64: '',
      x25519PubBase64: '',
      createdAt: DateTime.utc(2026),
    );
    LocalAccount? signedIn = account('court');
    final push = FakePushService();
    final outbox = _GatedOutbox(Future<void>.value());
    final ref = await _mountRef(t, [
      ...baseOverrides(outbox, _FakeMessageDb(), realPush: true),
      accountProvider.overrideWith((_) async => signedIn),
      pushServiceProvider.overrideWithValue(push),
      deviceIdStoreProvider.overrideWithValue(MemoryDeviceIds()),
      liveConnectionProvider.overrideWith(
        (_) => Completer<LiveConnection>().future,
      ),
    ]);
    // The home screen is still up, and watching, all through a sign-out.
    final sub = ProviderScope.containerOf(
      t.element(find.byType(SizedBox)),
    ).listen(pushBootstrapProvider, (_, _) {});
    addTearDown(sub.close);
    await t.pumpAndSettle();
    expect(push.calls, ['requestPermission']);

    push.onUnregister = () => expect(outbox.cleared, isFalse);
    signedIn = null;
    await signOut(ref);
    await t.pumpAndSettle();
    expect(push.calls, ['requestPermission', 'unregister']);

    signedIn = account('kaitlyn');
    ref.invalidate(accountProvider);
    await t.pumpAndSettle();
    expect(push.calls, [
      'requestPermission',
      'unregister',
      'requestPermission',
    ]);
  });

  /// Sign out with one step failing, and return what iOS was asked to do.
  Future<List<String>> failedSignOut(WidgetTester t, Override failing) async {
    final push = FakePushService();
    final ref = await _mountRef(t, [
      ...baseOverrides(
        _GatedOutbox(Future<void>.value()),
        _FakeMessageDb(),
        realPush: true,
      ),
      failing,
      accountProvider.overrideWith(
        (_) async => LocalAccount(
          username: 'court',
          ed25519PubBase64: '',
          x25519PubBase64: '',
          createdAt: DateTime.utc(2026),
        ),
      ),
      pushServiceProvider.overrideWithValue(push),
      deviceIdStoreProvider.overrideWithValue(MemoryDeviceIds()),
      liveConnectionProvider.overrideWith(
        (_) => Completer<LiveConnection>().future,
      ),
    ]);
    final sub = ProviderScope.containerOf(
      t.element(find.byType(SizedBox)),
    ).listen(pushBootstrapProvider, (_, _) {});
    addTearDown(sub.close);
    await t.pumpAndSettle();

    await expectLater(signOut(ref), throwsA(isA<FileSystemException>()));
    await t.pumpAndSettle();
    return push.calls;
  }

  testWidgets('a sign-out that fails with the account intact leaves '
      'notifications working', (t) async {
    final calls = await failedSignOut(
      t,
      keystoreProvider.overrideWithValue(_StuckKeystore()),
    );
    expect(calls, ['requestPermission', 'unregister', 'requestPermission']);
  });

  testWidgets('a sign-out that fails once the key is gone never registers the '
      'phone again', (t) async {
    final calls = await failedSignOut(
      t,
      accountLocalStoreProvider.overrideWithValue(_StuckAccountStore()),
    );
    expect(calls, ['requestPermission', 'unregister']);
  });

  testWidgets('signOut drops the unread counts and the reads on their way', (
    t,
  ) async {
    final ref = await _mountRef(
      t,
      baseOverrides(_GatedOutbox(Future<void>.value()), _FakeMessageDb()),
    );
    ref.read(serverUnreadProvider.notifier).set('room1', 3);
    ref.read(readReportProvider.notifier)
      ..received('room1', '01JA')
      ..report('room1');
    expect(ref.read(freshUnreadProvider), isNotEmpty);

    await signOut(ref);
    await t.pumpAndSettle();
    expect(ref.read(serverUnreadProvider), isEmpty);
    expect(ref.read(freshUnreadProvider), isEmpty);
    expect(ref.read(readReportProvider), isEmpty);
  });

  testWidgets('signOut gives the next account a fresh read-state store', (
    t,
  ) async {
    // [ReadStateStore.clear] closes its instance to late saves for good, so the
    // next account on this device needs a new one or its markers never save.
    final ref = await _mountRef(
      t,
      baseOverrides(
        _GatedOutbox(Future<void>.value()),
        _FakeMessageDb(),
        rebuildReadStateStore: true,
      ),
    );
    final before = ref.read(readStateStoreProvider);

    await signOut(ref);
    await t.pumpAndSettle();

    expect(identical(ref.read(readStateStoreProvider), before), isFalse);
  });

  testWidgets('signOut drops staged (unsent) media from memory', (t) async {
    final ref = await _mountRef(
      t,
      baseOverrides(_GatedOutbox(Future<void>.value()), _FakeMessageDb()),
    );
    ref.read(stagedMediaProvider('r1').notifier).addAll([
      StagedAttachment(
        bytes: Uint8List.fromList([1]),
        filename: 'a.mp4',
        mime: 'video/mp4',
      ),
    ]);

    await signOut(ref);
    await t.pumpAndSettle();

    // The next account on this device must not inherit the tray.
    expect(ref.read(stagedMediaProvider('r1')), isEmpty);
  });

  testWidgets('signOut forgets draft previews and loaded-history flags', (
    t,
  ) async {
    final ref = await _mountRef(
      t,
      baseOverrides(_GatedOutbox(Future<void>.value()), _FakeMessageDb()),
    );
    ref
        .read(draftPreviewProvider('r1').notifier)
        .set(const ComposerDraft(text: 'for your eyes only'));
    ref.read(roomHydratedProvider('r1').notifier).markHydrated();

    await signOut(ref);
    await t.pumpAndSettle();

    // The next account must not see the last one's draft text on a row.
    expect(ref.read(draftPreviewProvider('r1')), isNull);
    expect(ref.read(roomHydratedProvider('r1')), isFalse);
  });

  testWidgets('signOut puts the Face ID lock back to its defaults', (t) async {
    SharedPreferences.setMockInitialValues({
      'appLock.enabled': false,
      'appLock.lockAfter': 'oneHour',
    });
    final ref = await _mountRef(
      t,
      baseOverrides(_GatedOutbox(Future<void>.value()), _FakeMessageDb()),
    );
    await ref
        .read(appLockSettingsProvider.notifier)
        .setLockAfter(LockAfter.oneHour);

    await signOut(ref);
    await t.pumpAndSettle();

    final settings = ref.read(appLockSettingsProvider);
    expect(settings.enabled, isTrue);
    expect(settings.lockAfter, LockAfter.oneMinute);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('appLock.enabled'), isNull);
    expect(prefs.getString('appLock.lockAfter'), isNull);
  });

  testWidgets('signOut preserves a captured pair-link code', (t) async {
    final outbox = _GatedOutbox(Future<void>.value());
    final ref = await _mountRef(t, baseOverrides(outbox, _FakeMessageDb()));

    // The invitee flow is "tap /pair/<code> link → sign out of the old account
    // → sign up → auto-pair". The cold-launch link is pulled from the native
    // buffer only once, so the captured code MUST survive sign-out for the new
    // account's PairingScreen to consume it. Regression guard: sign-out must
    // not clear it.
    ref.read(pendingPairCodeProvider.notifier).state = 'amber-fern-locket-tide';

    await signOut(ref);
    await t.pumpAndSettle();

    expect(ref.read(pendingPairCodeProvider), 'amber-fern-locket-tide');
  });

  testWidgets('sign-out deletes downloaded media, including channel pictures', (
    t,
  ) async {
    final saved = PathProviderPlatform.instance;
    final tmp = Directory.systemTemp.createTempSync('signout_media');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    addTearDown(() {
      PathProviderPlatform.instance = saved;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final media = File('${tmp.path}/attachments/blob.jpg');
    await t.runAsync(() async {
      await media.create(recursive: true);
    });
    final ref = await _mountRef(
      t,
      baseOverrides(
        _GatedOutbox(Future<void>.value()),
        _FakeMessageDb(),
        realMediaWipe: true,
      ),
    );

    // Real file I/O completes in the real zone but its continuations run in
    // the fake-async zone, so alternate real waits with pumps until it settles.
    var done = false;
    final fut = signOut(ref).then((_) => done = true);
    for (var i = 0; i < 200 && !done; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await t.pump();
    }
    await fut;

    expect(Directory('${tmp.path}/attachments').existsSync(), isFalse);
  });

  testWidgets('sign-out deletes my own profile photo', (t) async {
    final tmp = Directory.systemTemp.createTempSync('signout_avatar');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final photo = File('${tmp.path}/avatar_1.jpg')..writeAsStringSync('me');
    final ref = await _mountRef(t, [
      ...baseOverrides(_GatedOutbox(Future<void>.value()), _FakeMessageDb()),
      accountProvider.overrideWith(
        (_) async => LocalAccount(
          username: 'court',
          ed25519PubBase64: '',
          x25519PubBase64: '',
          createdAt: DateTime.utc(2026),
          avatarPath: photo.path,
        ),
      ),
    ]);
    await ref.read(accountProvider.future);

    var done = false;
    final out = signOut(ref).then((_) => done = true);
    for (var i = 0; i < 200 && !done; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await t.pump();
    }
    await out;
    expect(photo.existsSync(), isFalse);
  });

  /// Sign out with a running message router; what happened, in order.
  Future<List<String>> routerLog(
    WidgetTester t, {
    Keystore? keystore,
    void Function(WidgetRef ref)? before,
    void Function(WidgetRef ref)? after,
  }) async {
    final log = <String>[];
    final ref = await _mountRef(t, [
      ...baseOverrides(
        _GatedOutbox(Future<void>.value()),
        _LoggingMessageDb(log),
      ),
      if (keystore != null) keystoreProvider.overrideWithValue(keystore),
      accountProvider.overrideWith(
        (_) async => LocalAccount(
          username: 'court',
          ed25519PubBase64: '',
          x25519PubBase64: '',
          createdAt: DateTime.utc(2026),
        ),
      ),
      roomMessageRouterProvider.overrideWith(
        (ref) => _RecordingRouter(log, ref: ref),
      ),
      liveConnectionProvider.overrideWith((_) {
        log.add('connect');
        return Completer<LiveConnection>().future;
      }),
    ]);
    ref.read(roomMessageRouterProvider);
    await ref.read(accountProvider.future);
    before?.call(ref);
    try {
      await signOut(ref);
    } on FileSystemException catch (_) {
      // The caller made it fail.
    }
    after?.call(ref);
    await t.pumpAndSettle();
    return log;
  }

  testWidgets('messages stop arriving before the wipe, and start again for '
      'the next account', (t) async {
    final log = await routerLog(t);
    expect(log.where((e) => e != 'connect'), ['stop', 'wipe', 'start']);
  });

  testWidgets('a sign-out that fails with the account intact goes back to '
      'work: a new connection, messages and photo uploads', (t) async {
    late MediaUploader uploader;
    final log = await routerLog(
      t,
      keystore: _StuckKeystore(),
      before: (ref) {
        ref.listenManual(liveConnectionProvider, (_, _) {});
        uploader = ref.read(mediaUploaderProvider);
      },
      after: (ref) => expect(
        identical(ref.read(mediaUploaderProvider), uploader),
        isFalse,
        reason: 'the stopped one never sends again',
      ),
    );
    expect(log, ['connect', 'stop', 'wipe', 'start', 'connect']);
  });

  testWidgets('leaving the screen in the middle of a sign-out does not stop '
      'it', (t) async {
    final gate = Completer<void>();
    final messageDb = _FakeMessageDb();
    final keystore = InMemoryKeystore();
    await keystore.write('llove.master.court', 'secret');
    final overrides = [
      ...baseOverrides(_GatedOutbox(gate.future), messageDb),
      keystoreProvider.overrideWithValue(keystore),
      accountProvider.overrideWith(
        (_) async => LocalAccount(
          username: 'court',
          ed25519PubBase64: '',
          x25519PubBase64: '',
          createdAt: DateTime.utc(2026),
        ),
      ),
    ];
    final ref = await _mountRef(t, overrides);
    await ref.read(accountProvider.future);

    final out = signOut(ref);
    await t.pump();
    // Swiped back: the screen that asked is gone, the app isn't.
    await t.pumpWidget(
      ProviderScope(overrides: overrides, child: const SizedBox()),
    );
    gate.complete();
    await out;
    await t.pumpAndSettle();

    expect(messageDb.cleared, isTrue);
    expect(await keystore.read('llove.master.court'), isNull);
  });

  testWidgets('the next account gets an outbox that still takes sends, and '
      'can download photos', (t) async {
    var opened = 0;
    final ref = await _mountRef(t, [
      ...baseOverrides(_GatedOutbox(Future<void>.value()), _FakeMessageDb()),
      outboxStoreProvider.overrideWith((_) async {
        opened++;
        return _GatedOutbox(Future<void>.value());
      }),
      attachmentCacheWipeProvider.overrideWithValue(() async {
        // The real one, minus the disk: fake-async never finishes file I/O.
        unawaited(wipeAttachmentsCache().catchError((_) {}));
      }),
    ]);
    await signOut(ref);
    await t.pumpAndSettle();

    await ref.read(outboxStoreProvider.future);
    expect(opened, 2, reason: 'clearing closed the first one for good');
    expect(attachmentDownloadsAllowed, isTrue);
  });

  testWidgets('a profile photo that finishes uploading during sign-out is '
      'not remembered for the next account', (t) async {
    final ref = await _mountRef(
      t,
      baseOverrides(_GatedOutbox(Future<void>.value()), _FakeMessageDb()),
    );
    final uploading = ref.read(profilePublishCacheProvider);
    await signOut(ref);
    await t.pumpAndSettle();

    await uploading.setAvatar(_avatar, 'BLOB');
    final next = ref.read(profilePublishCacheProvider);
    expect(await next.avatar(), isNull);
    await next.setAvatar(_avatar, 'BLOB');
    expect(await next.avatarKey(), 'BLOB');
  });
}

const _avatar = AttachmentDescriptor(
  blobKey: 'BLOB',
  contentKeyB64: '',
  nonceB64: '',
  mime: 'image/jpeg',
  filename: 'avatar.jpg',
  size: 1,
  width: 1,
  height: 1,
  durationMs: null,
  thumbB64: '',
);
