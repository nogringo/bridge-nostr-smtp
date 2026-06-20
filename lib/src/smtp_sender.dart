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

  SmtpSender({
    required this.host,
    required this.port,
    required this.secure,
    required this.username,
    required this.password,
    required this.clientDomain,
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
    } on SmtpException catch (e) {
      final code = e.response.code ?? 0;
      if (code >= 500 && code < 600) {
        throw SmtpPermanentError('SMTP $code: $e');
      }
      rethrow;
    } finally {
      try {
        await client.quit();
      } catch (_) {
        // Best effort: the connection may already be gone.
      }
    }
  }
}
