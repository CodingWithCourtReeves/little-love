import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';

import '../attachment/attachment_descriptor.dart';
import '../attachment/media_upload.dart';
import '../channel/channel_picture.dart';
import '../wire/message.dart';
import 'change_slot.dart';
import 'composer_draft.dart';
import 'link_preview.dart';
import 'message_content.dart';
import 'reply_ref.dart';
import 'message_db_key.dart';
import 'message_search.dart';

/// Local, SQLCipher-encrypted projection of the server's message stream.
///
/// This is a **rebuildable cache**, never the source of truth: decrypted
/// plaintext is reproducible from the server's ciphertext + the room key. All
/// writes are idempotent upserts keyed by the server message id, mirroring the
/// invariants in [MessageStore] (tombstones, optimistic reconcile, out-of-order
/// read receipts). Mirrors the [OutboxStore] shape: an abstract surface, a
/// SQLCipher-backed production impl, and a `.test` factory that wraps a plain
/// ffi [Database] so unit tests skip the native crypto layer.
abstract class MessageDb {
  static const schemaVersion = 11;

  /// SQLCipher-backed impl living at `<app-support>/messages.db`.
  static Future<MessageDb> open() async {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    final path = p.join(dir.path, 'messages.db');
    final key = await MessageDbKey.loadOrCreate();
    final db = await openDatabase(
      path,
      password: key,
      version: schemaVersion,
      onCreate: onCreate,
      onUpgrade: onUpgrade,
    );
    return SqliteMessageDb(db);
  }

  /// Test factory: wrap an already-open sqflite [Database] (typically the ffi
  /// in-memory one), skipping the native SQLCipher layer.
  factory MessageDb.test(Database db) = SqliteMessageDb;

