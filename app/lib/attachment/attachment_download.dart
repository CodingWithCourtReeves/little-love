import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../wire/frames.dart';
import '../wire/live_connection.dart';
import 'attachment_descriptor.dart';
import 'file_crypto.dart';

final _plainExt = RegExp(r'^\.[a-z0-9]{1,8}$');
final _plainKey = RegExp(r'^[A-Za-z0-9_-]+$');

/// File extension for the on-disk cache, derived from the original filename or
/// the mime type. iOS AVFoundation (video_player) needs a real extension like
/// `.mp4`/`.mov` to choose a demuxer — a bare blob_key won't play.
String _cacheExt(AttachmentDescriptor d) {
  final dot = d.filename.lastIndexOf('.');
  if (dot != -1) {
    // The name comes from the sender, so it MUST NOT be able to add a path.
    final ext = d.filename.substring(dot).toLowerCase();
    if (_plainExt.hasMatch(ext)) return ext;
  }
  switch (d.mime) {
    case 'video/mp4':
      return '.mp4';
    case 'video/quicktime':
      return '.mov';
    case 'audio/mp4':
      return '.m4a';
    case 'image/png':
      return '.png';
    case 'image/jpeg':
      return '.jpg';
    default:
      return d.mime.startsWith('video/') ? '.mp4' : '';
  }
}

/// Test-visible wrapper for [_cacheExt].
String cacheExtFor(AttachmentDescriptor d) => _cacheExt(d);

/// The on-disk cache of decrypted media (received attachments and channel
/// pictures). Sign-out deletes it; see `identity/sign_out.dart`.
Future<Directory> attachmentsCacheDir() async => Directory(
  p.join((await getApplicationSupportDirectory()).path, 'attachments'),
);

/// How many times the cache has been wiped. A download that started before a
/// wipe belongs to the account that signed out, and isn't saved.
int _wipes = 0;

/// False from a wipe until [allowAttachmentDownloads]: the connection outlives
/// the wipe, so a download could otherwise start after it.
@visibleForTesting
bool attachmentDownloadsAllowed = true;

/// Downloads being written to disk right now.
final _saving = <Future<void>>{};

/// Delete the whole cache (sign-out). A download still on its way fails instead
/// of saving its file afterwards, where the next account would find it, and no
/// new one starts until [allowAttachmentDownloads].
Future<void> wipeAttachmentsCache() async {
  attachmentDownloadsAllowed = false;
  _wipes++;
  // One that is already writing could put its file back, or make the delete
  // fail halfway.
  await Future.wait([..._saving]);
  final dir = await attachmentsCacheDir();
  if (await dir.exists()) await dir.delete(recursive: true);
}

/// Let downloads run again once the sign-out is over, for the next account (or
/// this one, if it failed).
void allowAttachmentDownloads() => attachmentDownloadsAllowed = true;

/// Write [bytes] to [file] in one step: temp then rename, so a crash mid-write
/// can't leave a truncated file masquerading as a complete cache hit.
Future<void> _save(File file, List<int> bytes) async {
  final done = Completer<void>();
  _saving.add(done.future);
  try {
    final tmp = File('${file.path}.part');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(file.path);
  } finally {
    _saving.remove(done.future);
    done.complete();
  }
}

/// Where [d] is cached in [dir]. Every path to a cached file is built here: the
/// blob key and file name come out of a message, so a key that isn't a plain
/// name throws [FormatException] instead of reaching the file system.
File mediaFileIn(Directory dir, AttachmentDescriptor d) {
  if (!_plainKey.hasMatch(d.blobKey)) {
    throw const FormatException('blob key is not a plain name');
  }
  return File(p.join(dir.path, '${d.blobKey}${_cacheExt(d)}'));
}

/// [d]'s place in the cache, whether or not it is there yet. Creates the
/// folder.
Future<File> cachedMediaFile(AttachmentDescriptor d) async {
  final dir = await attachmentsCacheDir();
  await dir.create(recursive: true);
  return mediaFileIn(dir, d);
}

/// Delete [d]'s decrypted cache file, if there is one (a deleted channel's
/// media). Best-effort: sign-out still wipes the whole directory.
Future<void> evictCachedAttachment(AttachmentDescriptor d) async {
  final dir = await attachmentsCacheDir();
  // Each on its own: a partner's message with a bad preview key must not keep
  // the photo itself on disk.
  for (final file in [
    () => mediaFileIn(dir, d),
    if (d.previewFile case final preview?) () => mediaFileIn(dir, preview),
    // An upload makes its preview file before the descriptor says so.
    if (d.isLocal) () => mediaFileIn(dir, d.localPreviewFile),
  ]) {
    try {
      final f = file();
      if (await f.exists()) await f.delete();
    } on FormatException catch (_) {
      // Nothing was ever cached under a key like that.
    } on FileSystemException catch (_) {
      // Safe to ignore: nothing links to the file once the room's rows are
      // gone, and sign-out deletes the directory.
    }
  }
}

/// Downloads in progress, by blob key. A photo can be wanted twice at once (the
/// chat and the viewer), and two would write over each other.
final _fetching = <String, Future<File>>{};

/// Fetch + decrypt the full file for [descriptor], returning a local plaintext
/// file. Cached by `blob_key` (plus a real extension) under app-support so
/// re-opening is instant. The content key/nonce come from the (already-
/// decrypted) descriptor; the server never sees them. Gives up with a
/// [TimeoutException] when nothing has arrived for [stall]: a request cut off
/// by changing networks can otherwise hang for good, and everyone waiting for
/// this photo with it.
Future<File> fetchAndDecrypt({
  required LiveConnection conn,
  required AttachmentDescriptor descriptor,
  http.Client? httpClient,
  Duration timeout = const Duration(seconds: 60),
  Duration stall = const Duration(seconds: 30),
}) {
  final key = descriptor.blobKey;
  // A block body: returning what `remove` returns would make this future wait
  // for itself.
  return _fetching[key] ??= _fetch(conn, descriptor, httpClient, timeout, stall)
      .whenComplete(() {
        _fetching.remove(key);
      });
}

Future<File> _fetch(
  LiveConnection conn,
  AttachmentDescriptor descriptor,
  http.Client? httpClient,
  Duration timeout,
  Duration stall,
) async {
  if (!attachmentDownloadsAllowed) throw http.ClientException('signing out');
  final wipes = _wipes;
  final cached = await cachedMediaFile(descriptor);
  if (await cached.exists()) return cached;

  final granted = conn.incoming
      .where(
        (f) => f is DownloadGrantedFrame && f.blobKey == descriptor.blobKey,
      )
      .cast<DownloadGrantedFrame>()
      .first
      .timeout(timeout);
  conn.send(RequestDownloadFrame(blobKey: descriptor.blobKey).toJson());
  final grant = await granted;

  final client = httpClient ?? http.Client();
  try {
    final res = await client
        .send(http.Request('GET', Uri.parse(grant.url)))
        .timeout(stall);
    if (res.statusCode != 200) {
      throw http.ClientException('R2 GET failed: HTTP ${res.statusCode}');
    }
    final plain = await decryptFileBytes(
      key: base64ToBytes(descriptor.contentKeyB64),
      nonce: base64ToBytes(descriptor.nonceB64),
      ciphertext: await http.ByteStream(res.stream.timeout(stall)).toBytes(),
    );
    // No await between this and the write, which a wipe waits for.
    if (wipes != _wipes) throw http.ClientException('signed out');
    await _save(cached, plain);
    return cached;
  } finally {
    if (httpClient == null) client.close();
  }
}
