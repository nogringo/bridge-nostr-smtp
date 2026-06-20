import 'package:ndk/ndk.dart';

/// An email awaiting another delivery attempt, persisted so retries survive a
/// restart. Keyed by the gift wrap event id.
class PendingEmail {
  final String eventId;
  final Nip01Event rumor;
  final String sender;
  final String? emailId;
  final int attempt;
  final int nextAttemptAt;

  PendingEmail({
    required this.eventId,
    required this.rumor,
    required this.sender,
    required this.emailId,
    required this.attempt,
    required this.nextAttemptAt,
  });

  Map<String, Object?> toMap() => {
    'rumor': Nip01EventModel.fromEntity(rumor).toJson(),
    'sender': sender,
    'emailId': emailId,
    'attempt': attempt,
    'nextAttemptAt': nextAttemptAt,
  };

  factory PendingEmail.fromMap(String eventId, Map<String, Object?> m) =>
      PendingEmail(
        eventId: eventId,
        rumor: Nip01EventModel.fromJson(m['rumor'] as Map),
        sender: m['sender'] as String,
        emailId: m['emailId'] as String?,
        attempt: m['attempt'] as int,
        nextAttemptAt: m['nextAttemptAt'] as int,
      );
}
