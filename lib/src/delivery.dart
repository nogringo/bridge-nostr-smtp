import 'dart:async';

import 'package:enough_mail_plus/enough_mail.dart';
import 'package:ndk/ndk.dart';

import 'decision.dart';
import 'deletion.dart';
import 'dsn.dart';
import 'eml_store.dart';
import 'email_mime.dart';
import 'logging.dart';
import 'models/pending_email.dart';
import 'retry.dart';
import 'retry_queue.dart';
import 'smtp_sender.dart';

/// Periodically retry due emails. Because the queue is persisted, a restart
/// reloads pending emails and resumes their backoff. The guard skips a tick
/// while the previous one is still draining, so a record is never picked twice.
void startRetryLoop(
  Ndk ndk,
  Decider decider,
  SmtpSender smtp,
  RetryQueue queue,
  EmlStore eml,
  String recipientPubkey,
  List<String> inboxRelays,
  List<String> indexerRelays,
) {
  bool draining = false;
  Timer.periodic(retryPollInterval, (_) async {
    if (draining) return;
    draining = true;
    try {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      //! Sequential on purpose for now; revisit (bounded parallelism or a
      //! per-tick cap), as a slow SMTP delivery blocks the rest of the batch.
      for (final pending in await queue.due(now)) {
        await deliverEmail(
          ndk: ndk,
          decider: decider,
          smtp: smtp,
          queue: queue,
          eml: eml,
          eventId: pending.eventId,
          rumor: pending.rumor,
          sender: pending.sender,
          emailId: pending.emailId,
          recipientPubkey: recipientPubkey,
          inboxRelays: inboxRelays,
          indexerRelays: indexerRelays,
          attempt: pending.attempt,
          hasEml: pending.hasEml,
        );
      }
    } catch (e) {
      log.warning('retry loop error', e);
    } finally {
      draining = false;
    }
  });
}

/// Attempt to deliver an email once.
///
/// Phase A ([hasEml] false): resolve the MIME (inline or Blossom) and store the
/// `.eml` on disk. Phase B ([hasEml] true): read the stored `.eml`, run the
/// optional policy check, and deliver it over SMTP.
///
/// Permanent errors (unrecoverable content, policy deny, SMTP 5xx) fail the
/// email. Temporary errors re-queue it with backoff: phase A uses [retryDelays]
/// (waiting for the blob), phase B uses [deliveryRetryDelays] (retrying the
/// policy/send without re-fetching). The sender is notified via a DSN at each
/// outcome when an `email-id` is present.
Future<void> deliverEmail({
  required Ndk ndk,
  required Decider decider,
  required SmtpSender smtp,
  required RetryQueue queue,
  required EmlStore eml,
  required String eventId,
  required Nip01Event rumor,
  required String sender,
  required String? emailId,
  required String recipientPubkey,
  required List<String> inboxRelays,
  required List<String> indexerRelays,
  required int attempt,
  required bool hasEml,
}) async {
  String mime;
  if (!hasEml) {
    // Phase A: fetch the MIME.
    try {
      mime = await loadMime(ndk, rumor, sender, recipientPubkey, indexerRelays);
    } on PermanentMimeError catch (e) {
      log.warning(
        'email ${shortId(eventId)} dropped: content unrecoverable',
        e,
      );
      await _drop(ndk, queue, eml, eventId, inboxRelays);
      await _notify(
        ndk,
        emailId,
        sender,
        'failed',
        'Email content is unrecoverable: $e',
      );
      return;
    } catch (e) {
      await _scheduleRetry(
        ndk,
        queue,
        eml,
        inboxRelays,
        eventId,
        rumor,
        sender,
        emailId,
        attempt,
        false,
        retryDelays,
        'Email content not retrievable yet',
        e,
      );
      return;
    }
    await eml.write(eventId, mime);
    log.fine(
      'email ${shortId(eventId)} content resolved (${mime.length} bytes)',
    );
    // Resolved: switch to phase B with a fresh attempt counter.
    attempt = 0;
  } else {
    final stored = await eml.read(eventId);
    if (stored == null) {
      // The .eml vanished; restart from phase A.
      await _scheduleRetry(
        ndk,
        queue,
        eml,
        inboxRelays,
        eventId,
        rumor,
        sender,
        emailId,
        0,
        false,
        retryDelays,
        'Stored email missing, refetching',
        'eml not found',
      );
      return;
    }
    mime = stored;
  }

  // Phase B: optional policy check before sending out.
  final email = MimeMessage.parseFromText(mime);
  try {
    await decider.check(
      giftWrapId: eventId,
      nostrSender: sender,
      rumor: rumor,
      email: email,
      rawMime: mime,
    );
  } on DecisionDenied catch (e) {
    log.info('email ${shortId(eventId)} rejected by policy', e);
    await _drop(ndk, queue, eml, eventId, inboxRelays);
    await _notify(ndk, emailId, sender, 'failed', 'Rejected by policy: $e');
    return;
  } on DecisionError catch (e) {
    await _scheduleRetry(
      ndk,
      queue,
      eml,
      inboxRelays,
      eventId,
      rumor,
      sender,
      emailId,
      attempt,
      true,
      deliveryRetryDelays,
      'Internal error during policy check',
      e,
    );
    return;
  }

  // Allowed: deliver over SMTP. The receipt gate guarantees the routing tags.
  final recipients = rumor.getTags('rcpt-to');
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  try {
    final info = await smtp.send(
      message: email,
      from: MailAddress(null, rumor.getFirstTag('mail-from')!),
      recipients: recipients.map((r) => MailAddress(null, r)).toList(),
    );
    log.info(
      'email ${shortId(eventId)} delivered to ${recipients.join(', ')}: $info',
    );
    await _drop(ndk, queue, eml, eventId, inboxRelays);
    await _notify(
      ndk,
      emailId,
      sender,
      'delivered',
      'Delivered: $info',
      recipient: recipients.join(', '),
      attemptedAt: now,
    );
  } on SmtpPermanentError catch (e) {
    log.warning('email ${shortId(eventId)} failed: SMTP rejected', e);
    await _drop(ndk, queue, eml, eventId, inboxRelays);
    await _notify(
      ndk,
      emailId,
      sender,
      'failed',
      'SMTP rejected: $e',
      recipient: recipients.join(', '),
      attemptedAt: now,
    );
  } catch (e) {
    await _scheduleRetry(
      ndk,
      queue,
      eml,
      inboxRelays,
      eventId,
      rumor,
      sender,
      emailId,
      attempt,
      true,
      deliveryRetryDelays,
      'SMTP delivery failed',
      e,
    );
  }
}

