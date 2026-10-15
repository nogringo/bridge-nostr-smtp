import 'dart:io';

import 'package:bridge_nostr_smtp/src/eml_store.dart';
import 'package:bridge_nostr_smtp/src/models/pending_email.dart';
import 'package:bridge_nostr_smtp/src/retry_queue.dart';
import 'package:bridge_nostr_smtp/src/seen_store.dart';
import 'package:ndk/ndk.dart';
import 'package:path/path.dart' as p;
import 'package:sembast/sembast_memory.dart';
import 'package:test/test.dart';

final rumor = Nip01Event(
  pubKey: 'a' * 64,
  kind: 1301,
  tags: [
    ['mail-from', 'alice@example.com'],
    ['rcpt-to', 'bob@example.com'],
    ['rcpt-to', 'carol@example.com'],
  ],
  content: 'From: alice@example.com\r\n\r\nhello',
  createdAt: 1700000000,
);

PendingEmail pending(
  String eventId, {
  int nextAttemptAt = 100,
  int attempt = 1,
  String? emailId = 'email-id',
  bool hasEml = false,
}) => PendingEmail(
  eventId: eventId,
  rumor: rumor,
  sender: 'b' * 64,
  emailId: emailId,
  attempt: attempt,
  nextAttemptAt: nextAttemptAt,
  hasEml: hasEml,
);

void main() {
  late Database db;

  setUp(() async => db = await newDatabaseFactoryMemory().openDatabase('t'));
  tearDown(() => db.close());

  group('PendingEmail', () {
    test('survives a map round trip', () {
      final original = pending('wrap', emailId: null, hasEml: true);
      final copy = PendingEmail.fromMap('wrap', original.toMap());

      expect(copy.eventId, 'wrap');
      expect(copy.sender, original.sender);
      expect(copy.emailId, isNull);
      expect(copy.attempt, original.attempt);
      expect(copy.nextAttemptAt, original.nextAttemptAt);
      expect(copy.hasEml, isTrue);
      expect(copy.rumor.id, rumor.id);
      expect(copy.rumor.pubKey, rumor.pubKey);
      expect(copy.rumor.kind, rumor.kind);
      expect(copy.rumor.tags, rumor.tags);
      expect(copy.rumor.content, rumor.content);
      expect(copy.rumor.createdAt, rumor.createdAt);
    });

    test('hasEml defaults to false for records written before it existed', () {
      final map = pending('wrap', hasEml: true).toMap()..remove('hasEml');
      expect(PendingEmail.fromMap('wrap', map).hasEml, isFalse);
    });
  });

  group('RetryQueue', () {
    test('returns only due emails', () async {
      final queue = RetryQueue(db);
      await queue.save(pending('early', nextAttemptAt: 50));
      await queue.save(pending('now', nextAttemptAt: 100));
      await queue.save(pending('later', nextAttemptAt: 150));

      final due = await queue.due(100);
      expect(due.map((e) => e.eventId), unorderedEquals(['early', 'now']));
    });

    test('saving the same event id replaces it', () async {
      final queue = RetryQueue(db);
      await queue.save(pending('wrap', attempt: 1, nextAttemptAt: 50));
      await queue.save(pending('wrap', attempt: 2, nextAttemptAt: 60));

      final due = await queue.due(100);
      expect(due, hasLength(1));
      expect(due.single.attempt, 2);
    });

    test('remove drops the email', () async {
      final queue = RetryQueue(db);
      await queue.save(pending('wrap'));
      await queue.remove('wrap');
      expect(await queue.due(1 << 40), isEmpty);
    });

    test('removing an unknown id is a no-op', () async {
      await RetryQueue(db).remove('missing');
    });
  });

  group('SeenStore', () {
    test('reserves an id only once per session', () async {
      final seen = SeenStore(db);
      expect(await seen.reserve('wrap'), isTrue);
      expect(await seen.reserve('wrap'), isFalse);
      expect(await seen.reserve('other'), isTrue);
    });

    test('remembers ids across a restart', () async {
      expect(await SeenStore(db).reserve('wrap'), isTrue);
      expect(await SeenStore(db).reserve('wrap'), isFalse);
    });

    test('concurrent duplicates pass only once', () async {
      final seen = SeenStore(db);
      final results = await Future.wait([
        seen.reserve('wrap'),
        seen.reserve('wrap'),
      ]);
      expect(results.where((r) => r), hasLength(1));
    });
  });

  group('EmlStore', () {
    late Directory tmp;
    late EmlStore eml;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('eml_store_test');
      eml = EmlStore(p.join(tmp.path, 'nested', 'eml'));
    });
    tearDown(() => tmp.delete(recursive: true));

    test('reads null for an unknown id', () async {
      expect(await eml.read('missing'), isNull);
    });

    test('writes then reads, creating the directory', () async {
      await eml.write('wrap', 'mime');
      expect(await eml.read('wrap'), 'mime');
    });

    test('remove deletes the file', () async {
      await eml.write('wrap', 'mime');
      await eml.remove('wrap');
      expect(await eml.read('wrap'), isNull);
    });

    test('removing an unknown id is a no-op', () async {
      await eml.remove('missing');
    });
  });
}
