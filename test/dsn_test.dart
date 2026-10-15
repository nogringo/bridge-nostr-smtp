import 'package:bridge_nostr_smtp/src/dsn.dart';
import 'package:ndk/ndk.dart';
import 'package:ndk/shared/nips/nip01/bip340.dart';
import 'package:test/test.dart';

import 'support/bridge.dart';

void main() {
  late Bridge bridge;
  final sender = Bip340.generatePrivateKey();

  setUp(() async => bridge = await Bridge.start());
  tearDown(() => bridge.close());

  Future<Map<String, dynamic>> send({
    String? recipient,
    int? attemptedAt,
  }) async {
    await sendDsn(
      bridge.ndk,
      emailId: 'email-id',
      senderPubkey: sender.publicKey,
      status: 'delivered',
      details: 'Delivered: SMTP 250',
      recipient: recipient,
      attemptedAt: attemptedAt,
    );
    return bridge.dsnEvents.last;
  }

  test('is a kind 7679 signed by the bridge key', () async {
    final event = await send();
    expect(event['kind'], 7679);
    expect(event['pubkey'], bridge.pubkey);
    expect(
      await Bip340EventVerifier().verify(Nip01EventModel.fromJson(event)),
      isTrue,
    );
  });

  test('references the email and keeps the sender off the tags', () async {
    final event = await send();
    expect(tagValue(event, 'r'), 'email-id');
    expect(tagValue(event, 'p'), isNull);
    expect(event['tags'].toString(), isNot(contains(sender.publicKey)));
  });

  test('is encrypted with a fresh ephemeral key each time', () async {
    await send();
    await send();
    final ephemeral = bridge.dsnEvents
        .map((e) => tagValue(e, 'ephemeral-pubkey'))
        .toSet();
    expect(ephemeral, hasLength(2));
    expect(ephemeral, isNot(contains(bridge.pubkey)));
  });

  test('carries the outcome, readable by the sender only', () async {
    await send(recipient: 'bob@example.com', attemptedAt: 1700000000);
    expect(await bridge.dsns(sender), [
      {
        'status': 'delivered',
        'recipient': 'bob@example.com',
        'attempted_at': 1700000000,
        'details': 'Delivered: SMTP 250',
      },
    ]);
    expect(bridge.dsns(Bip340.generatePrivateKey()), throwsA(anything));
  });

  test('omits recipient and attempted_at when not given', () async {
    await send();
    expect(await bridge.dsns(sender), [
      {'status': 'delivered', 'details': 'Delivered: SMTP 250'},
    ]);
  });
}
