import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../wire/frames.dart';
import '../wire/live_connection.dart';

/// The upload stopped for lack of a connection, not because of the file:
/// worth trying again once there is one.
class UploadInterrupted implements Exception {
  const UploadInterrupted();
  @override
  String toString() => 'UploadInterrupted';
}

/// The bucket answered, and said no.
class UploadRefused implements Exception {
  const UploadRefused(this.status);
  final int status;
  @override
  String toString() => 'UploadRefused: HTTP $status';
}

/// Request a presigned PUT for [ciphertext] in [roomId], then upload the raw
/// bytes to R2. Returns the server-minted `blob_key`. The caller has already
/// encrypted the bytes (raw ciphertext is uploaded, never base64, to bound
/// memory; spec §4).
///
/// Throws [UploadInterrupted] when the server or bucket can't be reached, or
/// when nothing has moved for [stall]; [UploadRefused] on a non-2xx PUT.
/// [onProgress] gets the share handed to the network, 0 to 1.
Future<String> uploadCiphertext({
  required LiveConnection conn,
  required String roomId,
  required Uint8List ciphertext,
  http.Client? httpClient,
  void Function(double sent)? onProgress,
  Duration timeout = const Duration(seconds: 30),
  Duration stall = const Duration(seconds: 60),
}) async {
  final requestId = const Uuid().v4();
  final granted = conn.incoming
      .where((f) => f is UploadGrantedFrame && f.requestId == requestId)
      .cast<UploadGrantedFrame>()
      .first
      .timeout(timeout);

  conn.send(
    RequestUploadFrame(
      requestId: requestId,
      roomId: roomId,
      byteSize: ciphertext.length,
    ).toJson(),
  );

  final UploadGrantedFrame grant;
  try {
    grant = await granted;
  } on TimeoutException {
    throw const UploadInterrupted();
  } on StateError {
    // `first` on a stream that closed: the socket dropped while we waited.
    throw const UploadInterrupted();
  }

  final client = httpClient ?? http.Client();
  final stalled = Completer<http.StreamedResponse>();
  Timer? watchdog;
  void moved() {
    watchdog?.cancel();
    watchdog = Timer(stall, () {
      if (!stalled.isCompleted) {
        stalled.completeError(const UploadInterrupted());
      }
    });
  }

  try {
    moved();
    final res = await Future.any([
      client.send(
        _Put(Uri.parse(grant.url), ciphertext, (sent) {
          moved();
          onProgress?.call(sent);
        }),
      ),
      stalled.future,
    ]);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw UploadRefused(res.statusCode);
    }
    return grant.blobKey;
  } on http.ClientException {
    throw const UploadInterrupted();
  } on IOException {
    // SocketException, HandshakeException, HttpException.
    throw const UploadInterrupted();
  } finally {
    watchdog?.cancel();
    if (httpClient == null) client.close();
  }
}

/// A PUT that hands over its body in pieces as the network takes them, so
/// progress means something.
class _Put extends http.BaseRequest {
  _Put(Uri url, this._bytes, this._onProgress) : super('PUT', url) {
    headers['content-type'] = 'application/octet-stream';
    contentLength = _bytes.length;
  }

  final Uint8List _bytes;
  final void Function(double sent) _onProgress;

  static const _piece = 64 * 1024;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_pieces());
  }

  Stream<List<int>> _pieces() async* {
    for (var i = 0; i < _bytes.length; i += _piece) {
      final end = i + _piece < _bytes.length ? i + _piece : _bytes.length;
      yield Uint8List.sublistView(_bytes, i, end);
      _onProgress(end / _bytes.length);
    }
  }
}
