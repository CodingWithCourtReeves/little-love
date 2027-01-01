import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../audio/message_feedback.dart';
import '../conversation/message_content.dart';
import '../conversation/message_db.dart';
import '../conversation/message_store.dart';
import '../conversation/reply_ref.dart';
import '../conversation/room_key_cache.dart';
import '../conversation/send_fanout.dart';
import '../diagnostics/crash_reporting.dart';
import '../identity/current_identity.dart';
import '../identity/providers.dart';
import '../inbox/inbox_state.dart';
import '../inbox/room.dart';
import '../outbox/outbox_drain.dart';
import '../outbox/outbox_store.dart';
import '../wire/live_connection.dart';
import '../wire/message.dart';
import 'attachment_descriptor.dart';
import 'attachment_download.dart';
import 'attachment_upload.dart';
import 'file_crypto.dart';
import 'media_upload.dart';
import 'staged_attachment.dart';
import 'thumbnail.dart';

/// How many picked items are on their way, and how many could not be sent.
typedef SendMediaResult = ({int sent, int unreadable, int tooLarge});

/// Mirrors the server's MAX_ATTACHMENT_BYTES (server/src/ws.rs). 256 MiB keeps
/// the ~2x in-memory decrypt peak clear of iOS jetsam. Less the 16 bytes that
/// encryption adds, since the server counts those.
const maxAttachmentBytes = 256 * 1024 * 1024 - 16;

/// Sends photos and videos: shows them at once, uploads them when it can, and
/// hands the finished message to the outbox.
///
/// The rows in [MessageDb] are the truth. Everything else re-reads them, so a
/// cancel, a sign-out or a deleted channel only has to remove the row: every
/// step here saves with [MessageDb.updateUpload], which refuses a row that is
/// gone, and stops.
class MediaUploader {
  MediaUploader(this._ref);

  final Ref _ref;

  Future<void>? _running;

  /// Calls to [send] still copying files in.
  final _sending = <Future<void>>{};
  final _stopping = Completer<void>();
  Timer? _again;
  var _backoff = _firstBackoff;
  var _stopped = false;
  http.Client? _client;

  static const _firstBackoff = Duration(seconds: 5);
  static const _maxBackoff = Duration(seconds: 60);

  /// Tries per photo before it needs the user. A lost connection isn't one.
  static const _tries = 3;

  /// Completes when no upload is running.
  Future<void> get idle => _running ?? Future.value();

  MessageStore _bubbles(String roomId) =>
      _ref.read(messageStoreProvider(roomId).notifier);

  /// Show [items] in the chat and start sending them. Returns once they are
  /// saved and on screen, not once they are sent.
  ///
  /// More than [PhotosContent.maxItems] go out as several messages, with the
  /// quote on the first and the caption under the last.
  Future<SendMediaResult> send({
    required String roomId,
    required List<StagedAttachment> items,
    String? caption,
    ReplyRef? replyTo,
  }) async {
    final done = Completer<void>();
    _sending.add(done.future);
    try {
      return await _send(roomId, items, caption, replyTo);
    } finally {
      _sending.remove(done.future);
      done.complete();
    }
  }

