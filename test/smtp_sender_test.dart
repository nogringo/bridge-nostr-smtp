import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bridge_nostr_smtp/src/smtp_sender.dart';
import 'package:enough_mail_plus/enough_mail.dart';
import 'package:test/test.dart';

import 'support/fake_smtp_server.dart';

const mime =
    'From: header@example.com\r\n'
    'To: bob@example.com\r\n'
    'Subject: hi\r\n'
    '\r\n'
    'hello';

final isTemporary = allOf(isA<Exception>(), isNot(isA<SmtpPermanentError>()));

void main() {
  late FakeSmtpServer server;

  setUp(() async => server = await FakeSmtpServer.start());
  tearDown(() => server.close());

  SmtpSender sender({String? username, String? password, int? port}) =>
      SmtpSender(
        host: '127.0.0.1',
        port: port ?? server.port,
        secure: false,
        username: username,
        password: password,
        clientDomain: 'bridge.test',
      );

  Future<String> send(
    SmtpSender smtp, {
    List<String> to = const ['bob@example.com'],
  }) => smtp.send(
    message: MimeMessage.parseFromText(mime),
    from: MailAddress(null, 'alice@example.com'),
    recipients: [for (final r in to) MailAddress(null, r)],
  );

  List<String> verbs() => [
    for (final c in server.commands) c.split(RegExp('[ :]')).first,
  ];

  group('success', () {
    test('sends the message with the given envelope', () async {
      final result = await send(
        sender(),
        to: ['bob@example.com', 'carol@example.com'],
      );

      expect(result, 'SMTP 250');
      expect(server.commands, [
        'EHLO bridge.test',
        'MAIL FROM:<alice@example.com>',
        'RCPT TO:<bob@example.com>',
        'RCPT TO:<carol@example.com>',
        'DATA',
        'QUIT',
      ]);
      expect(server.data, contains('Subject: hi'));
      expect(server.data, contains('hello'));
    });

    test('authenticates with AUTH LOGIN when credentials are set', () async {
      await send(sender(username: 'user', password: 'secret'));

      expect(server.commands.sublist(1, 4), [
        'AUTH LOGIN',
        base64Encode(utf8.encode('user')),
        base64Encode(utf8.encode('secret')),
      ]);
    });

    test('skips authentication without both credentials', () async {
      await send(sender(username: 'user'));
      await send(sender(password: 'secret'));
      expect(verbs(), isNot(contains('AUTH')));
    });
  });

  group('permanent failures', () {
    final cases = {
      'recipient rejected': 'RCPT TO',
      'message rejected': 'END',
      'sender rejected': 'MAIL FROM',
    };
    for (final MapEntry(key: name, value: step) in cases.entries) {
      test('$name (5xx) is permanent', () async {
        server.replies[step] = '550 5.1.1 rejected';
        await expectLater(send(sender()), throwsA(isA<SmtpPermanentError>()));
        expect(verbs().last, 'QUIT');
      });
    }

    test('stops before DATA when the recipient is rejected', () async {
      server.replies['RCPT TO'] = '550 5.1.1 no such user';
      await expectLater(send(sender()), throwsA(anything));
      expect(verbs(), isNot(contains('DATA')));
      expect(server.data, isNull);
    });
  });

  group('temporary failures', () {
    final cases = {
      'recipient deferred': 'RCPT TO',
      'message deferred': 'END',
      'sender deferred': 'MAIL FROM',
    };
    for (final MapEntry(key: name, value: step) in cases.entries) {
      test('$name (4xx) is retried', () async {
        server.replies[step] = '451 4.7.1 try again later';
        await expectLater(send(sender()), throwsA(isTemporary));
        expect(verbs().last, 'QUIT');
      });
    }

    test('an unreachable server is retried', () async {
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();

      await expectLater(send(sender(port: port)), throwsA(isTemporary));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('a dropped connection is retried right away', () async {
      server.replies['RCPT TO'] = FakeSmtpServer.hangUp;
      await expectLater(send(sender()), throwsA(isTemporary));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('a server that stops answering times out and is retried', () async {
      server.replies['RCPT TO'] = FakeSmtpServer.silence;
      final smtp = SmtpSender(
        host: '127.0.0.1',
        port: server.port,
        secure: false,
        username: null,
        password: null,
        clientDomain: 'bridge.test',
        sessionTimeout: const Duration(milliseconds: 300),
      );
      await expectLater(send(smtp), throwsA(isA<TimeoutException>()));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('never falls back to clear text when STARTTLS fails', () async {
      server.capabilities.add('STARTTLS');
      await expectLater(send(sender()), throwsA(isTemporary));
      expect(verbs(), contains('STARTTLS'));
      expect(verbs(), isNot(contains('MAIL')));
    });
  });

  test('one rejected recipient fails the whole message', () async {
    server.replies['RCPT TO:<bob@example.com>'] = '550 5.1.1 no such user';
    await expectLater(
      send(sender(), to: ['bob@example.com', 'carol@example.com']),
      throwsA(isA<SmtpPermanentError>()),
    );
    expect(verbs(), isNot(contains('DATA')));
    expect(verbs(), contains('RSET'));
    expect(server.data, isNull);
  });

  group('envelope injection', () {
    final injected = {
      'sender': (
        'alice@example.com>\r\nRCPT TO:<hidden@evil.example',
        'bob@example.com',
      ),
      'recipient': (
        'alice@example.com',
        'bob@example.com>\r\nRCPT TO:<hidden@evil.example',
      ),
    };
    for (final MapEntry(key: name, value: (from, to)) in injected.entries) {
      test('a line break in the $name address is refused', () async {
        await expectLater(
          sender().send(
            message: MimeMessage.parseFromText(mime),
            from: MailAddress(null, from),
            recipients: [MailAddress(null, to)],
          ),
          throwsA(isA<SmtpPermanentError>()),
        );
        expect(server.commands.join('\n'), isNot(contains('hidden@evil')));
      });
    }
  });
}