  static Future<void> onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE messages (
        id            TEXT NOT NULL,
        room_id       TEXT NOT NULL,
        from_user     TEXT NOT NULL,
        body          TEXT NOT NULL,
        ts            INTEGER NOT NULL,
        send_status   INTEGER NOT NULL,
        client_msg_id TEXT,
        attachment    TEXT,
        link_preview  TEXT,
        call_outcome  TEXT,
        reactions     TEXT NOT NULL DEFAULT '{}',
        deleted       INTEGER NOT NULL DEFAULT 0,
        deleted_by    TEXT,
        edited        INTEGER NOT NULL DEFAULT 0,
        reply_to      TEXT,
        channel_update TEXT,
        raw_body      TEXT,
        album         TEXT,
        PRIMARY KEY (id)
      )
    ''');
    await db.execute(
      'CREATE INDEX messages_room_id_idx ON messages(room_id, id)',
    );
    // Per-room high-water-mark for delta sync; see [advanceHighWaterMark].
    await db.execute('''
      CREATE TABLE room_sync (
        room_id TEXT PRIMARY KEY,
        hwm     TEXT NOT NULL
      )
    ''');
    // Tombstones survive restarts so an out-of-order delete still suppresses a
    // later-arriving target (mirrors MessageStore._deleted).
    await db.execute('''
      CREATE TABLE tombstones (
        target_id    TEXT PRIMARY KEY,
        requested_by TEXT NOT NULL
      )
    ''');
    await _createPendingEdits(db);
    await _createFts(db);
    await _createDrafts(db);
    await _createDeletedForMe(db);
    await _createMediaUploads(db);
    await _createPendingReads(db);
    await _createAppliedChanges(db);
  }

  static Future<void> onUpgrade(Database db, int oldV, int newV) async {
    // NB: the CLAUDE.md "schema-only migrations" rule governs the server's
    // Postgres SQL migrations. This is the local SQLCipher *cache*, a rebuildable
    // projection of the server stream — so a deterministic backfill that reads
    // only its own already-local rows is safe here (and far better UX than
    // dropping the table and forcing a full re-replay on next launch). A future
    // gnarly change may instead DROP the affected tables and let replay re-seed.
    if (oldV < 2) {
      await _createFts(db);
      // Seed the new FTS index from rows already persisted under v1.
      await db.execute(
        'INSERT INTO messages_fts(rowid, body) '
        'SELECT rowid, body FROM messages WHERE deleted = 0',
      );
    }
    if (oldV < 3) {
      // Editable messages: a per-row "has been edited" flag. Schema-only ALTER
      // with a default, so existing rows read as un-edited. Plus a side table for
      // edits that arrive before their target row (mirrors `tombstones`).
      await db.execute(
        'ALTER TABLE messages ADD COLUMN edited INTEGER NOT NULL DEFAULT 0',
      );
      await _createPendingEdits(db);
    }
    if (oldV < 4) {
      // Reply/quote metadata, JSON-encoded ReplyRef. Schema-only ALTER with a
      // null default, so existing rows read as non-replies.
      await db.execute('ALTER TABLE messages ADD COLUMN reply_to TEXT');
    }
    if (oldV < 5) {
      // Per-room composer drafts. A new, empty table: nothing to backfill.
      await _createDrafts(db);
    }
    if (oldV < 6) {
      // Channel pictures: the JSON-encoded channel_update content, and the raw
      // plaintext of a kind this build can't render. Schema-only ALTERs, null
      // default, so existing rows read as neither.
      // Guarded: a downgrade only rewinds user_version and leaves the columns
      // behind, and SQLite has no ADD COLUMN IF NOT EXISTS.
      final have = (await db.rawQuery(
        'PRAGMA table_info(messages)',
      )).map((c) => c['name']).toSet();
      for (final col in const ['channel_update', 'raw_body']) {
        if (!have.contains(col)) {
          await db.execute('ALTER TABLE messages ADD COLUMN $col TEXT');
        }
      }
    }
    if (oldV < 7) {
      // Delete for me. A new, empty table: nothing to backfill.
      await _createDeletedForMe(db);
    }
    if (oldV < 8) {
      // Stop updates to unsent rows failing; see [_createFtsRemovalTriggers].
      // IF EXISTS for the same downgrade reason as above. The read receipts the
      // failures lost arrive again on the next reconnect.
      await db.execute('DROP TRIGGER IF EXISTS messages_ad');
      await db.execute('DROP TRIGGER IF EXISTS messages_au');
      await _createFtsRemovalTriggers(db);
      // The old trigger's redundant removals sometimes succeeded instead, which
      // left stray entries in the index. Refill it from live rows only: FTS5's
      // own 'rebuild' would put unsent bodies back. Only the index changes.
      await db.execute(
        "INSERT INTO messages_fts(messages_fts) VALUES('delete-all')",
      );
      await db.execute(
        'INSERT INTO messages_fts(rowid, body) '
        'SELECT rowid, body FROM messages WHERE deleted = 0',
      );
    }
    if (oldV < 9) {
      // Photos sent together: the JSON-encoded descriptors. Null default, so
      // existing rows read as not a group. Guarded like v6.
      final have = (await db.rawQuery(
        'PRAGMA table_info(messages)',
      )).map((c) => c['name']).toSet();
      if (!have.contains('album')) {
        await db.execute('ALTER TABLE messages ADD COLUMN album TEXT');
      }
      await _createMediaUploads(db);
    }
    if (oldV < 10) await _createPendingReads(db);
    if (oldV < 11) {
      await _createAppliedChanges(db);
      // One edit waiting per person now, not one per message. Any it held come
      // again with everything else, see below.
      await db.execute('DROP TABLE IF EXISTS pending_edits');
      await _createPendingEdits(db);
      // Older builds moved the mark past messages they had missed. Forget it,
      // so the next connection fetches everything once and fills those gaps.
      await db.delete('room_sync');
    }
  }

  /// The newest edit, and the newest reaction per person and photo, applied to
  /// each message: [change_id] is the server id it came in. Catching up can
  /// bring an older one again, which must not undo it, even for a moment.
  ///
  /// `IF NOT EXISTS` for the same downgrade reason as [_createDrafts].
  static Future<void> _createAppliedChanges(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS applied_changes (
        target_id TEXT NOT NULL,
        slot      TEXT NOT NULL,
        change_id TEXT NOT NULL,
        PRIMARY KEY (target_id, slot)
      )
    ''');
  }

  /// Reads the server hasn't confirmed yet ([ReadReportNotifier]).
  ///
  /// `IF NOT EXISTS` for the same downgrade reason as [_createDrafts].
  static Future<void> _createPendingReads(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_reads (
        room_id TEXT PRIMARY KEY,
        up_to   TEXT NOT NULL
      )
    ''');
  }

  /// Photos still uploading ([MediaUpload]). [body] is the message they will
  /// become, captions included, so it belongs under SQLCipher and not in the
  /// outbox.
  ///
  /// `IF NOT EXISTS` for the same downgrade reason as [_createDrafts].
  static Future<void> _createMediaUploads(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS media_uploads (
        client_msg_id TEXT PRIMARY KEY,
        room_id       TEXT NOT NULL,
        created_at    INTEGER NOT NULL,
        body          TEXT NOT NULL,
        failed        INTEGER NOT NULL DEFAULT 0
      )
    ''');
  }

  /// Server ids deleted on this device only ([deleteForMe]). A side table
  /// because the `messages` row itself is removed, mirroring [tombstones].
  /// [upsert] and [applyEdit] refuse these ids; read paths ([messagesFor],
  /// [search]) also leave them out as a backstop.
  ///
  /// `IF NOT EXISTS` for the same downgrade reason as [_createDrafts].
  static Future<void> _createDeletedForMe(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS deleted_for_me (
        target_id TEXT PRIMARY KEY
      )
    ''');
  }

  /// One unsent composer draft per room (text + JSON-encoded [ReplyRef]). Kept
  /// here rather than in SharedPreferences because draft text is message
  /// plaintext and belongs under SQLCipher with the rest of the history.
  ///
  /// `IF NOT EXISTS` because a downgrade (installing an older v4 build over
  /// this one) only rewinds `user_version` and leaves the table behind; the
  /// next 4 -> 5 upgrade MUST NOT fail on it and brick the store.
  static Future<void> _createDrafts(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS drafts (
        room_id  TEXT PRIMARY KEY,
        body     TEXT NOT NULL,
        reply_to TEXT
      )
    ''');
  }

  /// Edits that arrived before their target row, applied when the target lands
  /// (see [SqliteMessageDb._applyPendingEdit]). Survives restarts so an out-of-
  /// order edit still re-applies after a replay reorder. One per person who sent
  /// one: a forged edit mustn't push out the author's.
  static Future<void> _createPendingEdits(Database db) async {
    await db.execute('''
      CREATE TABLE pending_edits (
        target_id    TEXT NOT NULL,
        requested_by TEXT NOT NULL,
        body         TEXT NOT NULL,
        link_preview TEXT,
        PRIMARY KEY (target_id, requested_by)
      )
    ''');
  }

  /// The FTS5 search index over message [body], kept in lockstep with the
  /// `messages` content table via triggers. `unicode61 remove_diacritics 2`
  /// gives case- and accent-insensitive word/prefix matching; soft-deleted rows
  /// (`deleted = 1`) are dropped from the index by the UPDATE trigger.
  static Future<void> _createFts(Database db) async {
    await db.execute('''
      CREATE VIRTUAL TABLE messages_fts USING fts5(
        body,
        content='messages',
        content_rowid='rowid',
        tokenize='unicode61 remove_diacritics 2'
      )
    ''');
    await db.execute('''
      CREATE TRIGGER messages_ai AFTER INSERT ON messages BEGIN
        INSERT INTO messages_fts(rowid, body) VALUES (new.rowid, new.body);
      END
    ''');
    await _createFtsRemovalTriggers(db);
  }

  /// Keep the index in step on delete and update. An unsent row (`deleted = 1`)
  /// is already out of the index, and asking FTS5 to remove a row it doesn't
  /// hold fails the whole statement with "database disk image is malformed". So
  /// only a live row is removed. Unguarded, any later update to an unsent row
  /// failed, and reconnects hit that every time: they re-send read receipts for
  /// my own sent messages, unsent ones included, which lost the whole batch.
  static Future<void> _createFtsRemovalTriggers(Database db) async {
    await db.execute('''
      CREATE TRIGGER messages_ad AFTER DELETE ON messages BEGIN
        INSERT INTO messages_fts(messages_fts, rowid, body)
          SELECT 'delete', old.rowid, old.body WHERE old.deleted = 0;
      END
    ''');
    await db.execute('''
      CREATE TRIGGER messages_au AFTER UPDATE ON messages BEGIN
        INSERT INTO messages_fts(messages_fts, rowid, body)
          SELECT 'delete', old.rowid, old.body WHERE old.deleted = 0;
        INSERT INTO messages_fts(rowid, body)
          SELECT new.rowid, new.body WHERE new.deleted = 0;
      END
    ''');
  }

  Future<void> upsert(Msg msg, {required String roomId});
  Future<List<Msg>> messagesFor(String roomId);

  /// Swap an optimistic row (keyed by [clientMsgId]) for its authoritative
  /// server row, keeping [clientMsgId] on the reconciled row. Mirrors
  /// [MessageStore.reconcile]: idempotent, and drops the optimistic row if the
  /// server id was already validly tombstoned.
  Future<void> reconcile(String clientMsgId, Msg server);

  /// Apply an unsend onto [targetId]. Only the author may unsend: a delete whose
  /// [requestedBy] doesn't match a present target's author is dropped (spoofed).
  /// Records a tombstone so a later out-of-order [upsert] stays suppressed.
  Future<void> applyDelete(String targetId, {required String requestedBy});

  /// Delete [targetId] from this device only. Mirrors
  /// [MessageStore.deleteForMe]: any author, no frame. The row (and with it
  /// the plaintext and its search entry) is removed, not just hidden; only the
  /// id is kept, so a replayed [upsert] or a later [applyEdit] can't write it
  /// back. Idempotent.
  Future<void> deleteForMe(String targetId);

  /// Every id passed to [deleteForMe], across rooms (ids are globally unique),
  /// for seeding [MessageStore.seedDeletedForMe] on hydrate.
  Future<Set<String>> deletedForMeIds();

  /// Every unsent id and who unsent it, across rooms, for seeding
  /// [MessageStore.seedUnsent] on hydrate.
  Future<Map<String, String>> unsentBy();

  /// The newest change applied to each [ChangeSlot], across rooms, for seeding
  /// [MessageStore.seedChanges] on hydrate. Leaves out edits still waiting for
  /// their message: the store has to take those when they come again.
  Future<Map<ChangeSlot, String>> appliedChanges();

  /// Rooms with any local data (messages, a sync anchor, a draft, an upload). The
  /// reconnect sweep compares this with the server's room list to find
  /// channels deleted while this phone was offline.
  Future<Set<String>> roomIds();

  /// Wipe every local trace of [roomId] (a deleted channel), in one
  /// transaction: its messages (the FTS delete trigger drops their search
  /// entries), sync anchor, draft, and the per-message side tables
  /// (tombstones, pending edits, Delete for Me ids) for its message ids.
  /// Returns the room's attachment descriptors so the caller can evict their
  /// decrypted cache files. Idempotent.
  Future<List<AttachmentDescriptor>> purgeRoom(String roomId);

  /// Set [username] → [emoji] on [targetId], or remove it when [emoji] is empty.
  /// No-op if the target isn't stored, or if a change newer than [changeId] (the
  /// server id this one came in) was applied before.
  Future<void> applyReaction(
    String targetId,
    String username,
    String emoji, {
    int photo = 0,
    String? changeId,
  });

  /// Apply an edit onto [targetId]: replace its body with [text] and its link
  /// preview with [preview] (null clears it), and flag it edited. Only the author
  /// may edit: an edit whose [requestedBy] doesn't match a stored target's author
  /// is dropped (spoofed). Kept for later if the target isn't stored yet. No-op
  /// if a change newer than [changeId] was applied before.
  Future<void> applyEdit(
    String targetId, {
    required String requestedBy,
    required String text,
    LinkPreview? preview,
    String? changeId,
  });

  /// Mark the given ids' send status as read (double-heart).
  Future<void> markRead(List<String> ids);

  /// Room id → the newest message id read there, for every read the server
  /// hasn't confirmed.
  Future<Map<String, String>> pendingReads();

  /// Save that [roomId] is read up to [upTo] until [removePendingRead]. Never
  /// moves a saved read back.
  Future<void> savePendingRead(String roomId, String upTo);

  /// The server knows [roomId] is read up to [upTo]. A newer saved read stays.
  Future<void> removePendingRead(String roomId, String upTo);

  /// Where catching up on [roomId] starts (delta-sync anchor): everything the
  /// server sent up to this id is saved here. Null before the first catch-up.
  Future<String?> highWaterMark(String roomId);

  /// Everything in [roomId] up to [id] is saved. Never moves the mark back.
  ///
  /// Only for a message the server replayed, once every one before it is saved.
  /// Saving a live message says nothing about the ones missed before it: moving
  /// the mark for those is how messages sent while this phone was offline used
  /// to be lost.
  Future<void> advanceHighWaterMark(String roomId, String id);

  /// Full-text search over message bodies, in [order]. Scoped to [roomId] when
  /// given (in-channel), otherwise across all rooms (global), and to messages
  /// sent by [from] when given. At most [limit] hits, taken after the filters
  /// and the ordering, so [SearchOrder.newest] keeps the newest matches and a
  /// sender filter never comes back short. Empty/whitespace queries return
  /// nothing.
  Future<List<SearchHit>> search(
    String query, {
    String? roomId,
    String? from,
    int limit = 50,
    SearchOrder order = SearchOrder.relevance,
  });

  /// The saved composer draft for [roomId], or null if there is none.
  Future<ComposerDraft?> draftFor(String roomId);

  /// Persist [draft] as [roomId]'s composer draft, replacing any previous one.
  /// An empty draft ([ComposerDraft.isEmpty]) deletes the stored one, so a sent
  /// or cleared composer leaves nothing behind.
  Future<void> saveDraft(String roomId, ComposerDraft draft);

  /// Photos still on their way out, oldest first.
  Future<List<MediaUpload>> uploads();

  Future<void> addUpload(MediaUpload upload);

  /// Save [upload]'s progress. False, and nothing written, when its row is gone:
  /// it was cancelled, or the account or channel was wiped.
  Future<bool> updateUpload(MediaUpload upload);

  /// Returns `true` iff a row was deleted.
  Future<bool> removeUpload(String clientMsgId);

  /// Wipe all local state (used on sign-out).
  Future<void> clear();
}