  Future<SendMediaResult> _send(
    String roomId,
    List<StagedAttachment> items,
    String? caption,
    ReplyRef? replyTo,
  ) async {
    final ready = <AttachmentDescriptor>[];
    var unreadable = 0, tooLarge = 0;
    for (final item in items) {
      if (_stopped) break;
      if (item.bytes.length > maxAttachmentBytes) {
        tooLarge++;
        continue;
      }
      try {
        ready.add(await _stage(item));
      } catch (e, st) {
        // One bad file must not hold back the others.
        unreadable++;
        reportFault(e, st, context: 'media_stage');
      }
    }
    SendMediaResult result({required int sent}) =>
        (sent: sent, unreadable: unreadable, tooLarge: tooLarge);
    if (_stopped) return result(sent: 0);
    final me = (await _ref.read(accountProvider.future))?.username;
    if (me == null) throw StateError('no signed-in account');
    final db = await _ref.read(messageDbProvider.future);
    for (var i = 0; i < ready.length; i += PhotosContent.maxItems) {
      final end = (i + PhotosContent.maxItems).clamp(0, ready.length);
      final upload = MediaUpload(
        clientMsgId: _ref.read(outboxIdGenProvider)(),
        roomId: roomId,
        createdAt: DateTime.now().toUtc(),
        items: ready.sublist(i, end),
        caption: end == ready.length && (caption?.isNotEmpty ?? false)
            ? caption
            : null,
        replyTo: i == 0 ? replyTo : null,
      );
      if (_stopped) break;
      await db.addUpload(upload);
      if (_stopped) break;
      _bubbles(roomId).add(upload.toMsg(me));
      // Saved and on screen, so it is a real send now.
      _ref.read(messageFeedbackProvider).sent();
    }
    unawaited(kick());
    return result(sent: ready.length);
  }

  /// Put back the bubbles of everything still on its way, then carry on
  /// sending. Once per launch, when the rooms are known.
  Future<void> restore() async {
    final me = (await _ref.read(accountProvider.future))?.username;
    if (me == null) return;
    final db = await _ref.read(messageDbProvider.future);
    final outbox = await _ref.read(outboxStoreProvider.future);
    await _sweep(db);
    for (final upload in await db.uploads()) {
      if (_stopped) return;
      if (_room(upload.roomId) == null) continue;
      if (await outbox.lookup(upload.clientMsgId) != null) continue;
      _bubbles(upload.roomId).add(upload.toMsg(me));
    }
    unawaited(kick());
  }

  /// Work through everything waiting. Safe to call at any time: a run already
  /// going picks up whatever was added since.
  Future<void> kick() {
    if (_stopped) return Future.value();
    _again?.cancel();
    return _running ??= _run()
        .catchError((Object e, StackTrace st) {
          reportFault(e, st, context: 'media_upload');
        })
        .whenComplete(() => _running = null);
  }

  /// Send a failed group again, from where it stopped. False when
  /// [clientMsgId] isn't an upload (so it is the outbox's to retry).
  Future<bool> retry(String clientMsgId) async {
    final db = await _ref.read(messageDbProvider.future);
    final upload = await _find(db, clientMsgId);
    if (upload == null) return false;
    if (!upload.failed) return true;
    await db.updateUpload(upload.copyWith(failed: false));
    _bubbles(upload.roomId).updateStatus(clientMsgId, SendStatus.sending);
    // A run in progress may be past this row already.
    await idle;
    unawaited(kick());
    return true;
  }

  /// Forget an upload and its files. The caller removes the bubble, and passes
  /// its [media]: once everything is uploaded there is no row left to name the
  /// files, while the message may still be waiting to be sent.
  Future<void> cancel(
    String clientMsgId, {
    List<AttachmentDescriptor> media = const [],
  }) async {
    final db = await _ref.read(messageDbProvider.future);
    final upload = await _find(db, clientMsgId);
    if (upload != null) await db.removeUpload(clientMsgId);
    await _deleteFiles([...?upload?.items, ...media]);
  }

  /// Delete local files that no upload names any more: the app was closed
  /// between saving an uploaded photo's row and renaming its file, or while
  /// copying files in.
  Future<void> _sweep(MessageDb db) async {
    // Files being copied in have no row yet.
    if (_sending.isNotEmpty) return;
    final dir = await attachmentsCacheDir();
    if (!dir.existsSync() || _sending.isNotEmpty) return;
    final files = [
      for (final f in dir.listSync())
        if (f is File && f.uri.pathSegments.last.startsWith(localBlobPrefix)) f,
    ];
    if (files.isEmpty) return;
    final wanted = [
      for (final u in await db.uploads())
        for (final d in u.items)
          if (d.isLocal) d.blobKey,
    ];
    for (final f in files) {
      if (wanted.any(f.uri.pathSegments.last.startsWith)) continue;
      try {
        await f.delete();
      } on FileSystemException catch (_) {
        // The next launch tries again, and sign-out deletes the folder.
      }
    }
  }

