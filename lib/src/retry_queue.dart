import 'package:sembast/sembast.dart';

import 'models/pending_email.dart';

/// Persistent queue of emails to retry, backed by the shared sembast database.
class RetryQueue {
  final Database _db;
  final _store = StoreRef<String, Map<String, Object?>>('pending_emails');

  RetryQueue(this._db);

  /// Add or update [email] in the queue.
  Future<void> save(PendingEmail email) =>
      _store.record(email.eventId).put(_db, email.toMap());

  /// Drop the email for [eventId] (delivered or permanently failed).
  Future<void> remove(String eventId) => _store.record(eventId).delete(_db);

  /// All emails whose next attempt is due at or before [nowEpochSeconds].
  Future<List<PendingEmail>> due(int nowEpochSeconds) async {
    final records = await _store.find(
      _db,
      finder: Finder(
        filter: Filter.lessThanOrEquals('nextAttemptAt', nowEpochSeconds),
      ),
    );
    return records.map((r) => PendingEmail.fromMap(r.key, r.value)).toList();
  }
}
