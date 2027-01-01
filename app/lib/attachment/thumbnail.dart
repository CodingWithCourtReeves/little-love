import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:video_thumbnail/video_thumbnail.dart' as vt;

/// A built thumbnail: a small JPEG plus the ORIGINAL media's pixel dimensions
/// (used for the descriptor's width/height so the bubble can size its tile).
class BuiltThumbnail {
  BuiltThumbnail({
    required this.jpeg,
    required this.width,
    required this.height,
  });
  final Uint8List jpeg;
  final int width;
  final int height;
}

// Long edge of the inline preview. The tile renders at ~240pt (≈720px on a 3×
// screen), so a larger thumb than the old 180px reads much sharper.
const _maxEdge = 360;

/// Hard cap on an image carried inside a message: a photo or video thumbnail,
/// or a link preview's picture (raw JPEG bytes).
///
/// The bytes are base64'd three times on the way out: into the message's JSON,
/// then as ciphertext, then with the nonce (`EncryptedBody.toWireString`). Each
/// adds a third, so N bytes cost ~N·2.37. 30 KiB comes to ~71 KiB of the
/// 96 KiB the server allows ([SendFrame.maxBodyBytes]). The rest is room for
/// about 14 KB of caption, reply quote and metadata.
const maxInlineImageBytes = 30 * 1024;

// Tried high → low; the first encoding that fits the byte budget wins.
const _qualitySteps = [82, 72, 62, 52, 42, 32];

// Smallest long edge we'll shrink to while chasing the byte budget. A thumb
// this small (a busy 200px JPEG at q32 is only a few KiB) reliably fits any
// sane budget, so the loop always terminates with a result under cap.
const _minBudgetEdge = 200;

/// Encode [image] as the highest-quality JPEG that fits [maxBytes]. Tries the
/// quality ladder at full size first; if even the lowest quality overflows
/// (a complex image can), downscales ~15% and retries, repeating down to
/// [_minBudgetEdge]. Guarantees the result is ≤ [maxBytes] (the only way it
/// returns over budget is if a [_minBudgetEdge]-wide image at q32 still doesn't
/// fit, which doesn't happen for the budgets we use) so an oversized thumb can
/// never push the encrypted body past the server's per-recipient cap.
Uint8List _encodeUnderBudget(
  img.Image image, [
  int maxBytes = maxInlineImageBytes,
]) {
  var current = image;
  late Uint8List out;
  while (true) {
    for (final q in _qualitySteps) {
      out = Uint8List.fromList(img.encodeJpg(current, quality: q));
      if (out.length <= maxBytes) return out;
    }
    // Lowest quality still overflowed: shrink and try the ladder again.
    final longEdge = current.width >= current.height
        ? current.width
        : current.height;
    if (longEdge <= _minBudgetEdge) return out; // best effort; floor reached
    final nextEdge = (longEdge * 85 ~/ 100).clamp(_minBudgetEdge, longEdge - 1);
    current = current.width >= current.height
        ? img.copyResize(current, width: nextEdge)
        : img.copyResize(current, height: nextEdge);
  }
}

/// Hard cap on a [buildPlaceholder] JPEG. Each photo in a group costs this plus
/// ~500 bytes of keys and metadata, so a full group (`PhotosContent.maxItems`)
/// fits one message with room for a long caption.
const maxPlaceholderBytes = 1000;

/// A tiny JPEG of [bytes], shown stretched and blurry until the real preview
/// has downloaded.
Future<Uint8List> buildPlaceholder(Uint8List bytes) async {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw const FormatException('undecodable image');
  late Uint8List out;
  for (final edge in const [32, 24, 16, 8]) {
    final small = decoded.width >= decoded.height
        ? img.copyResize(
            decoded,
            width: edge,
            interpolation: img.Interpolation.average,
          )
        : img.copyResize(
            decoded,
            height: edge,
            interpolation: img.Interpolation.average,
          );
    for (final q in const [60, 40, 20]) {
      out = Uint8List.fromList(img.encodeJpg(small, quality: q));
      if (out.length <= maxPlaceholderBytes) return out;
    }
  }
  return out;
}

/// Downscale image [bytes] to a JPEG no wider/taller than [maxEdge] and no
/// larger than [maxThumbBytes] (quality fitted to the budget). Returns the
/// original dimensions alongside the thumbnail. Defaults suit inline message
/// thumbnails. Don't pass a budget over [maxInlineImageBytes] for an image
/// that travels inside a message.
Future<BuiltThumbnail> buildImageThumbnail(
  Uint8List bytes, {
  int maxEdge = _maxEdge,
  int maxThumbBytes = maxInlineImageBytes,
}) async {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw const FormatException('undecodable image');
  final w = decoded.width, h = decoded.height;
  final thumb = w >= h
      ? img.copyResize(decoded, width: maxEdge)
      : img.copyResize(decoded, height: maxEdge);
  return BuiltThumbnail(
    jpeg: _encodeUnderBudget(thumb, maxThumbBytes),
    width: w,
    height: h,
  );
}

/// Extract a poster frame from a video file at [path] and downscale it.
/// iOS-only path (AVAssetImageGenerator under the hood). Dimensions are the
/// poster's, which match the video's display size.
Future<BuiltThumbnail> buildVideoThumbnail(String path) async {
  final jpeg = await vt.VideoThumbnail.thumbnailData(
    video: path,
    imageFormat: vt.ImageFormat.JPEG,
    maxWidth: _maxEdge,
    // Request near-lossless from the extractor, then re-encode to fit budget.
    quality: 90,
  );
  if (jpeg == null) {
    throw const FormatException('could not extract video poster');
  }
  final decoded = img.decodeImage(jpeg);
  if (decoded == null) {
    // Can't re-encode; ship the extractor's JPEG as-is.
    return BuiltThumbnail(jpeg: jpeg, width: 0, height: 0);
  }
  return BuiltThumbnail(
    jpeg: _encodeUnderBudget(decoded),
    width: decoded.width,
    height: decoded.height,
  );
}