  /// Stop for good (sign-out). Cuts off a transfer in progress, and returns
  /// once nothing here can write a file or a row any more, so a wipe after it
  /// misses nothing.
  Future<void> stop() async {
    _stopped = true;
    _again?.cancel();
    _client?.close();
    if (!_stopping.isCompleted) _stopping.complete();
    await Future.wait([..._sending, idle]);
  }

  Future<MediaUpload?> _find(MessageDb db, String clientMsgId) async {
    for (final u in await db.uploads()) {
      if (u.clientMsgId == clientMsgId) return u;
    }
    return null;
  }

  /// The live room; null until the list has loaded, or once it is deleted.
  Room? _room(String roomId) {
    for (final r in _ref.read(inboxStateProvider).rooms) {
      if (r.roomId == roomId) return r;
    }
    return null;
  }

  /// Clean up after an upload whose row was removed while it ran: [cancel]
  /// couldn't know about files made since. Both the local names it [began] with
  /// and the uploaded ones it has [now].
  Future<void> _discard(MediaUpload began, MediaUpload now) async {
    await _deleteFiles([...began.items, ...now.items]);
  }

  Future<void> _deleteFiles(List<AttachmentDescriptor> items) async {
    for (final d in items) {
      await evictCachedAttachment(d);
    }
  }

  /// Copy a picked item into the media cache under a local key, so it can be
  /// shown and later uploaded from there.
  Future<AttachmentDescriptor> _stage(StagedAttachment item) async {
    final Uint8List? poster;
    if (item.isVideo) {
      final path = item.videoPath;
      if (path == null) throw StateError('a picked video has no file');
      poster = (await buildVideoThumbnail(
        path,
        maxEdge: previewEdge,
        maxBytes: maxPreviewBytes,
      )).jpeg;
    } else {
      poster = null;
    }
    final (width, height) = await imageSize(poster ?? item.bytes);
    final key = '$localBlobPrefix${const Uuid().v4()}';
    final d = AttachmentDescriptor(
      blobKey: key,
      contentKeyB64: '',
      nonceB64: '',
      mime: item.mime,
      filename: item.filename,
      size: item.bytes.length,
      width: width,
      height: height,
      durationMs: null,
      thumbB64: '',
      preview: poster == null ? null : AttachmentDescriptor.localPreviewOf(key),
    );
    await (await cachedMediaFile(d)).writeAsBytes(item.bytes, flush: true);
    if (poster != null) {
      await (await cachedMediaFile(
        d.previewFile!,
      )).writeAsBytes(poster, flush: true);
    }
    return d;
  }

  Future<void> _run() async {
    final db = await _ref.read(messageDbProvider.future);
    final done = <String>{};
    while (!_stopped) {
      final next = (await db.uploads())
          .where(
            (u) =>
                !u.failed &&
                !done.contains(u.clientMsgId) &&
                _room(u.roomId) != null,
          )
          .firstOrNull;
      if (next == null) break;
      done.add(next.clientMsgId);
      try {
        await _process(db, next);
        _backoff = _firstBackoff;
      } on UploadInterrupted {
        // No use trying the others now. A reconnect kicks this again; the
        // timer covers a bucket that is unreachable while the server isn't.
        if (_stopped) return;
        _again?.cancel();
        _again = Timer(_backoff, () => unawaited(kick()));
        _backoff = _backoff * 2 > _maxBackoff ? _maxBackoff : _backoff * 2;
        return;
      }
    }
  }