class SqliteMessageDb implements MessageDb {
  SqliteMessageDb(this._db);
  final Database _db;

  @override
  Future<void> upsert(Msg msg, {required String roomId}) async {
    // A validly-tombstoned id never re-enters the projection.
    final tomb = await _db.query(
      'tombstones',
      where: 'target_id = ?',
      whereArgs: [msg.id],
      limit: 1,
    );
    if (tomb.isNotEmpty && tomb.first['requested_by'] == msg.from) return;
    // Nor does one I deleted for me (its plaintext must not land again).
    if (await _isDeletedForMe(msg.id)) return;
    await _db.insert(
      'messages',
      _toRow(msg, roomId),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    // A hidden row (a kind an older build couldn't read) that this build now
    // understands replaces its placeholder; the insert above ignored the clash.
    if (msg.unsupportedBody == null) {
      await _db.update(
        'messages',
        _toRow(msg, roomId),
        where: 'id = ? AND raw_body IS NOT NULL',
        whereArgs: [msg.id],
      );
    }
    // An edit for this id may have arrived before the row did; apply it now.
    await _applyPendingEdit(msg.id, msg.from);
  }

  @override
  Future<List<Msg>> messagesFor(String roomId) async {
    final rows = await _db.query(
      'messages',
      where:
          'room_id = ? AND deleted = 0 '
          'AND id NOT IN (SELECT target_id FROM deleted_for_me)',
      whereArgs: [roomId],
      orderBy: 'id ASC',
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  @override
  Future<void> reconcile(String clientMsgId, Msg server) async {
    // The server has it, so nothing of it is still to upload.
    await removeUpload(clientMsgId);
    final tomb = await _db.query(
      'tombstones',
      where: 'target_id = ?',
      whereArgs: [server.id],
      limit: 1,
    );
    if (tomb.isNotEmpty && tomb.first['requested_by'] == server.from) {
      // The authoritative id was already unsent; drop the optimistic echo.
      await _db.delete('messages', where: 'id = ?', whereArgs: [clientMsgId]);
      return;
    }
    final existing = await _db.query(
      'messages',
      where: 'id = ?',
      whereArgs: [server.id],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      // A replay brought it before this echo was applied (or this is a
      // duplicate echo): drop the optimistic row. Moving it onto the same id
      // would break the primary key.
      await _db.delete('messages', where: 'id = ?', whereArgs: [clientMsgId]);
      return;
    }
    final n = await _db.update(
      'messages',
      {..._toRow(server, server.to), 'client_msg_id': clientMsgId},
      where: 'id = ?',
      whereArgs: [clientMsgId],
    );
    if (n == 0) {
      // No optimistic row to swap and no server row yet: plain idempotent insert.
      // (upsert applies any pending edit for the now-present id.)
      await upsert(
        server.copyWith(clientMsgId: clientMsgId),
        roomId: server.to,
      );
      return;
    }
    // The optimistic row is now under its authoritative server id: an edit that
    // raced ahead of this reconcile applies now.
    await _applyPendingEdit(server.id, server.from);
  }

  @override
  Future<void> applyDelete(
    String targetId, {
    required String requestedBy,
  }) async {
    final row = await _db.query(
      'messages',
      where: 'id = ?',
      whereArgs: [targetId],
      limit: 1,
    );
    if (row.isNotEmpty && row.first['from_user'] != requestedBy) {
      return; // spoofed delete: only the author may unsend
    }
    await _db.insert('tombstones', {
      'target_id': targetId,
      'requested_by': requestedBy,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await _db.update(
      'messages',
      {'deleted': 1, 'deleted_by': requestedBy},
      where: 'id = ?',
      whereArgs: [targetId],
    );
  }

  @override
  Future<void> deleteForMe(String targetId) async {
    await _db.insert('deleted_for_me', {
      'target_id': targetId,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    // The DELETE trigger drops it from the FTS index too.
    await _db.delete('messages', where: 'id = ?', whereArgs: [targetId]);
    await _db.delete(
      'pending_edits',
      where: 'target_id = ?',
      whereArgs: [targetId],
    );
  }

  @override
  Future<Set<String>> deletedForMeIds() async {
    final rows = await _db.query('deleted_for_me', columns: ['target_id']);
    return {for (final r in rows) r['target_id'] as String};
  }

  @override
  Future<Map<String, String>> unsentBy() async => {
    for (final r in await _db.query('tombstones'))
      r['target_id'] as String: r['requested_by'] as String,
  };

  @override
  Future<Map<ChangeSlot, String>> appliedChanges() async => {
    for (final r in await _db.rawQuery(
      'SELECT * FROM applied_changes a WHERE NOT EXISTS ('
      'SELECT 1 FROM pending_edits p WHERE p.target_id = a.target_id '
      "AND a.slot = 'edit:' || p.requested_by)",
    ))
      (target: r['target_id'] as String, slot: r['slot'] as String):
          r['change_id'] as String,
  };

  /// Whether [changeId], or a newer change, was already applied to [change].
  Future<bool> _alreadyApplied(ChangeSlot change, String? changeId) async =>
      changeId != null &&
      (await _db.query(
        'applied_changes',
        where: 'target_id = ? AND slot = ? AND change_id >= ?',
        whereArgs: [change.target, change.slot, changeId],
        limit: 1,
      )).isNotEmpty;

  /// Call it once the change is saved: one noted but not saved would be refused
  /// when it comes again.
  Future<void> _noteApplied(ChangeSlot change, String? changeId) async {
    if (changeId == null) return;
    await _db.insert('applied_changes', {
      'target_id': change.target,
      'slot': change.slot,
      'change_id': changeId,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<Set<String>> roomIds() async {
    final rows = await _db.rawQuery(
      'SELECT room_id FROM messages UNION SELECT room_id FROM room_sync '
      'UNION SELECT room_id FROM drafts '
      'UNION SELECT room_id FROM media_uploads',
    );
    return {for (final r in rows) r['room_id'] as String};
  }

  @override
  Future<List<AttachmentDescriptor>> purgeRoom(String roomId) async {
    final attached = await _db.query(
      'messages',
      columns: ['attachment', 'album', 'channel_update'],
      where:
          'room_id = ? AND '
          '(attachment IS NOT NULL OR channel_update IS NOT NULL)',
      whereArgs: [roomId],
    );
    // Media sent in the room, and channel photos set on it: both may have a
    // decrypted copy cached on disk.
    final descriptors = [
      for (final r in attached) ...[
        // A group's first photo is also its `attachment`.
        if (r['album'] case final String a)
          ..._decodeAlbum(a)
        else if (r['attachment'] case final String a)
          AttachmentDescriptor.fromJson(jsonDecode(a) as Map<String, Object?>),
        if (_decodeChannelUpdate(r['channel_update'])?.picture
            case PhotoPicture(:final descriptor))
          descriptor,
      ],
      for (final u in await uploads())
        if (u.roomId == roomId) ...u.items,
    ];
    await _db.transaction((txn) async {
      // An unsent row (deleted = 1) already left the FTS index through the
      // UPDATE trigger, but the DELETE trigger below issues an FTS 'delete'
      // for every row, and an external-content 'delete' of an entry that
      // isn't there corrupts the index ("database disk image is malformed").
      // Put those entries back first so every 'delete' matches one.
      await txn.rawInsert(
        'INSERT INTO messages_fts(rowid, body) '
        'SELECT rowid, body FROM messages WHERE room_id = ? AND deleted = 1',
        [roomId],
      );
      const inRoom = '(SELECT id FROM messages WHERE room_id = ?)';
      for (final table in const [
        'tombstones',
        'pending_edits',
        'deleted_for_me',
        'applied_changes',
      ]) {
        await txn.delete(
          table,
          where: 'target_id IN $inRoom',
          whereArgs: [roomId],
        );
      }
      await txn.delete('messages', where: 'room_id = ?', whereArgs: [roomId]);
      await txn.delete('room_sync', where: 'room_id = ?', whereArgs: [roomId]);
      await txn.delete('drafts', where: 'room_id = ?', whereArgs: [roomId]);
      await txn.delete(
        'pending_reads',
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
      await txn.delete(
        'media_uploads',
        where: 'room_id = ?',
        whereArgs: [roomId],
      );
    });
    return descriptors;
  }

  Future<bool> _isDeletedForMe(String id) async => (await _db.query(
    'deleted_for_me',
    where: 'target_id = ?',
    whereArgs: [id],
    limit: 1,
  )).isNotEmpty;

  @override
  Future<void> applyReaction(
    String targetId,
    String username,
    String emoji, {
    int photo = 0,
    String? changeId,
  }) async {
    final key = Msg.reactionKey(username, photo);
    final change = reactionSlot(targetId, key);
    if (await _alreadyApplied(change, changeId)) return;
    final row = await _db.query(
      'messages',
      where: 'id = ?',
      whereArgs: [targetId],
      limit: 1,
    );
    if (row.isEmpty) return;
    final reactions =
        (jsonDecode(row.first['reactions'] as String) as Map<String, Object?>)
            .map((k, v) => MapEntry(k, v as String));
    if (emoji.isEmpty) {
      reactions.remove(key);
    } else {
      reactions[key] = emoji;
    }
    await _db.update(
      'messages',
      {'reactions': jsonEncode(reactions)},
      where: 'id = ?',
      whereArgs: [targetId],
    );
    await _noteApplied(change, changeId);
  }

  @override
  Future<void> applyEdit(
    String targetId, {
    required String requestedBy,
    required String text,
    LinkPreview? preview,
    String? changeId,
  }) async {
    // Deleted for me: the row is gone on purpose, so don't stash the new text
    // as a pending edit either.
    if (await _isDeletedForMe(targetId)) return;
    final change = editSlot(targetId, requestedBy);
    if (await _alreadyApplied(change, changeId)) return;
    final row = await _db.query(
      'messages',
      where: 'id = ?',
      whereArgs: [targetId],
      limit: 1,
    );
    final previewJson = preview == null ? null : jsonEncode(preview.toJson());
    if (row.isNotEmpty) {
      if (row.first['from_user'] != requestedBy) {
        return; // spoofed edit: only the author may edit
      }
      if ((row.first['deleted'] as int? ?? 0) == 1) {
        return; // already unsent — don't mutate a tombstoned row's body
      }
      await _writeEdit(targetId, text, previewJson);
      await _db.delete(
        'pending_edits',
        where: 'target_id = ?',
        whereArgs: [targetId],
      );
      await _noteApplied(change, changeId);
      return;
    }
    // Target not stored yet (the edit raced ahead of its target's upsert, or the
    // target hasn't replayed): stash it so [upsert]/[reconcile] applies it when
    // the row lands. Latest edit wins; authorship is validated at apply time
    // against the target's real author. Mirrors the tombstones table.
    await _db.insert('pending_edits', {
      'target_id': targetId,
      'requested_by': requestedBy,
      'body': text,
      'link_preview': previewJson,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await _noteApplied(change, changeId);
  }

  /// Apply the edit its author ([fromUser]) made to [id] before the row landed,
  /// if any, and forget every edit waiting for it.
  Future<void> _applyPendingEdit(String id, String fromUser) async {
    final pend = await _db.query(
      'pending_edits',
      where: 'target_id = ? AND requested_by = ?',
      whereArgs: [id, fromUser],
      limit: 1,
    );
    if (pend.isNotEmpty) {
      await _writeEdit(
        id,
        pend.first['body'] as String,
        pend.first['link_preview'] as String?,
      );
    }
    await _db.delete('pending_edits', where: 'target_id = ?', whereArgs: [id]);
  }

  Future<void> _writeEdit(
    String targetId,
    String body,
    String? linkPreviewJson,
  ) async {
    await _db.update(
      'messages',
      {'body': body, 'link_preview': linkPreviewJson, 'edited': 1},
      where: 'id = ?',
      whereArgs: [targetId],
    );
  }

  @override
  Future<void> markRead(List<String> ids) async {
    if (ids.isEmpty) return;
    final placeholders = List.filled(ids.length, '?').join(',');
    await _db.rawUpdate(
      'UPDATE messages SET send_status = ${SendStatus.read.index} '
      'WHERE id IN ($placeholders)',
      ids,
    );
  }

  @override
  Future<Map<String, String>> pendingReads() async => {
    for (final r in await _db.query('pending_reads'))
      r['room_id'] as String: r['up_to'] as String,
  };

  @override
  Future<void> savePendingRead(String roomId, String upTo) => _db.rawInsert(
    'INSERT INTO pending_reads(room_id, up_to) VALUES(?, ?) '
    'ON CONFLICT(room_id) DO UPDATE SET up_to = excluded.up_to '
    'WHERE excluded.up_to > pending_reads.up_to',
    [roomId, upTo],
  );

  @override
  Future<void> removePendingRead(String roomId, String upTo) => _db.delete(
    'pending_reads',
    where: 'room_id = ? AND up_to <= ?',
    whereArgs: [roomId, upTo],
  );

  @override
  Future<String?> highWaterMark(String roomId) async {
    final rows = await _db.query(
      'room_sync',
      columns: ['hwm'],
      where: 'room_id = ?',
      whereArgs: [roomId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['hwm'] as String;
  }

  @override
  Future<List<SearchHit>> search(
    String query, {
    String? roomId,
    String? from,
    int limit = 50,
    SearchOrder order = SearchOrder.relevance,
  }) async {
    final match = _toPrefixMatch(query);
    if (match.isEmpty) return const [];
    final where = StringBuffer(
      'messages_fts MATCH ? AND m.deleted = 0 '
      'AND m.id NOT IN (SELECT target_id FROM deleted_for_me)',
    );
    final args = <Object?>[match];
    if (roomId != null) {
      where.write(' AND m.room_id = ?');
      args.add(roomId);
    }
    // In the WHERE, ahead of the LIMIT: filtering the capped list afterwards
    // would hide older matches from the sender behind newer ones from the
    // other person.
    if (from != null) {
      where.write(' AND m.from_user = ?');
      args.add(from);
    }
    args.add(limit);
    // bm25() is negative (most-relevant most-negative). Blend a gentle recency
    // nudge (ts is epoch-ms ≈ 1.7e12, so ts/1e15 ≈ 0.0017) that only breaks
    // near-ties toward newer messages without overpowering relevance. Order
    // ascending so the most-negative (best) score comes first. The id breaks
    // a same-millisecond tie the same way every time.
    final orderBy = switch (order) {
      SearchOrder.relevance => 'score ASC',
      SearchOrder.newest => 'm.ts DESC, m.id DESC',
    };
    final rows = await _db.rawQuery('''
      SELECT m.id, m.room_id, m.from_user, m.ts, m.body,
             snippet(messages_fts, 0, '<b>', '</b>', '…', 12) AS snip,
             bm25(messages_fts) - (m.ts / 1.0e15) AS score
      FROM messages_fts
      JOIN messages m ON m.rowid = messages_fts.rowid
      WHERE $where
      ORDER BY $orderBy
      LIMIT ?
    ''', args);
    return rows
        .map(
          (r) => SearchHit(
            messageId: r['id'] as String,
            roomId: r['room_id'] as String,
            from: r['from_user'] as String,
            ts: DateTime.fromMillisecondsSinceEpoch(
              r['ts'] as int,
              isUtc: true,
            ),
            snippetHtml: r['snip'] as String,
            body: r['body'] as String,
          ),
        )
        .toList(growable: false);
  }

  /// Turn user text into a safe FTS5 prefix query: lowercase, split on
  /// whitespace, strip everything but letters/digits (so FTS operators like
  /// `"`, `*`, `-`, `:` can't break the MATCH), and append `*` to each token for
  /// as-you-type prefix matching.
  static String _toPrefixMatch(String query) {
    final tokens = query
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .map((t) => t.replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), ''))
        .where((t) => t.isNotEmpty)
        .map((t) => '"$t"*');
    return tokens.join(' ');
  }

  @override
  Future<ComposerDraft?> draftFor(String roomId) async {
    final rows = await _db.query(
      'drafts',
      where: 'room_id = ?',
      whereArgs: [roomId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    var replyTo = _decodeReply(r['reply_to']);
    // The quoted message may have been unsent since the draft was saved; don't
    // bring its text back (or quote it in the next send). Same authorship rule
    // as the timeline: only a tombstone requested by the author counts. A reply
    // to my own not-yet-echoed send quotes its clientMsgId, while tombstones
    // are keyed by server id, so also match through the row's client_msg_id.
    if (replyTo != null) {
      final tomb = await _db.rawQuery(
        'SELECT 1 FROM tombstones WHERE requested_by = ? AND ('
        'target_id = ? OR target_id IN '
        '(SELECT id FROM messages WHERE client_msg_id = ?)) LIMIT 1',
        [replyTo.author, replyTo.id, replyTo.id],
      );
      if (tomb.isNotEmpty) replyTo = null;
    }
    // Nor quote one I deleted for me (only confirmed rows can be, so the
    // server id is the one to match).
    if (replyTo != null && await _isDeletedForMe(replyTo.id)) replyTo = null;
    final draft = ComposerDraft(text: r['body'] as String, replyTo: replyTo);
    return draft.isEmpty ? null : draft;
  }

  @override
  Future<void> saveDraft(String roomId, ComposerDraft draft) async {
    if (draft.isEmpty) {
      await _db.delete('drafts', where: 'room_id = ?', whereArgs: [roomId]);
      return;
    }
    await _db.insert('drafts', {
      'room_id': roomId,
      'body': draft.text,
      'reply_to': _encodeReply(draft.replyTo),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<void> clear() async {
    await _db.delete('messages');
    // Authoritatively empty the FTS index too — don't rely solely on the
    // per-row DELETE triggers — so no decrypted plaintext lingers in the FTS
    // shadow tables for the next account on this device.
    await _db.execute(
      "INSERT INTO messages_fts(messages_fts) VALUES('delete-all')",
    );
    await _db.delete('room_sync');
    await _db.delete('tombstones');
    await _db.delete('pending_edits');
    await _db.delete('drafts');
    await _db.delete('deleted_for_me');
    await _db.delete('media_uploads');
    await _db.delete('pending_reads');
    await _db.delete('applied_changes');
  }

  @override
  Future<List<MediaUpload>> uploads() async {
    final rows = await _db.query('media_uploads', orderBy: 'created_at, rowid');
    return [for (final r in rows) ?_uploadOf(r)];
  }

  static MediaUpload? _uploadOf(Map<String, Object?> r) =>
      MediaUpload.fromContent(
        MessageContent.decode(r['body'] as String),
        clientMsgId: r['client_msg_id'] as String,
        roomId: r['room_id'] as String,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          r['created_at'] as int,
          isUtc: true,
        ),
        failed: r['failed'] == 1,
      );

  @override
  Future<void> addUpload(MediaUpload upload) => _db.insert('media_uploads', {
    'client_msg_id': upload.clientMsgId,
    'room_id': upload.roomId,
    'created_at': upload.createdAt.millisecondsSinceEpoch,
    'body': upload.content.encode(),
    'failed': upload.failed ? 1 : 0,
  });

  @override
  Future<bool> updateUpload(MediaUpload upload) async =>
      await _db.update(
        'media_uploads',
        {'body': upload.content.encode(), 'failed': upload.failed ? 1 : 0},
        where: 'client_msg_id = ?',
        whereArgs: [upload.clientMsgId],
      ) >
      0;

  @override
  Future<bool> removeUpload(String clientMsgId) async =>
      await _db.delete(
        'media_uploads',
        where: 'client_msg_id = ?',
        whereArgs: [clientMsgId],
      ) >
      0;

  @override
  Future<void> advanceHighWaterMark(String roomId, String id) async {
    await _db.rawInsert(
      'INSERT INTO room_sync(room_id, hwm) VALUES(?, ?) '
      'ON CONFLICT(room_id) DO UPDATE SET hwm = excluded.hwm '
      'WHERE excluded.hwm > room_sync.hwm',
      [roomId, id],
    );
  }

  Map<String, Object?> _toRow(Msg m, String roomId) => {
    'id': m.id,
    'room_id': roomId,
    'from_user': m.from,
    'body': m.body,
    'ts': m.ts.toUtc().millisecondsSinceEpoch,
    'send_status': m.sendStatus.index,
    'client_msg_id': m.clientMsgId,
    'attachment': m.attachment == null
        ? null
        : jsonEncode(m.attachment!.toJson()),
    'album': m.album.isEmpty
        ? null
        : jsonEncode([for (final d in m.album) d.toJson()]),
    'link_preview': m.linkPreview == null
        ? null
        : jsonEncode(m.linkPreview!.toJson()),
    'call_outcome': m.callOutcome,
    'reactions': jsonEncode(m.reactions),
    'deleted': 0,
    'edited': m.edited ? 1 : 0,
    'reply_to': _encodeReply(m.replyTo),
    'channel_update': m.channelUpdate?.encode(),
    'raw_body': m.unsupportedBody,
  };

  static List<AttachmentDescriptor> _decodeAlbum(Object? column) => [
    if (column != null)
      for (final d in jsonDecode(column as String) as List)
        AttachmentDescriptor.fromJson(d as Map<String, Object?>),
  ];

  /// JSON column codec for a [ReplyRef] (message rows and drafts share it).
  static String? _encodeReply(ReplyRef? r) =>
      r == null ? null : jsonEncode(r.toJson());

  static ReplyRef? _decodeReply(Object? column) => column == null
      ? null
      : ReplyRef.fromJson(jsonDecode(column as String) as Map<String, Object?>);

  Msg _fromRow(Map<String, Object?> r) => Msg(
    id: r['id'] as String,
    from: r['from_user'] as String,
    to: r['room_id'] as String,
    body: r['body'] as String,
    ts: DateTime.fromMillisecondsSinceEpoch(r['ts'] as int, isUtc: true),
    replayed: true,
    clientMsgId: r['client_msg_id'] as String?,
    sendStatus: SendStatus.values[r['send_status'] as int],
    attachment: r['attachment'] == null
        ? null
        : AttachmentDescriptor.fromJson(
            jsonDecode(r['attachment'] as String) as Map<String, Object?>,
          ),
    album: _decodeAlbum(r['album']),
    linkPreview: r['link_preview'] == null
        ? null
        : LinkPreview.fromJson(
            jsonDecode(r['link_preview'] as String) as Map<String, Object?>,
          ),
    callOutcome: r['call_outcome'] as String?,
    reactions: (jsonDecode(r['reactions'] as String) as Map<String, Object?>)
        .map((k, v) => MapEntry(k, v as String)),
    edited: (r['edited'] as int? ?? 0) == 1,
    replyTo: _decodeReply(r['reply_to']),
    channelUpdate: _decodeChannelUpdate(r['channel_update']),
    unsupportedBody: r['raw_body'] as String?,
  );

  static ChannelUpdateContent? _decodeChannelUpdate(Object? column) {
    if (column == null) return null;
    final c = MessageContent.decode(column as String);
    return c is ChannelUpdateContent ? c : null;
  }
}

/// Opened lazily on first read; overridable in tests with [MessageDb.test].
final messageDbProvider = FutureProvider<MessageDb>((ref) => MessageDb.open());
