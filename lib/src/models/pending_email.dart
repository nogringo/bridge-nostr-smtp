import 'package:ndk/ndk.dart';

/// An email awaiting another delivery attempt, persisted so retries survive a
/// restart. Keyed by the gift wrap event id.
///
/// [hasEml] tells which phase the email is in: false means the MIME still has
/// to be fetched (phase A), true means it is already stored on disk and only
/// the policy check / delivery has to be retried (phase B). [attempt] counts
/// within the current phase.
class PendingEmail {
  final String eventId;
  final Nip01Event rumor;
  final String sender;
  final String? emailId;
  final int attempt;
  final int nextAttemptAt;
  final bool hasEml;

  PendingEmail({
    required this.eventId,
    required this.rumor,
    required this.sender,
    required this.emailId,
    required this.attempt,
    required this.nextAttemptAt,
    required this.hasEml,
  });

  Map<String, Object?> toMap() => {
    'rumor': Nip01EventModel.fromEntity(rumor).toJson(),
    'sender': sender,
    'emailId': emailId,
    'attempt': attempt,
    'nextAttemptAt': nextAttemptAt,
    'hasEml': hasEml,
  };

  factory PendingEmail.fromMap(String eventId, Map<String, Object?> m) =>
      PendingEmail(
        eventId: eventId,
        rumor: Nip01EventModel.fromJson(m['rumor'] as Map),
        sender: m['sender'] as String,
        emailId: m['emailId'] as String?,
        attempt: m['attempt'] as int,
        nextAttemptAt: m['nextAttemptAt'] as int,
        hasEml: (m['hasEml'] as bool?) ?? false,
      );
}
