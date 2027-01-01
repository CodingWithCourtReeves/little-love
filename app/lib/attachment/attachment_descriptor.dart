import 'dart:convert';
import 'dart:typed_data';

import 'file_crypto.dart';

/// An encrypted file in the bucket, with what it takes to open it.
class EncryptedBlob {
  const EncryptedBlob({
    required this.blobKey,
    required this.keyB64,
    required this.nonceB64,
  });

  final String blobKey;
  final String keyB64;
  final String nonceB64;

  Map<String, Object?> toJson() => {
    'blob_key': blobKey,
    'key': keyB64,
    'nonce': nonceB64,
  };

  factory EncryptedBlob.fromJson(Map<String, Object?> j) => EncryptedBlob(
    blobKey: j['blob_key'] as String,
    keyB64: j['key'] as String,
    nonceB64: j['nonce'] as String,
  );
}

/// Starts the key of a file that is only on this phone so far (see
/// `media_uploader.dart`). The server's keys are ULIDs, so they can't.
const localBlobPrefix = 'local-';

/// The `kind:"file"` payload carried inside the per-recipient encrypted message
/// body (spec §3). Holds the per-file content key + metadata + an inline
/// encrypted thumbnail. Full file bytes live in R2 under [blobKey].
class AttachmentDescriptor {
  const AttachmentDescriptor({
    required this.blobKey,
    required this.contentKeyB64,
    required this.nonceB64,
    required this.mime,
    required this.filename,
    required this.size,
    required this.width,
    required this.height,
    required this.durationMs,
    required this.thumbB64,
    this.waveform,
    this.preview,
  });

  final String blobKey;
  final String contentKeyB64;
  final String nonceB64;
  final String mime;
  final String filename;
  final int size;
  final int width;
  final int height;
  final int? durationMs;
  final String thumbB64;

  /// For `kind:"audio"`: ~64 amplitude peaks (0..31) drawn as the static bar
  /// waveform. Null for non-audio attachments. Rides inside the already-
  /// encrypted descriptor, so no separate blob is needed.
  final List<int>? waveform;

  /// A screen-sized JPEG of a photo or video, as a bucket file of its own, so
  /// the chat is sharp without the message carrying the bytes. Null for audio
  /// and for messages from before previews had their own file; those show
  /// [thumbB64].
  final EncryptedBlob? preview;

  /// Still waiting to be uploaded, from this phone.
  bool get isLocal => blobKey.startsWith(localBlobPrefix);

  /// [preview] as a file that can be fetched and cached like any other.
  AttachmentDescriptor? get previewFile =>
      preview == null ? null : _asFile(preview!);

  /// Where a local item's preview goes. It exists before [preview] is set.
  static EncryptedBlob localPreviewOf(String blobKey) =>
      EncryptedBlob(blobKey: '$blobKey-preview', keyB64: '', nonceB64: '');

  AttachmentDescriptor get localPreviewFile => _asFile(localPreviewOf(blobKey));

  AttachmentDescriptor _asFile(EncryptedBlob blob) => AttachmentDescriptor(
    blobKey: blob.blobKey,
    contentKeyB64: blob.keyB64,
    nonceB64: blob.nonceB64,
    mime: 'image/jpeg',
    filename: '',
    size: 0,
    width: width,
    height: height,
    durationMs: null,
    thumbB64: thumbB64,
  );

  bool get isVideo => mime.startsWith('video/');

  bool get isAudio => mime.startsWith('audio/');

  Map<String, Object?> toJson() => {
    'blob_key': blobKey,
    'content_key': contentKeyB64,
    'nonce': nonceB64,
    'mime': mime,
    'filename': filename,
    'size': size,
    'width': width,
    'height': height,
    if (durationMs != null) 'duration_ms': durationMs,
    'thumb': thumbB64,
    if (waveform != null) 'waveform': waveform,
    if (preview != null) 'preview': preview!.toJson(),
  };

  factory AttachmentDescriptor.fromJson(Map<String, Object?> j) {
    final mime = j['mime']! as String;
    return AttachmentDescriptor(
      blobKey: j['blob_key']! as String,
      contentKeyB64: j['content_key']! as String,
      nonceB64: j['nonce']! as String,
      mime: mime,
      filename: (j['filename'] as String?) ?? '',
      size: (j['size'] as num).toInt(),
      width: (j['width'] as num?)?.toInt() ?? 0,
      height: (j['height'] as num?)?.toInt() ?? 0,
      durationMs: (j['duration_ms'] as num?)?.toInt(),
      // Audio carries no thumbnail; for image/video keep the fail-fast
      // (a missing thumb is a corrupt descriptor) rather than deferring the
      // crash to render time inside decodeThumb.
      thumbB64: mime.startsWith('audio/')
          ? ((j['thumb'] as String?) ?? '')
          : j['thumb']! as String,
      waveform: (j['waveform'] as List?)
          ?.map((e) => (e as num).toInt())
          .toList(),
      preview: switch (j['preview']) {
        final Map<Object?, Object?> p => EncryptedBlob.fromJson(
          Map<String, Object?>.from(p),
        ),
        _ => null,
      },
    );
  }
}

/// "7 photos", "2 videos", or "3 items" when a group mixes them. [title]
/// capitalizes it for a heading.
String mediaCountLabel(List<AttachmentDescriptor> items, {bool title = false}) {
  final videos = items.where((d) => d.isVideo).length;
  final noun = videos == 0
      ? 'photo'
      : videos == items.length
      ? 'video'
      : 'item';
  final word = title ? noun[0].toUpperCase() + noun.substring(1) : noun;
  return '${items.length} $word${items.length == 1 ? '' : 's'}';
}

/// What VoiceOver calls item [i] of a message: "Photo", or "Video 2 of 3" in a
/// group.
String mediaLabel(List<AttachmentDescriptor> items, int i) {
  final what = items[i].isVideo ? 'Video' : 'Photo';
  return items.length == 1 ? what : '$what ${i + 1} of ${items.length}';
}

/// Encrypt a thumbnail JPEG into a self-contained wire string:
/// base64( key[32] || nonce[24] || ciphertext ).
Future<String> encodeThumb(Uint8List jpeg) async {
  final enc = await encryptFileBytes(jpeg);
  final out = Uint8List(32 + 24 + enc.ciphertext.length)
    ..setRange(0, 32, enc.key)
    ..setRange(32, 56, enc.nonce)
    ..setRange(56, 56 + enc.ciphertext.length, enc.ciphertext);
  return base64.encode(out);
}

Future<Uint8List> decodeThumb(String wire) async {
  final raw = base64.decode(wire);
  if (raw.length < 56) throw const FormatException('thumb too short');
  final key = Uint8List.sublistView(raw, 0, 32);
  final nonce = Uint8List.sublistView(raw, 32, 56);
  final ct = Uint8List.sublistView(raw, 56);
  return decryptFileBytes(key: key, nonce: nonce, ciphertext: ct);
}