  Future<void> _process(MessageDb db, MediaUpload upload) async {
    final id = upload.clientMsgId;
    final outbox = await _ref.read(outboxStoreProvider.future);
    // The app closed between queueing the message and removing this row. The
    // server doesn't dedupe, so sending it again would deliver it twice.
    if (await outbox.lookup(id) != null) {
      await db.removeUpload(id);
      return;
    }
    var current = upload;
    for (var i = 0; i < current.items.length; i++) {
      final before = current.items[i];
      if (!before.isLocal) continue;
      final AttachmentDescriptor? after;
      try {
        after = await _uploadWithRetries(
          current.roomId,
          before,
          alone: current.items.length == 1,
        );
      } on UploadInterrupted {
        // Deleted while it ran: [cancel] may have been before a preview file
        // was written, or known the finished ones only by their old names.
        if (!_stopped && await _find(db, id) == null) {
          return _discard(upload, current);
        }
        rethrow;
      }
      if (_stopped) return;
      if (after == null) continue;
      current = current.copyWith(items: [...current.items]..[i] = after);
      // Saved before the file is renamed: closing the app in between then costs
      // a download, not the photo.
      if (!await db.updateUpload(current)) return _discard(upload, current);
      await _adopt(before, after);
      _bubbles(current.roomId).updateMedia(id, current.items);
    }
    if (current.items.any((d) => d.isLocal)) {
      if (!await db.updateUpload(current.copyWith(failed: true))) {
        return _discard(upload, current);
      }
      _bubbles(current.roomId).updateStatus(id, SendStatus.failed);
      return;
    }
    await _enqueue(db, outbox, current);
  }

  Future<void> _enqueue(
    MessageDb db,
    OutboxStore outbox,
    MediaUpload upload,
  ) async {
    final room = _room(upload.roomId);
    final account = await _ref.read(accountProvider.future);
    if (room == null || account == null) return;
    final frame = await buildSendFrame(
      room: room,
      me: await _ref.read(currentIdentityProvider.future),
      selfUsername: account.username,
      plaintext: upload.content.encode(),
      cache: _ref.read(roomKeyCacheProvider),
      clientMsgId: upload.clientMsgId,
    );
    if (_stopped) return;
    // Deleted just now. [cancel] may have known the files only by the names
    // they had before they were uploaded.
    if (!await db.updateUpload(upload)) return _deleteFiles(upload.items);
    await outbox.enqueue(
      clientMsgId: upload.clientMsgId,
      roomId: upload.roomId,
      bodies: frame.bodies,
      createdAt: upload.createdAt,
    );
    // Removed by someone else in the meantime: it was cancelled just now.
    if (!await db.removeUpload(upload.clientMsgId)) {
      await outbox.remove(upload.clientMsgId);
      return _deleteFiles(upload.items);
    }
    await _ref.read(outboxDrainProvider).kick();
  }

  /// The uploaded version of [d], or null when it can't be sent. Throws
  /// [UploadInterrupted] when the connection is to blame.
  Future<AttachmentDescriptor?> _uploadWithRetries(
    String roomId,
    AttachmentDescriptor d, {
    required bool alone,
  }) async {
    final progress = _ref.read(uploadProgressProvider.notifier);
    try {
      for (var attempt = 1; ; attempt++) {
        try {
          return await _upload(roomId, d, alone: alone);
        } on UploadInterrupted {
          rethrow;
        } on FileSystemException catch (e, st) {
          // The file is gone; trying again can't bring it back.
          if (!_stopped) reportFault(e, st, context: 'media_upload_file');
          return null;
        } catch (e, st) {
          if (_stopped) return null;
          if (attempt < _tries) continue;
          reportFault(e, st, context: 'media_upload_item');
          return null;
        }
      }
    } finally {
      if (!_stopped) progress.clear(d.blobKey);
    }
  }

