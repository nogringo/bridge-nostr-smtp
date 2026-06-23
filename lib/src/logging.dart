import 'package:logging/logging.dart';
import 'package:ndk/ndk.dart' as ndk;

/// The bridge's application logger. Every line in `docker compose logs` that
/// the bridge emits itself goes through here.
final log = Logger('bridge');

/// Wire up log output once, at startup.
///
/// [level] is a level name from the `LOG_LEVEL` env var (`INFO`, `FINE`,
/// `WARNING`, ... or the friendlier `DEBUG`/`WARN`/`ERROR` aliases); unknown or
/// empty values fall back to INFO. ndk keeps its own logger, so it is muted to
/// warnings and above to keep the bridge's own lines readable.
void setupLogging([String? level]) {
  Logger.root.level = _parseLevel(level);
  Logger.root.onRecord.listen((record) {
    final time = record.time.toIso8601String().substring(11, 19); // HH:MM:SS
    final line = StringBuffer(
      '${record.level.name.padRight(7)} $time ${record.loggerName}  '
      '${record.message}',
    );
    if (record.error != null) line.write(' | ${record.error}');
    print(line);
  });

  // ndk is chatty on its own logger; keep only its warnings and above.
  ndk.Logger.setLogLevel(ndk.Logger.logLevels.warning);
}

/// First 8 hex chars of an event/pubkey id, enough to follow one email across
/// log lines without dumping the full 64-char hex.
String shortId(String id) => id.length > 8 ? id.substring(0, 8) : id;

const _aliases = {
  'TRACE': 'FINEST',
  'DEBUG': 'FINE',
  'WARN': 'WARNING',
  'ERROR': 'SEVERE',
};

Level _parseLevel(String? name) {
  if (name == null || name.trim().isEmpty) return Level.INFO;
  final wanted = name.trim().toUpperCase();
  final resolved = _aliases[wanted] ?? wanted;
  return Level.LEVELS.firstWhere(
    (l) => l.name == resolved,
    orElse: () => Level.INFO,
  );
}
