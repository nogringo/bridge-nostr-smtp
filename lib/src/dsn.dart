import 'dart:convert';

import 'package:ndk/ndk.dart';
import 'package:ndk/shared/nips/nip01/bip340.dart';

/// Send a Delivery Status Notification (kind 7679) to [senderPubkey] for the
/// email identified by [emailId].
///
/// Only [status] and [details] are always meaningful. [recipient] and
/// [attemptedAt] describe a delivery outcome, so they are omitted for a plain
/// bridge ACK ("email received, queued").
///
/// Forward secrecy (per nostr-mail-bridge spec): the content is NIP-44
/// encrypted with a throwaway ephemeral key whose private part is discarded
/// right after, while the event is signed with the bridge's permanent
/// (logged-in) key. No `p` tag, so the sender stays anonymous on relays.
Future<void> sendDsn(
  Ndk ndk, {
  required String emailId,
  required String senderPubkey,
  required String status,
  required String details,
  String? recipient,
  int? attemptedAt,
}) async {
  // Ephemeral keypair, used once then thrown away.
  final ephemeral = Bip340.generatePrivateKey();
  final ephemeralSigner = ndk.config.eventSignerFactory.create(
    privateKey: ephemeral.privateKey!,
    publicKey: ephemeral.publicKey,
  );

  final payload = jsonEncode({
    'status': status,
    'recipient': ?recipient,
    'attempted_at': ?attemptedAt,
    'details': details,
  });

  final content = await ephemeralSigner.encryptNip44(
    plaintext: payload,
    recipientPubKey: senderPubkey,
  );
  if (content == null) throw Exception('Failed to encrypt DSN');

  final dsn = Nip01Event(
    pubKey: ndk.accounts.getPublicKey()!,
    kind: 7679,
    tags: [
      ['r', emailId],
      ['ephemeral-pubkey', ephemeral.publicKey],
    ],
    content: content,
  );

  // Signed with the bridge permanent key inside broadcast() (sig is null).
  await ndk.broadcast.broadcast(nostrEvent: dsn).broadcastDoneFuture;
}
