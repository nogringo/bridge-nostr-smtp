import 'package:bridge_nostr_smtp/src/decision.dart';
import 'package:bridge_nostr_smtp/src/delivery.dart';
import 'package:bridge_nostr_smtp/src/retry.dart';
import 'package:bridge_nostr_smtp/src/smtp_sender.dart';
import 'package:ndk/ndk.dart';
import 'package:ndk/shared/nips/nip01/bip340.dart';
import 'package:test/test.dart';

import 'support/bridge.dart';

const mime =
    'From: alice@example.com\r\n'
    'To: bob@example.com\r\n'
    'Subject: hi\r\n'
    '\r\n'
    'hello';

const routing = [
  ['mail-from', 'alice@example.com'],
  ['rcpt-to', 'bob@example.com'],
  ['rcpt-to', 'carol@example.com'],
];

void main() {
  late Bridge bridge;
  final sender = Bip340.generatePrivateKey();

  setUp(() async => bridge = await Bridge.start());
  tearDown(() => bridge.close());

  Nip01Event inlineRumor() => Nip01Event(
    pubKey: sender.publicKey,
    kind: 1301,
    tags: routing,
    content: mime,
  );

  /// A Blossom email whose blob cannot be found: no server list is published.
  Nip01Event unavailableBlossomRumor() => Nip01Event(
    pubKey: sender.publicKey,
    kind: 1301,
    tags: [
      ...routing,
      ['x', 'f' * 64],
      ['decryption-key', 'a2V5'],
      ['decryption-nonce', 'bm9uY2U='],
    ],
    content: '',
  );

  /// A Blossom email that can never be decoded: its key tags are missing.
  Nip01Event malformedBlossomRumor() => Nip01Event(
    pubKey: sender.publicKey,
    kind: 1301,
    tags: [
      ...routing,
      ['x', 'f' * 64],
    ],
    content: '',
  );

  Future<void> deliver({
    Nip01Event? rumor,
    int attempt = 0,
    bool hasEml = false,
    String? emailId = 'email-id',
  }) => deliverEmail(
    ndk: bridge.ndk,
    decider: bridge.decider,
    smtp: bridge.smtp,
    queue: bridge.queue,
    eml: bridge.eml,
    eventId: 'wrap',
    rumor: rumor ?? inlineRumor(),
    sender: sender.publicKey,
    emailId: emailId,
    recipientPubkey: bridge.pubkey,
    inboxRelays: [bridge.relay.url],
    indexerRelays: [bridge.relay.url],
    attempt: attempt,
    hasEml: hasEml,
  );

  Future<List<String>> statuses() async => [
    for (final dsn in await bridge.dsns(sender)) dsn['status'] as String,
  ];

  Future<void> expectForgotten() async {
    expect(await bridge.queue.due(1 << 40), isEmpty);
    expect(await bridge.eml.read('wrap'), isNull);
    expect(bridge.deletedWraps, ['wrap']);
  }

  /// Asserts the email is queued exactly once, due after [delay].
  Future<void> expectQueued({
    required int attempt,
    required bool hasEml,
    required Duration delay,
  }) async {
    final queued = await bridge.queue.due(1 << 40);
    expect(queued, hasLength(1));
    final pending = queued.single;
    expect(pending.eventId, 'wrap');
    expect(pending.sender, sender.publicKey);
    expect(pending.emailId, 'email-id');
    expect(pending.attempt, attempt);
    expect(pending.hasEml, hasEml);
    expect(
      pending.nextAttemptAt,
      inInclusiveRange(
        nowSeconds() + delay.inSeconds - 5,
        nowSeconds() + delay.inSeconds,
      ),
    );
    expect(bridge.deletedWraps, isEmpty);
  }

  group('success', () {
    test('sends the MIME with the envelope from the rumor tags', () async {
      await deliver();

      final attempt = bridge.smtp.attempts.single;
      expect(attempt.from.email, 'alice@example.com');
      expect(attempt.recipients.map((r) => r.email), [
        'bob@example.com',
        'carol@example.com',
      ]);
      expect(attempt.message.decodeSubject(), 'hi');
      expect(bridge.decider.senders, [sender.publicKey]);
    });

    test('forgets the email and reports it delivered', () async {
      await deliver();

      await expectForgotten();
      final dsn = (await bridge.dsns(sender)).single;
      expect(dsn['status'], 'delivered');
      expect(dsn['recipient'], 'bob@example.com, carol@example.com');
      expect(dsn['attempted_at'], closeTo(nowSeconds(), 5));
    });

    test('sends no DSN without an email-id', () async {
      await deliver(emailId: null);

      expect(bridge.smtp.attempts, hasLength(1));
      expect(bridge.dsnEvents, isEmpty);
    });
  });

  group('phase A: fetching the MIME', () {
    test('stores the resolved MIME before delivering', () async {
      bridge.smtp.error = Exception('connection refused');
      await deliver();
      expect(await bridge.eml.read('wrap'), mime);
    });

    test('unrecoverable content fails the email', () async {
      await deliver(rumor: malformedBlossomRumor());

      expect(bridge.decider.senders, isEmpty);
      expect(bridge.smtp.attempts, isEmpty);
      await expectForgotten();
      expect(await statuses(), ['failed']);
    });

    test('unavailable content is retried later', () async {
      await deliver(rumor: unavailableBlossomRumor());

      expect(bridge.smtp.attempts, isEmpty);
      await expectQueued(attempt: 1, hasEml: false, delay: retryDelays[0]);
      expect(await statuses(), ['delayed']);
    });

    test('follows the backoff schedule', () async {
      await deliver(rumor: unavailableBlossomRumor(), attempt: 2);
      await expectQueued(attempt: 3, hasEml: false, delay: retryDelays[2]);
    });

    test('gives up once the schedule is exhausted', () async {
      await deliver(
        rumor: unavailableBlossomRumor(),
        attempt: retryDelays.length,
      );

      await expectForgotten();
      expect(await statuses(), ['failed']);
    });
  });

  group('phase B: policy and SMTP', () {
    test('policy deny fails the email without sending', () async {
      bridge.decider.error = DecisionDenied('not allowed');
      await deliver();

      expect(bridge.smtp.attempts, isEmpty);
      await expectForgotten();
      final dsn = (await bridge.dsns(sender)).single;
      expect(dsn['status'], 'failed');
      expect(dsn['details'], contains('not allowed'));
    });

    test('policy error is retried without refetching', () async {
      bridge.decider.error = DecisionError('timeout');
      await deliver();

      expect(bridge.smtp.attempts, isEmpty);
      await expectQueued(
        attempt: 1,
        hasEml: true,
        delay: deliveryRetryDelays[0],
      );
      expect(await bridge.eml.read('wrap'), mime);
      expect(await statuses(), ['delayed']);
    });

    test('permanent SMTP failure fails the email', () async {
      bridge.smtp.error = SmtpPermanentError('SMTP 550: no such user');
      await deliver();

      await expectForgotten();
      final dsn = (await bridge.dsns(sender)).single;
      expect(dsn['status'], 'failed');
      expect(dsn['details'], contains('550'));
    });

    test('temporary SMTP failure is retried', () async {
      bridge.smtp.error = Exception('connection refused');
      await deliver();

      await expectQueued(
        attempt: 1,
        hasEml: true,
        delay: deliveryRetryDelays[0],
      );
      expect(await statuses(), ['delayed']);
    });

    test('resolving the MIME restarts the attempt counter', () async {
      bridge.smtp.error = Exception('connection refused');
      await deliver(attempt: 4);

      await expectQueued(
        attempt: 1,
        hasEml: true,
        delay: deliveryRetryDelays[0],
      );
    });

    test('a retry delivers the stored MIME, not the rumor', () async {
      await bridge.eml.write('wrap', mime.replaceFirst('hi', 'stored'));
      await deliver(rumor: unavailableBlossomRumor(), attempt: 1, hasEml: true);

      expect(bridge.smtp.attempts.single.message.decodeSubject(), 'stored');
      await expectForgotten();
      expect(await statuses(), ['delivered']);
    });

    test('a retry with a missing .eml goes back to phase A', () async {
      await deliver(attempt: 3, hasEml: true);

      expect(bridge.decider.senders, isEmpty);
      expect(bridge.smtp.attempts, isEmpty);
      await expectQueued(attempt: 1, hasEml: false, delay: retryDelays[0]);
    });

    test('gives up once the schedule is exhausted', () async {
      await bridge.eml.write('wrap', mime);
      bridge.smtp.error = Exception('connection refused');
      await deliver(attempt: deliveryRetryDelays.length, hasEml: true);

      await expectForgotten();
      expect(await statuses(), ['failed']);
    });
  });
}