/// Forget an email entirely (delivered or permanently failed), including its
/// gift wrap on the inbox relays.
Future<void> _drop(
  Ndk ndk,
  RetryQueue queue,
  EmlStore eml,
  String eventId,
  List<String> inboxRelays,
) async {
  await queue.remove(eventId);
  await eml.remove(eventId);
  try {
    await deleteGiftWrap(ndk, eventId, inboxRelays);
  } catch (e) {
    log.warning('failed to delete gift wrap ${shortId(eventId)}', e);
  }
}

/// Re-queue the email for a later attempt with [delays], or fail it once that
/// schedule is exhausted. [reason] prefixes the DSN detail.
Future<void> _scheduleRetry(
  Ndk ndk,
  RetryQueue queue,
  EmlStore eml,
  List<String> inboxRelays,
  String eventId,
  Nip01Event rumor,
  String sender,
  String? emailId,
  int attempt,
  bool hasEml,
  List<Duration> delays,
  String reason,
  Object error,
) async {
  if (attempt >= delays.length) {
    log.warning(
      'email ${shortId(eventId)} gave up after $attempt attempts ($reason)',
      error,
    );
    await _drop(ndk, queue, eml, eventId, inboxRelays);
    await _notify(ndk, emailId, sender, 'failed', '$reason, gave up: $error');
    return;
  }
  final delay = delays[attempt];
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  await queue.save(
    PendingEmail(
      eventId: eventId,
      rumor: rumor,
      sender: sender,
      emailId: emailId,
      attempt: attempt + 1,
      nextAttemptAt: now + delay.inSeconds,
      hasEml: hasEml,
    ),
  );
  log.info(
    'email ${shortId(eventId)} $reason, retry ${attempt + 1} in $delay',
    error,
  );
  await _notify(ndk, emailId, sender, 'delayed', '$reason, retrying in $delay');
}

/// Send a DSN when [emailId] is present (it is required for the `r` tag).
Future<void> _notify(
  Ndk ndk,
  String? emailId,
  String sender,
  String status,
  String details, {
  String? recipient,
  int? attemptedAt,
}) async {
  if (emailId == null) return;
  await sendDsn(
    ndk,
    emailId: emailId,
    senderPubkey: sender,
    status: status,
    details: details,
    recipient: recipient,
    attemptedAt: attemptedAt,
  );
  log.fine('DSN $status sent for email-id $emailId');
}
