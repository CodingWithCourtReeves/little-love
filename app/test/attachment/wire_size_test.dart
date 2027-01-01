import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/thumbnail.dart';
import 'package:littlelove/conversation/link_preview.dart';
import 'package:littlelove/conversation/message_content.dart';
import 'package:littlelove/pairing/encryption.dart';

/// The server's MAX_BODY_BYTES (server/src/ws.rs), spelled out so a change to
/// the app's own copy of the limit can't make these pass.
const _serverLimit = 98304;

/// Random pixels: about the worst a JPEG can do, so the preview comes out as
/// big as its budget allows.
Uint8List _detailedPhoto() {
  final random = Random(1);
  final photo = img.Image(width: 1200, height: 900);
  for (final pixel in photo) {
    pixel.setRgb(random.nextInt(256), random.nextInt(256), random.nextInt(256));
  }
  return img.encodePng(photo);
}

Future<int> _wireSize(MessageContent content) async =>
    (await encryptOutgoing(Uint8List(32), content.encode())).length;

void main() {
  final photo = _detailedPhoto();

  test('a detailed photo with a long caption fits the server limit', () async {
    final thumb = await buildImageThumbnail(photo);
    final size = await _wireSize(
      FileContent(
        AttachmentDescriptor(
          blobKey: 'b' * 64,
          contentKeyB64: base64.encode(Uint8List(32)),
          nonceB64: base64.encode(Uint8List(24)),
          mime: 'image/jpeg',
          filename: 'IMG_0001.jpg',
          size: photo.length,
          width: thumb.width,
          height: thumb.height,
          durationMs: null,
          thumbB64: base64.encode(thumb.jpeg),
        ),
        caption: 'a' * 5000,
      ),
    );
    expect(size, lessThanOrEqualTo(_serverLimit));
  });

  test('a link preview with a detailed image fits the server limit', () async {
    final client = MockClient((req) async {
      if (req.url.path.endsWith('.png')) {
        return http.Response.bytes(photo, 200);
      }
      return http.Response(
        '<meta property="og:title" content="With Image">'
        '<meta property="og:description" content="${'d' * 300}">'
        '<meta property="og:image" content="https://cdn.example.com/p.png">',
        200,
        headers: {'content-type': 'text/html'},
      );
    });
    final preview = await fetchLinkPreview(
      'https://example.com/post',
      client: client,
    );
    expect(preview!.imageB64, isNotNull);
    final size = await _wireSize(TextContent('t' * 5000, preview: preview));
    expect(size, lessThanOrEqualTo(_serverLimit));
  });
}
