import 'package:ndk/ndk.dart';

import 'decision.dart';
import 'delivery.dart';
import 'dsn.dart';
import 'eml_store.dart';
import 'email_mime.dart';
import 'logging.dart';
import 'retry_queue.dart';
import 'seen_store.dart';
import 'smtp_sender.dart';

/// Handle one incoming gift wrap addressed to [recipientPubkey]: filter it,
/// ACK it to the sender, then make the first delivery attempt.
Future<void> handleGiftWrap(
  Nip01Event event, {
  required Ndk ndk,
  required SeenStore seen,
  required Decider decider,
  required SmtpSender smtp,
  required RetryQueue queue,
  required EmlStore eml,
  required String recipientPubkey,
  required List<String> inboxRelays,
  required List<String> indexerRelays,
  required Duration maxAge,
}) async {
  // Drop gift wraps older than the freshness window. created_at is readable
  // without decrypting, so this is instant; no DSN since the email-id is only
  // available after unwrapping.
  final cutoff =
      DateTime.now().millisecondsSinceEpoch ~/ 1000 - maxAge.inSeconds;
  if (event.createdAt < cutoff) return;

  // Skip gift wraps already handled (relay redelivery or a previous run).
  if (!await seen.reserve(event.id)) return;

  try {
    final result = await ndk.giftWrap.fromGiftWrapWithInfo(giftWrap: event);
    final rumor = result.rumor;
    if (!emailKinds.contains(rumor.kind)) return;

    // The authenticated author is the seal pubkey, not rumor.pubKey.
    final sender = result.seal.pubKey;

    // Bridge-bound emails only: they must carry SMTP routing. A rumor
    // without it is a regular nostr DM, not for the bridge, so skip it
    // before any ACK, Blossom fetch, or policy call.
    if (rumor.getFirstTag('mail-from') == null ||
        rumor.getTags('rcpt-to').isEmpty) {
      return;
    }

    // ACK receipt before fetching the MIME (which may hit Blossom).
    final emailId = rumor.getFirstTag('email-id');
    log.info(
      'email ${shortId(event.id)} received (kind ${rumor.kind}, '
      'id ${emailId ?? 'none'}) from ${shortId(sender)} '
      'to ${rumor.getTags('rcpt-to').join(', ')}',
    );
    if (emailId != null) {
      await sendDsn(
        ndk,
        emailId: emailId,
        senderPubkey: sender,
        status: 'queued',
        details: 'Email received by the bridge, queued for delivery',
      );
      log.fine('DSN queued sent for email-id $emailId');
    }

    await deliverEmail(
      ndk: ndk,
      decider: decider,
      smtp: smtp,
      queue: queue,
      eml: eml,
      eventId: event.id,
      rumor: rumor,
      sender: sender,
      emailId: emailId,
      recipientPubkey: recipientPubkey,
      inboxRelays: inboxRelays,
      indexerRelays: indexerRelays,
      attempt: 0,
      hasEml: false,
    );
  } catch (e) {
    log.warning('failed to handle gift wrap ${shortId(event.id)}', e);
  }
}
