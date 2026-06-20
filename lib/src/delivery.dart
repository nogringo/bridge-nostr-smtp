import 'dart:async';

import 'package:enough_mail_plus/enough_mail.dart';
import 'package:ndk/ndk.dart';

import 'dsn.dart';
import 'email_mime.dart';
import 'models/pending_email.dart';
import 'retry.dart';
import 'retry_queue.dart';

/// Periodically retry due emails. Because the queue is persisted, a restart
/// reloads pending emails and resumes their backoff. The guard skips a tick
/// while the previous one is still draining, so a record is never picked twice.
void startRetryLoop(Ndk ndk, RetryQueue queue, String recipientPubkey) {
  bool draining = false;
  Timer.periodic(retryPollInterval, (_) async {
    if (draining) return;
    draining = true;
    try {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      //! Sequential on purpose for now; revisit (bounded parallelism or a
      //! per-tick cap) once SMTP delivery is added, as a slow delivery blocks
      //! the rest of the batch.
      for (final email in await queue.due(now)) {
        await deliverEmail(
          ndk: ndk,
          queue: queue,
          eventId: email.eventId,
          rumor: email.rumor,
          sender: email.sender,
          emailId: email.emailId,
          recipientPubkey: recipientPubkey,
          attempt: email.attempt,
        );
      }
    } catch (e) {
      print('Retry loop error: $e');
    } finally {
      draining = false;
    }
  });
}

/// Attempt to deliver an email once: resolve its MIME and, for now, print it.
///
/// On a permanent error the email is failed and dropped. On a temporary error
/// it is re-queued for a later attempt (with backoff) until the schedule is
/// exhausted, then failed. The sender is notified via a DSN at each outcome
/// when an `email-id` is present.
Future<void> deliverEmail({
  required Ndk ndk,
  required RetryQueue queue,
  required String eventId,
  required Nip01Event rumor,
  required String sender,
  required String? emailId,
  required String recipientPubkey,
  required int attempt,
}) async {
  final String mime;
  try {
    mime = await loadMime(ndk, rumor, sender, recipientPubkey);
  } on PermanentMimeError catch (e) {
    await queue.remove(eventId);
    await _notify(
      ndk,
      emailId,
      sender,
      'failed',
      'Email content is unrecoverable: $e',
    );
    return;
  } catch (e) {
    if (attempt >= retryDelays.length) {
      await queue.remove(eventId);
      await _notify(
        ndk,
        emailId,
        sender,
        'failed',
        'Gave up retrieving email content: $e',
      );
      return;
    }
    final delay = retryDelays[attempt];
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await queue.save(
      PendingEmail(
        eventId: eventId,
        rumor: rumor,
        sender: sender,
        emailId: emailId,
        attempt: attempt + 1,
        nextAttemptAt: now + delay.inSeconds,
      ),
    );
    await _notify(
      ndk,
      emailId,
      sender,
      'delayed',
      'Email content not retrievable yet, retrying in $delay',
    );
    return;
  }

  await queue.remove(eventId);
  _printEmail(sender, mime);
}

/// Send a DSN when [emailId] is present (it is required for the `r` tag).
Future<void> _notify(
  Ndk ndk,
  String? emailId,
  String sender,
  String status,
  String details,
) async {
  if (emailId == null) return;
  await sendDsn(
    ndk,
    emailId: emailId,
    senderPubkey: sender,
    status: status,
    details: details,
  );
  print('DSN sent ($status) for email-id $emailId');
}

void _printEmail(String sender, String mime) {
  final email = MimeMessage.parseFromText(mime);
  final body =
      email.decodeTextPlainPart() ??
      email.decodeTextHtmlPart() ??
      '(no text part)';

  print('\n=== Email received ===');
  print('author:  $sender');
  print('from:    ${email.from?.join(', ') ?? '-'}');
  print('to:      ${email.to?.join(', ') ?? '-'}');
  print('subject: ${email.decodeSubject() ?? '-'}');
  print('body:\n$body');
}
