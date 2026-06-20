import 'dart:convert';

import 'package:enough_mail_plus/enough_mail.dart';
import 'package:http/http.dart' as http;
import 'package:ndk/ndk.dart';

/// Rumor tags stripped from the decision payload (they carry the Blossom blob
/// key, which must never leave the bridge).
const _strippedTags = {'decryption-key', 'decryption-nonce'};

/// How much of the email is sent to the decision endpoint.
enum DecisionMode { minimal, summary, full }

DecisionMode decisionModeFromString(String? value) {
  switch (value) {
    case 'summary':
      return DecisionMode.summary;
    case 'full':
      return DecisionMode.full;
    default:
      return DecisionMode.minimal;
  }
}

/// Thrown when the policy endpoint denies delivery. Permanent: the email is
/// failed with the returned reason.
class DecisionDenied implements Exception {
  final String message;
  DecisionDenied(this.message);
  @override
  String toString() => message;
}

/// Thrown when the policy endpoint cannot be reached or returns an unusable
/// answer (timeout, non-200, invalid JSON, unknown decision). Temporary: the
/// email is retried later.
class DecisionError implements Exception {
  final String message;
  DecisionError(this.message);
  @override
  String toString() => message;
}

/// Optional policy check asking an HTTP endpoint whether an email may be sent
/// out over SMTP. When no URL is configured every email is allowed.
class Decider {
  final String? url;
  final String? token;
  final DecisionMode mode;

  Decider({required this.url, required this.token, required this.mode});

  /// Returns normally when delivery is allowed (including when no URL is set).
  /// Throws [DecisionDenied] on an explicit deny, or [DecisionError] on any
  /// internal failure to obtain a clear decision.
  Future<void> check({
    required String giftWrapId,
    required String nostrSender,
    required Nip01Event rumor,
    required MimeMessage email,
    required String rawMime,
  }) async {
    final endpoint = url;
    if (endpoint == null) return;

    final headers = {
      'content-type': 'application/json',
      if (token != null) 'authorization': 'Bearer $token',
    };
    final body = _payload(giftWrapId, nostrSender, rumor, email, rawMime);

    http.Response response;
    try {
      response = await http.post(
        Uri.parse(endpoint),
        headers: headers,
        body: jsonEncode(body),
      );
    } catch (e) {
      throw DecisionError('policy endpoint unreachable: $e');
    }

    if (response.statusCode != 200) {
      throw DecisionError(
        'policy endpoint returned HTTP ${response.statusCode}',
      );
    }

    Map<String, dynamic> answer;
    try {
      answer = jsonDecode(response.body) as Map<String, dynamic>;
    } catch (e) {
      throw DecisionError('invalid policy response: $e');
    }

    switch (answer['decision']) {
      case 'allow':
        return;
      case 'deny':
        throw DecisionDenied(
          (answer['message'] as String?) ?? 'denied by policy',
        );
      default:
        throw DecisionError('unknown policy decision: ${answer['decision']}');
    }
  }

  Map<String, dynamic> _payload(
    String giftWrapId,
    String nostrSender,
    Nip01Event rumor,
    MimeMessage email,
    String rawMime,
  ) {
    final payload = <String, dynamic>{
      'protocol': 'nostr-smtp.decision.v1',
      'mode': mode.name,
      'giftWrapId': giftWrapId,
      'nostrSender': nostrSender,
      // The rumor without its content, and without the Blossom key tags.
      'rumor': {
        'id': rumor.id,
        'pubkey': rumor.pubKey,
        'created_at': rumor.createdAt,
        'kind': rumor.kind,
        'tags': rumor.tags
            .where((t) => t.isEmpty || !_strippedTags.contains(t.first))
            .toList(),
      },
      'headers': email.headers?.map((h) => [h.name, h.value]).toList() ?? [],
    };

    if (mode == DecisionMode.summary) {
      payload['textBody'] = email.decodeTextPlainPart();
    }
    if (mode == DecisionMode.full) {
      payload['rawMime'] = rawMime;
    }

    return payload;
  }
}
