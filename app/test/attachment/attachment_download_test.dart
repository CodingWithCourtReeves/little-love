import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:littlelove/attachment/attachment_descriptor.dart';
import 'package:littlelove/attachment/attachment_download.dart';
import 'package:littlelove/attachment/file_crypto.dart';
import 'package:littlelove/wire/frames.dart';
import 'package:littlelove/wire/live_connection.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _PathProvider extends PathProviderPlatform {
  _PathProvider(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

/// Grants every download.
class _Conn implements LiveConnection {
  final _frames = StreamController<RoomServerFrame>.broadcast();
  @override
  Stream<RoomServerFrame> get incoming => _frames.stream;
  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() => _frames.close();
  @override
  void send(Object payload) {
    final key = (payload as Map<String, Object?>)['blob_key'] as String;
    scheduleMicrotask(
      () => _frames.add(
        DownloadGrantedFrame(
          blobKey: key,
          url: 'https://bucket.test/$key',
          expiresAt: DateTime.utc(2030),
        ),
      ),
    );
  }
}

void main() {
  late AttachmentDescriptor photo;
  late Uint8List ciphertext;

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('attachment_download');
    final saved = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _PathProvider(dir.path);
    addTearDown(() {
      PathProviderPlatform.instance = saved;
      dir.deleteSync(recursive: true);
    });
    final enc = await encryptFileBytes(Uint8List.fromList(utf8.encode('hi')));
    ciphertext = enc.ciphertext;
    photo = AttachmentDescriptor(
      blobKey: 'BLOB',
      contentKeyB64: base64.encode(enc.key),
      nonceB64: base64.encode(enc.nonce),
      mime: 'image/jpeg',
      filename: 'a.jpg',
      size: 2,
      width: 1,
      height: 1,
      durationMs: null,
      thumbB64: '',
    );
  });

  test(
    'a photo wanted twice at once downloads once, and both get it',
    () async {
      var gets = 0;
      final client = MockClient((_) async {
        gets++;
        return http.Response.bytes(ciphertext, 200);
      });
      Future<File> get() =>
          fetchAndDecrypt(conn: _Conn(), descriptor: photo, httpClient: client);
      final files = await Future.wait([get(), get()]);
      expect(gets, 1);
      for (final f in files) {
        expect(await f.readAsString(), 'hi');
      }
    },
  );

  test('a download that stops moving gives up, so it can be tried '
      'again', () async {
    final hangs = MockClient.streaming(
      (_, _) async => http.StreamedResponse(
        // Some of it, then silence.
        StreamController<List<int>>(onListen: () {}).stream,
        200,
      ),
    );
    await expectLater(
      fetchAndDecrypt(
        conn: _Conn(),
        descriptor: photo,
        httpClient: hangs,
        stall: const Duration(milliseconds: 50),
      ),
      throwsA(isA<TimeoutException>()),
    );
    final file = await fetchAndDecrypt(
      conn: _Conn(),
      descriptor: photo,
      httpClient: MockClient((_) async => http.Response.bytes(ciphertext, 200)),
    );
    expect(await file.readAsString(), 'hi');
  });

  test('a failed download can be tried again', () async {
    var gets = 0;
    final client = MockClient(
      (_) async => ++gets == 1
          ? http.Response('', 500)
          : http.Response.bytes(ciphertext, 200),
    );
    Future<File> get() =>
        fetchAndDecrypt(conn: _Conn(), descriptor: photo, httpClient: client);
    await expectLater(get(), throwsA(isA<http.ClientException>()));
    expect(await (await get()).readAsString(), 'hi');
  });

  test('a photo still downloading when the cache is wiped is never '
      'saved', () async {
    final answer = Completer<http.Response>();
    final asked = Completer<void>();
    final got = fetchAndDecrypt(
      conn: _Conn(),
      descriptor: photo,
      httpClient: MockClient((_) {
        asked.complete();
        return answer.future;
      }),
    );
    await asked.future;

    await wipeAttachmentsCache();
    // Anything that looks a photo up makes the folder again.
    final file = await cachedMediaFile(photo);
    answer.complete(http.Response.bytes(ciphertext, 200));

    await expectLater(got, throwsA(isA<http.ClientException>()));
    expect(file.parent.listSync(), isEmpty);
  });

  test('photos download again after a wipe', () async {
    await wipeAttachmentsCache();
    final file = await fetchAndDecrypt(
      conn: _Conn(),
      descriptor: photo,
      httpClient: MockClient((_) async => http.Response.bytes(ciphertext, 200)),
    );
    expect(await file.readAsString(), 'hi');
  });
}
