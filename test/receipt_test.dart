import 'package:bridge_nostr_smtp/src/receipt.dart';
import 'package:ndk/ndk.dart';
import 'package:ndk/shared/nips/nip01/bip340.dart';
import 'package:ndk/shared/nips/nip01/key_pair.dart';
import 'package:test/test.dart';

import 'support/bridge.dart';

const mime = 'From: alice@example.com\r\nSubject: hi\r\n\r\nhello';
const maxAge = Duration(days: 4);

void main() {
  late Bridge bridge;
  final sender = Bip340.generatePrivateKey();

  setUp(() async => bridge = await Bridge.start());
  tearDown(() => bridge.close());

  EventSigner signerOf(KeyPair keys) =>
      Bip340EventSigner(privateKey: keys.privateKey, publicKey: keys.publicKey);

  /// Gift wraps a rumor sealed by [from] (the sender by default) to
  /// [recipient] (the bridge by default).
  Future<Nip01Event> wrap({
    int kind = 1301,
    List<List<String>> tags = const [
      ['mail-from', 'alice@example.com'],
      ['rcpt-to', 'bob@example.com'],
      ['email-id', 'email-id'],
    ],
    String? rumorPubkey,
    KeyPair? from,
    String? recipient,
  }) {
    final seal = from ?? sender;
    return bridge.ndk.giftWrap.toGiftWrap(
      rumor: Nip01Event(
        pubKey: rumorPubkey ?? seal.publicKey,
        kind: kind,
        tags: tags,
        content: mime,
      ),
      recipientPubkey: recipient ?? bridge.pubkey,
      customSigner: signerOf(seal),
    );
  }

  Future<void> handle(Nip01Event event) => handleGiftWrap(
    event,
    ndk: bridge.ndk,
    seen: bridge.seen,
    decider: bridge.decider,
    smtp: bridge.smtp,
    queue: bridge.queue,
    eml: bridge.eml,
    recipientPubkey: bridge.pubkey,
    inboxRelays: [bridge.relay.url],
    indexerRelays: [bridge.relay.url],
    maxAge: maxAge,
  );

  void expectIgnored() {
    expect(bridge.decider.senders, isEmpty);
    expect(bridge.smtp.attempts, isEmpty);
    expect(bridge.dsnEvents, isEmpty);
    expect(bridge.deletedWraps, isEmpty);
  }

  test('acknowledges then delivers an email', () async {
    await handle(await wrap());

    expect(bridge.smtp.attempts.single.from.email, 'alice@example.com');
    final dsns = await bridge.dsns(sender);
    expect(dsns.map((d) => d['status']), ['queued', 'delivered']);
  });

  test('accepts kind 322 emails', () async {
    await handle(await wrap(kind: 322));
    expect(bridge.smtp.attempts, hasLength(1));
  });

  test('delivers without any DSN when there is no email-id', () async {
    await handle(
      await wrap(
        tags: [
          ['mail-from', 'alice@example.com'],
          ['rcpt-to', 'bob@example.com'],
        ],
      ),
    );

    expect(bridge.smtp.attempts, hasLength(1));
    expect(bridge.dsnEvents, isEmpty);
  });

  test('authenticates the sender from the seal, not the rumor', () async {
    final impostor = Bip340.generatePrivateKey();
    await handle(await wrap(from: impostor, rumorPubkey: sender.publicKey));

    expect(bridge.decider.senders, [impostor.publicKey]);
    expect(await bridge.dsns(impostor), hasLength(2));
  });

  test('handles a gift wrap only once', () async {
    final event = await wrap();
    await handle(event);
    await handle(event);

    expect(bridge.smtp.attempts, hasLength(1));
  });

  test('drops a gift wrap older than the freshness window', () async {
    final event = (await wrap()).copyWith(
      createdAt: nowSeconds() - maxAge.inSeconds - 60,
    );
    await handle(event);

    expectIgnored();
    expect(
      await bridge.seen.reserve(event.id),
      isTrue,
      reason: 'a stale wrap is not even marked as seen',
    );
  });

  test('ignores rumors that are not emails', () async {
    await handle(await wrap(kind: 14));
    expectIgnored();
  });

  test('ignores emails without a mail-from', () async {
    await handle(
      await wrap(
        tags: [
          ['rcpt-to', 'bob@example.com'],
          ['email-id', 'email-id'],
        ],
      ),
    );
    expectIgnored();
  });

  test('ignores emails without a rcpt-to', () async {
    await handle(
      await wrap(
        tags: [
          ['mail-from', 'alice@example.com'],
          ['email-id', 'email-id'],
        ],
      ),
    );
    expectIgnored();
  });

  test('survives a gift wrap it cannot decrypt', () async {
    final someoneElse = Bip340.generatePrivateKey().publicKey;
    await handle(await wrap(recipient: someoneElse));
    expectIgnored();
  });
}
