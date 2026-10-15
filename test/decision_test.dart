import 'dart:convert';

import 'package:bridge_nostr_smtp/src/decision.dart';
import 'package:enough_mail_plus/enough_mail.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ndk/ndk.dart';
import 'package:test/test.dart';

const url = 'https://policy.example/check';
const rawMime =
    'From: alice@example.com\r\n'
    'To: bob@example.com\r\n'
    'Subject: hi\r\n'
    'Content-Type: text/plain; charset=utf-8\r\n'
    '\r\n'
    'hello bob';

final rumor = Nip01Event(
  pubKey: 'a' * 64,
  kind: 1301,
  tags: [
    ['x', 'f' * 64],
    ['decryption-key', 'secret-key'],
    ['decryption-nonce', 'secret-nonce'],
    ['rcpt-to', 'bob@example.com'],
  ],
  content: '',
);

Future<void> check(Decider decider) => decider.check(
  giftWrapId: 'wrap-id',
  nostrSender: 'a' * 64,
  rumor: rumor,
  email: MimeMessage.parseFromText(rawMime),
  rawMime: rawMime,
);

/// Runs [decider] against a mock endpoint answering [respond], and returns the
/// request it received.
Future<http.Request> checkWith(
  Decider decider,
  http.Response Function() respond,
) async {
  late http.Request received;
  await http.runWithClient(() => check(decider), () {
    return MockClient((request) async {
      received = request;
      return respond();
    });
  });
  return received;
}

http.Response answer(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);

Decider decider({String? token, DecisionMode mode = DecisionMode.minimal}) =>
    Decider(url: url, token: token, mode: mode);

void main() {
  group('decisionModeFromString', () {
    test('parses known modes', () {
      expect(decisionModeFromString('summary'), DecisionMode.summary);
      expect(decisionModeFromString('full'), DecisionMode.full);
      expect(decisionModeFromString('minimal'), DecisionMode.minimal);
    });

    test('defaults to minimal', () {
      expect(decisionModeFromString(null), DecisionMode.minimal);
      expect(decisionModeFromString('FULL'), DecisionMode.minimal);
    });
  });

  group('outcome', () {
    test('allows everything without a URL', () async {
      var called = false;
      await http.runWithClient(
        () => check(Decider(url: null, token: null, mode: DecisionMode.full)),
        () => MockClient((_) async {
          called = true;
          return answer({'decision': 'deny'});
        }),
      );
      expect(called, isFalse);
    });

    test('allow returns normally', () async {
      await checkWith(decider(), () => answer({'decision': 'allow'}));
    });

    test('deny throws DecisionDenied with the message', () async {
      await expectLater(
        checkWith(
          decider(),
          () => answer({'decision': 'deny', 'message': 'not today'}),
        ),
        throwsA(
          isA<DecisionDenied>().having(
            (e) => e.message,
            'message',
            'not today',
          ),
        ),
      );
    });

    test('deny without a message uses a default', () async {
      await expectLater(
        checkWith(decider(), () => answer({'decision': 'deny'})),
        throwsA(
          isA<DecisionDenied>().having(
            (e) => e.message,
            'message',
            'denied by policy',
          ),
        ),
      );
    });

    final errors = {
      'non-200': () => answer({'decision': 'allow'}, 500),
      'invalid JSON': () => http.Response('not json', 200),
      'non-object JSON': () => answer(['allow']),
      'unknown decision': () => answer({'decision': 'maybe'}),
      'missing decision': () => answer({}),
    };
    for (final MapEntry(key: name, value: respond) in errors.entries) {
      test('$name throws DecisionError', () async {
        await expectLater(
          checkWith(decider(), respond),
          throwsA(isA<DecisionError>()),
        );
      });
    }

    test('unreachable endpoint throws DecisionError', () async {
      await expectLater(
        http.runWithClient(
          () => check(decider()),
          () => MockClient((_) => throw http.ClientException('refused')),
        ),
        throwsA(isA<DecisionError>()),
      );
    });
  });

  group('request', () {
    Future<(http.Request, Map<String, dynamic>)> send(Decider d) async {
      final request = await checkWith(d, () => answer({'decision': 'allow'}));
      return (request, jsonDecode(request.body) as Map<String, dynamic>);
    }

    test('posts JSON to the configured URL', () async {
      final (request, _) = await send(decider());
      expect(request.method, 'POST');
      expect(request.url.toString(), url);
      expect(request.headers['content-type'], startsWith('application/json'));
    });

    test('sends the bearer token only when set', () async {
      final (withToken, _) = await send(decider(token: 't0k'));
      expect(withToken.headers['authorization'], 'Bearer t0k');

      final (withoutToken, _) = await send(decider());
      expect(withoutToken.headers, isNot(contains('authorization')));
    });

    test('describes the email', () async {
      final (_, body) = await send(decider());
      expect(body['protocol'], 'nostr-smtp.decision.v1');
      expect(body['mode'], 'minimal');
      expect(body['giftWrapId'], 'wrap-id');
      expect(body['nostrSender'], 'a' * 64);
      expect(body['rumor']['id'], rumor.id);
      expect(body['rumor']['kind'], 1301);
      expect(body['headers'], contains(equals(['Subject', 'hi'])));
    });

    test('never leaks the rumor content or the Blossom key tags', () async {
      final (_, body) = await send(decider(mode: DecisionMode.full));
      expect(body['rumor'], isNot(contains('content')));
      expect(body['rumor']['tags'], [
        ['x', 'f' * 64],
        ['rcpt-to', 'bob@example.com'],
      ]);
    });

    test('minimal sends neither body nor raw MIME', () async {
      final (_, body) = await send(decider());
      expect(body, isNot(contains('textBody')));
      expect(body, isNot(contains('rawMime')));
    });

    test('summary adds the text body', () async {
      final (_, body) = await send(decider(mode: DecisionMode.summary));
      expect(body['textBody'], 'hello bob');
      expect(body, isNot(contains('rawMime')));
    });

    test('full adds the raw MIME', () async {
      final (_, body) = await send(decider(mode: DecisionMode.full));
      expect(body['rawMime'], rawMime);
      expect(body, isNot(contains('textBody')));
    });
  });
}
