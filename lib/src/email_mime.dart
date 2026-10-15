import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;
import 'package:ndk/ndk.dart';

import 'outbox.dart';

/// Rumor kinds that carry an email.
const emailKinds = {1301, 322};

/// Maximum accepted MIME size; larger Blossom blobs are rejected.
const maxMimeBytes = 25 * 1024 * 1024;

/// Thrown when an email's MIME can never be recovered: a malformed event
/// (missing key/nonce) or an undecryptable blob. The sender should get a
/// `failed` DSN, whereas a plain "blob not available yet" is only `delayed`.
class PermanentMimeError implements Exception {
  final String message;
  PermanentMimeError(this.message);
  @override
  String toString() => message;
}

/// Resolve the RFC 2822 MIME of an email rumor (kind 1301 or 322).
///
/// Small emails store the MIME inline in `content`. Large emails (>= 65KB)
/// store an AES-GCM encrypted blob on Blossom and reference it via the `x`
/// (sha256) tag plus base64 `decryption-key` / `decryption-nonce` tags.
///
/// [senderPubkey] must be the authenticated seal pubkey, not `rumor.pubKey`
/// (the rumor is unsigned, so its pubkey is not trustworthy).
///
/// Blossom server lists (kind 10063) are read from each user's NIP-65 write
/// relays, themselves found on [indexerRelays].
Future<String> loadMime(
  Ndk ndk,
  Nip01Event rumor,
  String senderPubkey,
  String recipientPubkey,
  List<String> indexerRelays,
) async {
  final hash = rumor.getFirstTag('x');
  if (rumor.content.isNotEmpty || hash == null) return rumor.content;

  final key = rumor.getFirstTag('decryption-key');
  final nonce = rumor.getFirstTag('decryption-nonce');
  if (key == null || nonce == null) {
    throw PermanentMimeError('Missing decryption key/nonce for Blossom email');
  }

  // Both sender and recipient Blossom server lists may hold the blob.
  final serverLists = await Future.wait(
    [senderPubkey, recipientPubkey].map(
      (pubkey) => fetchFromOutbox(
        ndk,
        pubkey,
        Blossom.kBlossomUserServerList,
        indexerRelays,
      ),
    ),
  );
  final servers = {
    for (final list in serverLists.nonNulls)
      for (final tag in list.tags)
        if (tag.length > 1 && tag[0] == 'server') tag[1],
  }.toList();
  if (servers.isEmpty) {
    throw Exception('No Blossom servers found for the email');
  }

  // A missing blob is temporary (still propagating); a blob that won't decrypt
  // with the event's own key/nonce is malformed and permanent.
  final blob = await _fetchEncryptedBlob(servers, hash);
  try {
    return utf8.decode(await _decryptBlob(blob, key, nonce));
  } catch (e) {
    throw PermanentMimeError('Email content is undecryptable: $e');
  }
}

/// Download the encrypted Blossom blob [hash] from the first [servers] that
/// holds it, rejecting anything larger than [maxMimeBytes].
///
/// A HEAD request rejects an oversized blob up front (via Content-Length), and
/// the body is streamed so the download is aborted as soon as the limit is
/// crossed, even if the server lied about (or omitted) the declared size.
Future<Uint8List> _fetchEncryptedBlob(List<String> servers, String hash) async {
  final client = http.Client();
  Object? lastError;
  try {
    for (final base in servers) {
      final url = Uri.parse('${base.replaceAll(RegExp(r'/$'), '')}/$hash');
      try {
        final head = await client.head(url);
        final declared = int.tryParse(head.headers['content-length'] ?? '');
        if (declared != null && declared > maxMimeBytes) {
          // Blobs are content-addressed, so every server reports this size.
          throw PermanentMimeError(
            'Email too large: $declared > $maxMimeBytes bytes',
          );
        }

        final response = await client.send(http.Request('GET', url));
        if (response.statusCode != 200) {
          lastError = Exception('HTTP ${response.statusCode}');
          continue;
        }

        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.stream) {
          bytes.add(chunk);
          if (bytes.length > maxMimeBytes) {
            throw PermanentMimeError('Email too large: > $maxMimeBytes bytes');
          }
        }
        return bytes.toBytes();
      } on PermanentMimeError {
        rethrow;
      } catch (e) {
        lastError = e;
      }
    }
  } finally {
    client.close();
  }
  throw Exception('Blob $hash not found on any server: $lastError');
}

/// AES-256-GCM decrypt: [blob] is ciphertext followed by the 16-byte MAC,
/// [key] and [nonce] are base64 encoded.
Future<Uint8List> _decryptBlob(Uint8List blob, String key, String nonce) async {
  final algo = AesGcm.with256bits();
  final macLen = algo.macAlgorithm.macLength;
  final box = SecretBox(
    blob.sublist(0, blob.length - macLen),
    nonce: base64Decode(nonce),
    mac: Mac(blob.sublist(blob.length - macLen)),
  );
  final clear = await algo.decrypt(
    box,
    secretKey: SecretKey(base64Decode(key)),
  );
  return Uint8List.fromList(clear);
}
