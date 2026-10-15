import 'dart:convert';
import 'dart:typed_data';

import 'package:bridge_nostr_smtp/src/email_mime.dart';
import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ndk/ndk.dart';
import 'package:test/test.dart';

import 'support/test_relay.dart';

final sender = 'a' * 64;
final recipient = 'b' * 64;
const server = 'https://blossom.example';
const mime = 'From: alice@example.com\r\nSubject: hi\r\n\r\nhello';

Nip01Event rumor({String content = '', List<List<String>> tags = const []}) =>
    Nip01Event(pubKey: sender, kind: 1301, tags: tags, content: content);

class EncryptedBlob {
  final Uint8List bytes;
  final String hash;
  final String key;
  final String nonce;
  EncryptedBlob(this.bytes, this.hash, this.key, this.nonce);
}

Future<EncryptedBlob> encrypt(String clear) async {
  final algo = AesGcm.with256bits();
  final secretKey = await algo.newSecretKey();
  final box = await algo.encrypt(utf8.encode(clear), secretKey: secretKey);
  final bytes = Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
  final hash = await Sha256().hash(bytes);
  return EncryptedBlob(
    bytes,
    hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
    base64Encode(await secretKey.extractBytes()),
    base64Encode(box.nonce),
  );
}

Nip01Event blossomRumor(EncryptedBlob blob, {String? key, String? nonce}) =>
    rumor(
      tags: [
        ['x', blob.hash],
        ['decryption-key', key ?? blob.key],
        ['decryption-nonce', nonce ?? blob.nonce],
      ],
    );

/// Answers every REQ with EOSE, so lookups only see what the cache holds.
late TestRelay relay;
List<String> get indexers => [relay.url];

/// An Ndk with no bootstrap relays whose cache holds [owner]'s Blossom server
/// list (kind 10063) and, unless [withNip65] is false, a NIP-65 list (kind
/// 10002) whose write relay is [relay].
Future<Ndk> ndkWithServers(
  List<String> servers, {
  String? owner,
  bool withNip65 = true,
}) async {
  final pubKey = owner ?? recipient;
  final ndk = Ndk.emptyBootstrapRelaysConfig();
  await ndk.config.cache.saveEvents([
    if (withNip65)
      Nip01Event(
        pubKey: pubKey,
        kind: 10002,
        tags: [
          ['r', relay.url, 'write'],
        ],
        content: '',
      ),
    Nip01Event(
      pubKey: pubKey,
      kind: 10063,
      tags: [
        for (final s in servers) ['server', s],
      ],
      content: '',
    ),
  ]);
  return ndk;
}

MockClient serving(Map<String, Uint8List> blobs, {int? declaredLength}) =>
    MockClient((request) async {
      final body = blobs[request.url.toString()];
      if (body == null) return http.Response('not found', 404);
      final length = declaredLength ?? body.length;
      return http.Response.bytes(
        request.method == 'HEAD' ? [] : body,
        200,
        headers: {'content-length': '$length'},
      );
    });

void main() {
  setUpAll(() async => relay = await TestRelay.start());
  tearDownAll(() => relay.close());

  group('inline', () {
    test('returns the content when present', () async {
      final ndk = Ndk.emptyBootstrapRelaysConfig();
      expect(
        await loadMime(ndk, rumor(content: mime), sender, recipient, indexers),
        mime,
      );
    });

    test('prefers inline content over an x tag', () async {
      final ndk = Ndk.emptyBootstrapRelaysConfig();
      final r = rumor(
        content: mime,
        tags: [
          ['x', 'f' * 64],
        ],
      );
      expect(await loadMime(ndk, r, sender, recipient, indexers), mime);
    });

    test('returns empty content when there is no x tag', () async {
      final ndk = Ndk.emptyBootstrapRelaysConfig();
      expect(await loadMime(ndk, rumor(), sender, recipient, indexers), '');
    });
  });

  group('blossom', () {
    late EncryptedBlob blob;

    setUp(() async => blob = await encrypt(mime));

    test('missing key or nonce is permanent', () async {
      final ndk = Ndk.emptyBootstrapRelaysConfig();
      final r = rumor(
        tags: [
          ['x', blob.hash],
          ['decryption-key', blob.key],
        ],
      );
      expect(
        loadMime(ndk, r, sender, recipient, indexers),
        throwsA(isA<PermanentMimeError>()),
      );
    });

    test('downloads and decrypts the blob', () async {
      final ndk = await ndkWithServers(['$server/']);
      final result = await http.runWithClient(
        () => loadMime(ndk, blossomRumor(blob), sender, recipient, indexers),
        () => serving({'$server/${blob.hash}': blob.bytes}),
      );
      expect(result, mime);
    });

    test('reads the sender server list from its outbox', () async {
      final ndk = await ndkWithServers([server], owner: sender);
      final result = await http.runWithClient(
        () => loadMime(ndk, blossomRumor(blob), sender, recipient, indexers),
        () => serving({'$server/${blob.hash}': blob.bytes}),
      );
      expect(result, mime);
    });

    test('ignores a server list when its owner has no NIP-65', () async {
      final ndk = await ndkWithServers([server], withNip65: false);
      await expectLater(
        http.runWithClient(
          () => loadMime(ndk, blossomRumor(blob), sender, recipient, indexers),
          () => serving({'$server/${blob.hash}': blob.bytes}),
        ),
        throwsA(allOf(isA<Exception>(), isNot(isA<PermanentMimeError>()))),
      );
    });

    test('falls back to the next server when the first misses', () async {
      const other = 'https://other.example';
      final ndk = await ndkWithServers([server, other]);
      final result = await http.runWithClient(
        () => loadMime(ndk, blossomRumor(blob), sender, recipient, indexers),
        () => serving({'$other/${blob.hash}': blob.bytes}),
      );
      expect(result, mime);
    });

    test('a blob on no server is temporary', () async {
      final ndk = await ndkWithServers([server]);
      await expectLater(
        http.runWithClient(
          () => loadMime(ndk, blossomRumor(blob), sender, recipient, indexers),
          () => serving({}),
        ),
        throwsA(allOf(isA<Exception>(), isNot(isA<PermanentMimeError>()))),
      );
    });

    test('a wrong key is permanent', () async {
      final ndk = await ndkWithServers([server]);
      final other = await encrypt(mime);
      await expectLater(
        http.runWithClient(
          () => loadMime(
            ndk,
            blossomRumor(blob, key: other.key),
            sender,
            recipient,
            indexers,
          ),
          () => serving({'$server/${blob.hash}': blob.bytes}),
        ),
        throwsA(isA<PermanentMimeError>()),
      );
    });

    test('an oversized declared length is permanent', () async {
      final ndk = await ndkWithServers([server]);
      await expectLater(
        http.runWithClient(
          () => loadMime(ndk, blossomRumor(blob), sender, recipient, indexers),
          () => serving({
            '$server/${blob.hash}': blob.bytes,
          }, declaredLength: maxMimeBytes + 1),
        ),
        throwsA(isA<PermanentMimeError>()),
      );
    });

    test(
      'an oversized body is permanent even without a declared length',
      () async {
        final ndk = await ndkWithServers([server]);
        final huge = Uint8List(maxMimeBytes + 1);
        await expectLater(
          http.runWithClient(
            () =>
                loadMime(ndk, blossomRumor(blob), sender, recipient, indexers),
            () => MockClient(
              (request) async => request.method == 'HEAD'
                  ? http.Response('', 200)
                  : http.Response.bytes(huge, 200),
            ),
          ),
          throwsA(isA<PermanentMimeError>()),
        );
      },
    );
  });
}
