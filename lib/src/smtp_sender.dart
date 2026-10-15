import 'package:enough_mail_plus/enough_mail.dart';

/// Thrown when SMTP delivery fails permanently (5xx). Temporary failures (4xx,
/// connection errors) propagate as their original exception so the email is
/// retried.
class SmtpPermanentError implements Exception {
  final String message;
  SmtpPermanentError(this.message);
  @override
  String toString() => message;
}

/// Hands a message to a configured SMTP smarthost. When no host is configured
/// the sender is inactive and the caller falls back to printing.
class SmtpSender {
  final String host;
  final int port;
  final bool secure;
  final String? username;
  final String? password;
  final String clientDomain;

  /// Upper bound on a whole SMTP session, after which the email is retried.
  final Duration sessionTimeout;

  SmtpSender({
    required this.host,
    required this.port,
    required this.secure,
    required this.username,
    required this.password,
    required this.clientDomain,
    this.sessionTimeout = const Duration(minutes: 2),
  });

  bool get isConfigured => host.isNotEmpty;

  /// Deliver [message] with the given envelope. Returns the server's response
  /// line on success. Throws [SmtpPermanentError] on a 5xx failure; any other
  /// failure (4xx, connection/timeout) propagates so the email is retried.
  Future<String> send({
    required MimeMessage message,
    required MailAddress from,
    required List<MailAddress> recipients,
  }) async {
    final client = SmtpClient(clientDomain, isLogEnabled: false);
    try {
      // enough_mail_plus has no per-command timeout: a silent server would
      // otherwise hold the (sequential) retry loop forever.
      return await _session(
        client,
        message,
        from,
        recipients,
      ).timeout(sessionTimeout);
    } on SmtpException catch (e) {
      final code = e.response.code ?? 0;
      // enough_mail_plus reports a lost connection as a synthetic 500, so only
      // a reply over a live connection is a real rejection.
      if (client.isConnected && code >= 500 && code < 600) {
        throw SmtpPermanentError('SMTP $code: $e');
      }
      rethrow;
    } finally {
      // quit() never completes once the connection is gone.
      if (client.isConnected) {
        try {
          await client.quit().timeout(_quitTimeout);
        } catch (_) {
          // Best effort: the server may stop answering.
        }
      }
      await client.disconnect();
    }
  }

  Future<String> _session(
    SmtpClient client,
    MimeMessage message,
    MailAddress from,
    List<MailAddress> recipients,
  ) async {
    await client.connectToServer(host, port, isSecure: secure);
    await client.ehlo();
    if (!secure && client.serverInfo.supportsStartTls) {
      await client.startTls();
      await client.ehlo();
    }
    final user = username;
    final pass = password;
    if (user != null && pass != null) {
      await client.authenticate(user, pass, AuthMechanism.login);
    }
    final response = await client.sendMessage(
      message,
      from: from,
      recipients: recipients,
    );
    return 'SMTP ${response.code}';
  }
}

const _quitTimeout = Duration(seconds: 10);