  Future<AttachmentDescriptor> _upload(
    String roomId,
    AttachmentDescriptor d, {
    required bool alone,
  }) async {
    final progress = _ref.read(uploadProgressProvider.notifier);
    progress.set(d.blobKey, 0);
    final bytes = await (await cachedMediaFile(d)).readAsBytes();
    final poster = d.previewFile;
    final previews = await buildPreviews(
      poster == null
          ? bytes
          : await (await cachedMediaFile(poster)).readAsBytes(),
    );
    if (poster == null) {
      await (await cachedMediaFile(
        d.localPreviewFile,
      )).writeAsBytes(previews.preview, flush: true);
    }
    final preview = await _put(roomId, previews.preview);
    final full = await _put(
      roomId,
      bytes,
      onProgress: (sent) => progress.set(d.blobKey, sent),
    );
    return AttachmentDescriptor(
      blobKey: full.blobKey,
      contentKeyB64: full.keyB64,
      nonceB64: full.nonceB64,
      mime: d.mime,
      filename: d.filename,
      size: d.size,
      width: d.width,
      height: d.height,
      durationMs: d.durationMs,
      // One photo has the message to itself, so it can carry a clearer one.
      thumbB64: await encodeThumb(
        alone ? previews.inline : previews.placeholder,
      ),
      preview: preview,
    );
  }

  /// Encrypt [bytes] with a key of their own and upload them.
  Future<EncryptedBlob> _put(
    String roomId,
    Uint8List bytes, {
    void Function(double sent)? onProgress,
  }) async {
    final enc = await encryptFileBytesInBackground(bytes);
    final conn = _ref.read(liveConnectionProvider).valueOrNull;
    if (_stopped || conn == null) throw const UploadInterrupted();
    final client = _client = _ref.read(uploadHttpClientProvider)();
    try {
      final upload = uploadCiphertext(
        conn: conn,
        roomId: roomId,
        ciphertext: enc.ciphertext,
        httpClient: client,
        onProgress: (sent) {
          if (!_stopped) onProgress?.call(sent);
        },
      );
      // Whichever is first: waiting for a grant can't be cut off like the
      // transfer can, and sign-out waits for this.
      final blobKey = await Future.any([
        upload,
        _stopping.future.then<String>((_) => throw const UploadInterrupted()),
      ]);
      return EncryptedBlob(
        blobKey: blobKey,
        keyB64: base64.encode(enc.key),
        nonceB64: base64.encode(enc.nonce),
      );
    } finally {
      client.close();
      _client = null;
    }
  }

  /// Move the local files to the names of their uploaded versions, so my own
  /// copy opens without downloading it.
  Future<void> _adopt(
    AttachmentDescriptor from,
    AttachmentDescriptor to,
  ) async {
    for (final (a, b) in [
      (from, to),
      (from.localPreviewFile, to.previewFile!),
    ]) {
      try {
        await (await cachedMediaFile(
          a,
        )).rename((await cachedMediaFile(b)).path);
      } on FileSystemException catch (_) {
        // Only a cache: the uploaded file is downloaded when it's needed.
      }
    }
  }
}

/// How much of each photo has been sent, 0 to 1, by its local key. Only what
/// is uploading right now is in here.
class UploadProgress extends Notifier<Map<String, double>> {
  @override
  Map<String, double> build() => const {};

  void set(String blobKey, double sent) => state = {...state, blobKey: sent};

  void clear(String blobKey) => state = {...state}..remove(blobKey);
}

final uploadProgressProvider =
    NotifierProvider<UploadProgress, Map<String, double>>(UploadProgress.new);

/// Makes the client for one transfer. Swapped for a fake bucket in tests.
final uploadHttpClientProvider = Provider<http.Client Function()>(
  (_) => http.Client.new,
);

/// Watched by the home screen, so it hears every reconnect from launch.
final mediaUploaderProvider = Provider<MediaUploader>((ref) {
  final uploader = MediaUploader(ref);
  ref.listen(connectionUpProvider, (_, up) {
    if (up) unawaited(uploader.kick());
  });
  ref.onDispose(() => unawaited(uploader.stop()));
  return uploader;
});
