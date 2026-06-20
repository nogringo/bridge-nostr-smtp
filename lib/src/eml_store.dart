import 'dart:io';

import 'package:path/path.dart' as p;

/// On-disk store of resolved `.eml` files, keyed by gift wrap event id. Once a
/// MIME is fetched it is written here, so phase-B retries (policy check, and
/// later SMTP delivery) reuse it instead of re-fetching from Blossom.
class EmlStore {
  final String _dir;

  EmlStore(this._dir);

  String _path(String giftWrapId) => p.join(_dir, '$giftWrapId.eml');

  Future<void> write(String giftWrapId, String mime) async {
    await Directory(_dir).create(recursive: true);
    await File(_path(giftWrapId)).writeAsString(mime);
  }

  /// The stored MIME, or null if it is not on disk.
  Future<String?> read(String giftWrapId) async {
    final file = File(_path(giftWrapId));
    return await file.exists() ? file.readAsString() : null;
  }

  Future<void> remove(String giftWrapId) async {
    final file = File(_path(giftWrapId));
    if (await file.exists()) await file.delete();
  }
}
