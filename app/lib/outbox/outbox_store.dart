import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../wire/frames.dart';

/// One row in the persistent outbound queue. `bodies` is the v0.3 per-recipient
/// fan-out map (recipient `x25519_pub_b64` → base64 ciphertext envelope from
/// [encryptOutgoing]), including the sender's own self-copy. Plaintext is never
/// persisted — only ciphertext addressed to each member's key.
class OutboxRow {
  OutboxRow({
    required this.clientMsgId,
    required this.roomId,
    required this.bodies,
    required this.createdAt,
    required this.attempts,
    required this.lastError,
    this.notify,
    this.unsends,
  });

  final String clientMsgId;
  final String roomId;
  final Map<String, String> bodies;
  final DateTime createdAt;
  final int attempts;
  final String? lastError;

  /// See [SendFrame.notify] and [SendFrame.unsends]. Null [notify] means the
  /// send was queued by a build that didn't label them.
  final SendNotify? notify;
  final String? unsends;

  SendFrame toFrame() => SendFrame(
    roomId: roomId,
    bodies: bodies,
    clientMsgId: clientMsgId,
    notify: notify,
    unsends: unsends,
  );

  /// Marks a [lastError] that is the server's refusal, not a lost connection.
  static const refusedPrefix = 'refused:';

  /// Whether the server will refuse this whenever it is sent.
  bool get tooLarge =>
      bodies.values.any((body) => body.length > SendFrame.maxBodyBytes);

  /// Whether this send needs the user: it was refused, or is bound to be.
  /// Everything else in the outbox goes out on its own.
  bool get refused =>
      tooLarge || (lastError?.startsWith(refusedPrefix) ?? false);
}

/// Abstract outbound queue. The production impl is SQLite-backed; tests are
/// free to wire a pure in-memory implementation to sidestep sqflite_ffi's
/// background-isolate setup, which can interact poorly with the testWidgets
/// binding.
abstract class OutboxStore {
  /// SQLite-backed impl living at `<app-support>/outbox.db`.
  static Future<OutboxStore> open() => SqliteOutboxStore.open();

  /// Test factory: wrap an already-open sqflite [Database] (typically the
  /// ffi in-memory one).
  factory OutboxStore.test(Database db) => SqliteOutboxStore.test(db);

  Future<void> enqueue({
    required String clientMsgId,
    required String roomId,
    required Map<String, String> bodies,
    DateTime? createdAt,
    SendNotify? notify,
    String? unsends,
  });

  Future<List<OutboxRow>> pending();

  Future<OutboxRow?> lookup(String clientMsgId);

  /// Returns `true` iff a row was deleted.
  Future<bool> remove(String clientMsgId);

  Future<void> markAttempt(
    String clientMsgId, {
    String? error,
    bool reset = false,
  });

  /// Delete every queued row (used on sign-out so a new account on this device
  /// never re-sends the previous user's pending messages). Closes this instance
  /// for good: a send still being prepared is dropped. Sign-out invalidates the
  /// provider so the next account gets a new one.
  Future<void> clear();
}

/// The way the app queues a send: takes the whole frame, so its label can't be
/// left behind.
extension EnqueueFrame on OutboxStore {
  Future<void> enqueueFrame(SendFrame frame, {DateTime? createdAt}) => enqueue(
    clientMsgId: frame.clientMsgId,
    roomId: frame.roomId,
    bodies: frame.bodies,
    createdAt: createdAt,
    notify: frame.notify,
    unsends: frame.unsends,
  );
}

class SqliteOutboxStore implements OutboxStore {
  SqliteOutboxStore._(this._db);

  factory SqliteOutboxStore.test(Database db) => SqliteOutboxStore._(db);

  /// Set by [clear]; anything queued after that is dropped.
  bool _closed = false;

  static Future<SqliteOutboxStore> open() async {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    final path = p.join(dir.path, 'outbox.db');
    final db = await openDatabase(
      path,
      version: schemaVersion,
      onCreate: onCreate,
      onUpgrade: onUpgrade,
    );
    return SqliteOutboxStore._(db);
  }

