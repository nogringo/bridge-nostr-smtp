import 'package:sembast/sembast.dart';

/// Persistent dedup of already-handled gift wraps, so the bridge never
/// processes the same event twice across relay redelivery or restarts.
///
/// Backed by the same sembast database as ndk's cache, in its own store.
class SeenStore {
  final Database _db;
  final _store = StoreRef<String, int>('seen_events');
  final _session = <String>{};

  SeenStore(this._db);

  /// Reserve [id] for processing. Returns true if it is newly reserved, or
  /// false if it was already handled (this run or a previous one).
  ///
  /// The in-memory set guards concurrent duplicates within a session (its add
  /// is synchronous, so two events sharing an id cannot both pass), while the
  /// persisted record guards against reprocessing after a restart.
  Future<bool> reserve(String id) async {
    if (!_session.add(id)) return false;
    if (await _store.record(id).exists(_db)) return false;
    await _store
        .record(id)
        .put(_db, DateTime.now().millisecondsSinceEpoch ~/ 1000);
    return true;
  }
}
