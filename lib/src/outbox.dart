import 'package:ndk/entities.dart' show Nip65;
import 'package:ndk/ndk.dart';

/// Write relays of [pubkey]'s NIP-65 relay list (kind 10002), read from
/// [indexerRelays]. Empty when no list is found.
Future<List<String>> fetchWriteRelays(
  Ndk ndk,
  String pubkey,
  List<String> indexerRelays, {
  bool cacheRead = true,
}) async {
  final relayList = await _fetchLatest(
    ndk,
    pubkey,
    Nip65.kKind,
    indexerRelays,
    cacheRead: cacheRead,
  );
  if (relayList == null) return [];
  return Nip65.fromEvent(relayList).relays.entries
      .where((relay) => relay.value.isWrite)
      .map((relay) => relay.key)
      .toList();
}

/// Latest [kind] event of [pubkey], read from the write relays of its NIP-65
/// list. Null when it has no NIP-65 list or no such event.
Future<Nip01Event?> fetchFromOutbox(
  Ndk ndk,
  String pubkey,
  int kind,
  List<String> indexerRelays,
) async {
  final outbox = await fetchWriteRelays(ndk, pubkey, indexerRelays);
  // An empty explicit relay list would make ndk fall back to its bootstrap relays.
  if (outbox.isEmpty) return null;
  return _fetchLatest(ndk, pubkey, kind, outbox);
}

Future<Nip01Event?> _fetchLatest(
  Ndk ndk,
  String pubkey,
  int kind,
  List<String> relays, {
  bool cacheRead = true,
}) async {
  final events = await ndk.requests
      .query(
        filter: Filter(authors: [pubkey], kinds: [kind]),
        explicitRelays: relays,
        cacheRead: cacheRead,
      )
      .future;
  if (events.isEmpty) return null;
  return events.reduce((a, b) => a.createdAt >= b.createdAt ? a : b);
}
