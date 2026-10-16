import 'dart:convert';
import 'dart:io';

import 'package:bridge_nostr_smtp/src/decision.dart';
import 'package:bridge_nostr_smtp/src/eml_store.dart';
import 'package:bridge_nostr_smtp/src/retry_queue.dart';
import 'package:bridge_nostr_smtp/src/seen_store.dart';
import 'package:bridge_nostr_smtp/src/smtp_sender.dart';
import 'package:enough_mail_plus/enough_mail.dart';
import 'package:ndk/ndk.dart';
import 'package:ndk/shared/nips/nip01/bip340.dart';
import 'package:ndk/shared/nips/nip01/key_pair.dart';
import 'package:sembast/sembast_memory.dart';

import 'test_relay.dart';

typedef SmtpAttempt = ({
  MimeMessage message,
  MailAddress from,
  List<MailAddress> recipients,
});

class FakeSmtp implements SmtpSender {
  final attempts = <SmtpAttempt>[];

  /// Thrown by every [send] when set.
  Object? error;

  @override
  Future<String> send({
    required MimeMessage message,
    required MailAddress from,
    required List<MailAddress> recipients,
  }) async {
    attempts.add((message: message, from: from, recipients: recipients));
    if (error case final e?) throw e;
    return 'SMTP 250';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeDecider implements Decider {
  final senders = <String>[];

  /// Thrown by every [check] when set.
  Object? error;

  @override
  Future<void> check({
    required String giftWrapId,
    required String nostrSender,
    required Nip01Event rumor,
    required MimeMessage email,
    required String rawMime,
  }) async {
    senders.add(nostrSender);
    if (error case final e?) throw e;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Everything the bridge runs with, wired to an in-process relay, an
/// in-memory database and fake SMTP / policy collaborators.
class Bridge {
  final TestRelay relay;
  final KeyPair keys;
  final Ndk ndk;
  final Database db;
  final Directory tmp;
  final RetryQueue queue;
  final SeenStore seen;
  final EmlStore eml;
  final smtp = FakeSmtp();
  final decider = FakeDecider();

  Bridge._(this.relay, this.keys, this.ndk, this.db, this.tmp)
    : queue = RetryQueue(db),
      seen = SeenStore(db),
      eml = EmlStore(tmp.path);

  static Future<Bridge> start() async {
    final relay = await TestRelay.start();
    final keys = Bip340.generatePrivateKey();
    final ndk = Ndk(
      NdkConfig(
        eventVerifier: Bip340EventVerifier(),
        cache: MemCacheManager(),
        bootstrapRelays: [relay.url],
      ),
    );
    ndk.accounts.loginPrivateKey(
      pubkey: keys.publicKey,
      privkey: keys.privateKey!,
    );
    return Bridge._(
      relay,
      keys,
      ndk,
      await newDatabaseFactoryMemory().openDatabase('bridge'),
      await Directory.systemTemp.createTemp('bridge_test'),
    );
  }

  String get pubkey => keys.publicKey;

  Future<void> close() async {
    await ndk.destroy();
    await relay.close();
    await db.close();
    await tmp.delete(recursive: true);
  }

  /// The DSN events published so far.
  List<Map<String, dynamic>> get dsnEvents =>
      relay.events.where((e) => e['kind'] == 7679).toList();

  /// The gift wrap ids targeted by the deletions published so far.
  List<String> get deletedWraps => [
    for (final e in relay.events.where((e) => e['kind'] == 5))
      tagValue(e, 'e')!,
  ];

  /// The decrypted payloads of the DSNs published so far, readable by
  /// [sender].
  Future<List<Map<String, dynamic>>> dsns(KeyPair sender) async {
    final signer = Bip340EventSigner(
      privateKey: sender.privateKey,
      publicKey: sender.publicKey,
    );
    return [
      for (final event in dsnEvents)
        jsonDecode(
              (await signer.decryptNip44(
                ciphertext: event['content'] as String,
                senderPubKey: tagValue(event, 'ephemeral-pubkey')!,
              ))!,
            )
            as Map<String, dynamic>,
    ];
  }
}

String? tagValue(Map<String, dynamic> event, String name) {
  for (final tag in (event['tags'] as List).cast<List>()) {
    if (tag.length > 1 && tag.first == name) return tag[1] as String;
  }
  return null;
}

int nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