  static const schemaVersion = 2;

  static Future<void> onUpgrade(Database db, int oldV, int newV) async {
    if (oldV < 2) {
      // Guarded: going back to an older build only rewinds user_version and
      // leaves the columns behind, and SQLite has no ADD COLUMN IF NOT EXISTS.
      // Without this the outbox would never open again, and nothing would send.
      final have = (await db.rawQuery(
        'PRAGMA table_info(outbox)',
      )).map((c) => c['name']).toSet();
      for (final col in const ['notify', 'unsends']) {
        if (!have.contains(col)) {
          await db.execute('ALTER TABLE outbox ADD COLUMN $col TEXT');
        }
      }
    }
  }

  static Future<void> onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE outbox (
        client_msg_id TEXT PRIMARY KEY,
        room_id       TEXT NOT NULL,
        bodies_json   TEXT NOT NULL,
        created_at    INTEGER NOT NULL,
        attempts      INTEGER NOT NULL DEFAULT 0,
        last_error    TEXT,
        notify        TEXT,
        unsends       TEXT
      )
    ''');
    await db.execute(
      'CREATE INDEX outbox_created_at_idx ON outbox(created_at)',
    );
  }

  final Database _db;

  @override
  Future<void> enqueue({
    required String clientMsgId,
    required String roomId,
    required Map<String, String> bodies,
    DateTime? createdAt,
    SendNotify? notify,
    String? unsends,
  }) async {
    if (_closed) return;
    final ts = (createdAt ?? DateTime.now().toUtc()).millisecondsSinceEpoch;
    await _db.insert('outbox', {
      'client_msg_id': clientMsgId,
      'room_id': roomId,
      'bodies_json': jsonEncode(bodies),
      'created_at': ts,
      'attempts': 0,
      'last_error': null,
      'notify': notify?.name,
      'unsends': unsends,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  @override
  Future<List<OutboxRow>> pending() async {
    final rows = await _db.query('outbox', orderBy: 'created_at ASC');
    return rows.map(_rowFromMap).toList(growable: false);
  }

  @override
  Future<OutboxRow?> lookup(String clientMsgId) async {
    final rows = await _db.query(
      'outbox',
      where: 'client_msg_id = ?',
      whereArgs: [clientMsgId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _rowFromMap(rows.first);
  }

  @override
  Future<bool> remove(String clientMsgId) async {
    final n = await _db.delete(
      'outbox',
      where: 'client_msg_id = ?',
      whereArgs: [clientMsgId],
    );
    return n > 0;
  }

  @override
  Future<void> markAttempt(
    String clientMsgId, {
    String? error,
    bool reset = false,
  }) async {
    if (reset) {
      await _db.update(
        'outbox',
        {'attempts': 0, 'last_error': null},
        where: 'client_msg_id = ?',
        whereArgs: [clientMsgId],
      );
      return;
    }
    await _db.rawUpdate(
      'UPDATE outbox SET attempts = attempts + 1, last_error = ? '
      'WHERE client_msg_id = ?',
      [error, clientMsgId],
    );
  }

  @override
  Future<void> clear() async {
    _closed = true;
    await _db.delete('outbox');
  }

  OutboxRow _rowFromMap(Map<String, Object?> r) => OutboxRow(
    clientMsgId: r['client_msg_id'] as String,
    roomId: r['room_id'] as String,
    bodies: (jsonDecode(r['bodies_json'] as String) as Map<String, Object?>)
        .map((k, v) => MapEntry(k, v as String)),
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      r['created_at'] as int,
      isUtc: true,
    ),
    attempts: r['attempts'] as int,
    lastError: r['last_error'] as String?,
    notify: SendNotify.values.asNameMap()[r['notify']],
    unsends: r['unsends'] as String?,
  );
}

/// Opened lazily on first read. Riverpod overrides in tests can swap in
/// either [SqliteOutboxStore.test] (with an ffi DB) or a pure in-memory
/// fake that implements [OutboxStore].
final outboxStoreProvider = FutureProvider<OutboxStore>((ref) {
  return OutboxStore.open();
});
