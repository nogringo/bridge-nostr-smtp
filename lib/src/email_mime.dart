import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:ndk/ndk.dart';

/// Rumor kinds that carry an email.
const emailKinds = {1301, 322};

/// Resolve the RFC 2822 MIME of an email rumor (kind 1301 or 322).
///
/// Small emails store the MIME inline in `content`. Large emails (>= 65KB)
/// store an AES-GCM encrypted blob on Blossom and reference it via the `x`
/// (sha256) tag plus base64 `decryption-key` / `decryption-nonce` tags.
///
/// [senderPubkey] must be the authenticated seal pubkey, not `rumor.pubKey`
/// (the rumor is unsigned, so its pubkey is not trustworthy).
Future<String> loadMime(
  Ndk ndk,
  Nip01Event rumor,
  String senderPubkey,
  String recipientPubkey,
) async {
  final hash = rumor.getFirstTag('x');
  if (rumor.content.isNotEmpty || hash == null) return rumor.content;

  final key = rumor.getFirstTag('decryption-key');
  final nonce = rumor.getFirstTag('decryption-nonce');
  if (key == null || nonce == null) {
    throw Exception('Missing decryption key/nonce for Blossom email');
  }

  // Both sender and recipient Blossom server lists may hold the blob.
  final servers = await ndk.blossomUserServerList.getUserServerList(
    pubkeys: [senderPubkey, recipientPubkey],
  );
  if (servers == null || servers.isEmpty) {
    throw Exception('No Blossom servers found for the email');
  }

  final blob = await ndk.blossom.getBlob(sha256: hash, serverUrls: servers);
  return utf8.decode(await _decryptBlob(blob.data, key, nonce));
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
