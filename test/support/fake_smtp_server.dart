import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A scripted SMTP server on localhost. It accepts everything by default;
/// [replies] overrides the reply to any command line starting with its key
/// (`'END'` is the reply to the end of the DATA body, `'AUTH PASSWORD'` the
/// reply to the AUTH LOGIN password).
class FakeSmtpServer {
  /// A reply that drops the connection instead of answering.
  static const hangUp = '<hang up>';

  /// A reply that never comes.
  static const silence = '<silence>';

  final ServerSocket _server;
  final replies = <String, String>{};
  final capabilities = <String>['AUTH LOGIN PLAIN'];

  /// Every command line received, credentials included, DATA body excluded.
  final commands = <String>[];

  /// The DATA body of the last message, dot-unstuffed.
  String? data;

  FakeSmtpServer._(this._server);

  static Future<FakeSmtpServer> start() async {
    final server = FakeSmtpServer._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    server._server.listen(server._serve);
    return server;
  }

  int get port => _server.port;

  Future<void> close() => _server.close();

  void _serve(Socket socket) {
    var authLines = 0;
    var mailAccepted = false;
    var acceptedRecipients = 0;
    StringBuffer? body;

    String reply(String key, String fallback) {
      final line =
          replies.entries
              .where((e) => key.startsWith(e.key))
              .map((e) => e.value)
              .firstOrNull ??
          fallback;
      if (line == hangUp) {
        socket.destroy();
      } else if (line != silence) {
        socket.write('$line\r\n');
      }
      return line;
    }

    socket.write('220 fake ESMTP\r\n');
    socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (body != null) {
            if (line == '.') {
              data = body.toString();
              body = null;
              mailAccepted = false;
              acceptedRecipients = 0;
              reply('END', '250 queued');
            } else {
              body!.write(
                '${line.startsWith('.') ? line.substring(1) : line}\r\n',
              );
            }
            return;
          }

          commands.add(line);
          if (authLines > 0) {
            authLines--;
            authLines > 0
                ? reply('AUTH USERNAME', '334 UGFzc3dvcmQ6')
                : reply('AUTH PASSWORD', '235 ok');
            return;
          }

          final verb = line.toUpperCase();
          if (verb.startsWith('EHLO')) {
            // One write: enough_mail_plus desyncs on a multiline reply split
            // across TCP reads.
            final lines = ['fake', ...capabilities];
            socket.write(
              [
                for (var i = 0; i < lines.length; i++)
                  '250${i == lines.length - 1 ? ' ' : '-'}${lines[i]}\r\n',
              ].join(),
            );
          } else if (verb.startsWith('MAIL')) {
            mailAccepted = reply(line, '250 ok').startsWith('2');
          } else if (verb.startsWith('RCPT')) {
            if (!mailAccepted) {
              socket.write('503 5.5.1 need MAIL command\r\n');
            } else if (reply(line, '250 ok').startsWith('2')) {
              acceptedRecipients++;
            }
          } else if (verb.startsWith('RSET')) {
            mailAccepted = false;
            acceptedRecipients = 0;
            reply(line, '250 ok');
          } else if (verb.startsWith('DATA') && acceptedRecipients == 0) {
            socket.write('503 5.5.1 need RCPT command\r\n');
          } else if (verb.startsWith('AUTH LOGIN')) {
            if (reply(line, '334 VXNlcm5hbWU6').startsWith('334')) {
              authLines = 2;
            }
          } else if (verb.startsWith('DATA')) {
            if (reply(line, '354 go ahead').startsWith('354')) {
              body = StringBuffer();
            }
          } else if (verb.startsWith('QUIT')) {
            reply(line, '221 bye');
            unawaited(socket.close());
          } else if (verb.startsWith('STARTTLS')) {
            reply(line, '454 TLS not available');
          } else {
            reply(line, '250 ok');
          }
        }, onError: (_) {});
  }
}
