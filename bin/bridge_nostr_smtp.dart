import 'dart:io';

import 'package:bridge_nostr_smtp/src/decision.dart';
import 'package:bridge_nostr_smtp/src/delivery.dart';
import 'package:bridge_nostr_smtp/src/eml_store.dart';
import 'package:bridge_nostr_smtp/src/logging.dart';
import 'package:bridge_nostr_smtp/src/outbox.dart';
import 'package:bridge_nostr_smtp/src/receipt.dart';
import 'package:bridge_nostr_smtp/src/retry_queue.dart';
import 'package:bridge_nostr_smtp/src/seen_store.dart';
import 'package:bridge_nostr_smtp/src/smtp_sender.dart';
import 'package:dotenv/dotenv.dart';
import 'package:ndk/ndk.dart';
import 'package:ndk/shared/nips/nip01/bip340.dart';
import 'package:sembast/sembast_io.dart' as sembast;

void main(List<String> arguments) async {
  // --- Load private key from .env (NSEC=nsec1... or hex) ---
  final env = DotEnv(includePlatformEnvironment: true)..load();
  setupLogging(env['LOG_LEVEL']);
  final keyInput = env['NSEC'];
  if (keyInput == null || keyInput.isEmpty) {
    log.severe('Missing NSEC in .env');
    return;
  }

  final privateKey = Nip19.isPrivateKey(keyInput)
      ? Nip19.decode(keyInput)
      : keyInput;
  final pubkey = Bip340.getPublicKey(privateKey);

  // --- Indexer relays, where NIP-65 relay lists (kind 10002) are read ---
  final indexerRelays =
      (env['INDEXER_RELAYS'] ??
              'wss://purplepag.es,wss://user.kindpag.es,wss://indexer.coracle.social')
          .split(',')
          .map((r) => r.trim())
          .where((r) => r.isNotEmpty)
          .toList();
  if (indexerRelays.isEmpty) {
    log.severe('INDEXER_RELAYS is empty');
    return;
  }

  // --- Freshness window: drop gift wraps older than this. Kept generous
  // because NIP-59 backdates the wrap created_at by up to ~2 days. ---
  final maxAge = Duration(
    days: int.tryParse(env['MAX_GIFTWRAP_AGE_DAYS'] ?? '') ?? 4,
  );

  // --- SMTP smarthost (required: the bridge has nothing to do without it) ---
  final smtpHost = env['SMTP_HOST'] ?? '';
  if (smtpHost.isEmpty) {
    log.severe('Missing SMTP_HOST in .env');
    return;
  }
  final smtpUser = env['SMTP_USERNAME'];
  final smtpPass = env['SMTP_PASSWORD'];
  final smtp = SmtpSender(
    host: smtpHost,
    port: int.tryParse(env['SMTP_PORT'] ?? '') ?? 587,
    secure: (env['SMTP_SECURE'] ?? '').toLowerCase() == 'true',
    username: (smtpUser ?? '').isEmpty ? null : smtpUser,
    password: (smtpPass ?? '').isEmpty ? null : smtpPass,
    clientDomain: env['SMTP_CLIENT_DOMAIN'] ?? 'localhost',
  );

  // --- Open the shared sembast database (ndk cache + dedup + retry queue) ---
  final db = await sembast.databaseFactoryIo.openDatabase(
    env['DB_PATH'] ?? 'bridge.db',
  );

  // --- Init NDK with a persistent sembast cache ---
  final ndk = Ndk(
    NdkConfig(
      eventVerifier: Bip340EventVerifier(),
      cache: SembastCacheManager(db),
      // Every request names its relays; [] also keeps ndk off its defaults.
      bootstrapRelays: [],
    ),
  );

  // --- Login with the private key (required to decrypt) ---
  ndk.accounts.loginPrivateKey(pubkey: pubkey, privkey: privateKey);

  // --- Inbox relays: senders deliver to our NIP-17 DM relays (kind 10050),
  // read from our NIP-65 outbox (kind 10002) found on the indexer relays ---
  final outboxRelays = await fetchWriteRelays(
    ndk,
    pubkey,
    indexerRelays,
    cacheRead: false,
  );
  if (outboxRelays.isEmpty) {
    log.severe('No NIP-65 write relays published for this key');
    await db.close();
    exit(1);
  }
  final inboxRelays = await ndk.userRelayLists.getDmRelays(
    pubkey,
    forceRefresh: true,
    discoveryRelays: outboxRelays,
  );
  if (inboxRelays == null || inboxRelays.isEmpty) {
    log.severe('No kind 10050 DM relay list published for this key');
    await db.close();
    exit(1);
  }

  // --- Dedup so each gift wrap is handled at most once ---
  final seen = SeenStore(db);
  // --- Persistent queue for emails awaiting another delivery attempt ---
  final queue = RetryQueue(db);
  // --- On-disk store of resolved .eml files (reused by phase-B retries) ---
  final eml = EmlStore(env['EML_DIR'] ?? 'eml');
  // --- Optional policy check before sending an email out ---
  final decider = Decider(
    url: env['DECISION_URL'],
    token: env['DECISION_TOKEN'],
    mode: decisionModeFromString(env['DECISION_PAYLOAD_MODE']),
  );

  // --- Drain due retries periodically (resumes after a restart) ---
  startRetryLoop(
    ndk,
    decider,
    smtp,
    queue,
    eml,
    pubkey,
    inboxRelays,
    indexerRelays,
  );

  log.info(
    'Listening for gift wraps for ${Nip19.encodePubKey(pubkey)} '
    'on ${inboxRelays.join(', ')}, SMTP smarthost $smtpHost',
  );

  // --- Subscribe to gift wraps (kind 1059) addressed to me ---
  // `since` lets relays drop the old backlog; the per-event check in
  // handleGiftWrap also catches anything older over a long-running process.
  final sub = ndk.requests.subscription(
    filter: Filter(
      kinds: [1059],
      pTags: [pubkey],
      since: DateTime.now().millisecondsSinceEpoch ~/ 1000 - maxAge.inSeconds,
    ),
    explicitRelays: inboxRelays,
    // DM relays commonly gate kind 1059 reads behind NIP-42 AUTH.
    auth: AuthPolicy.allow(ndk.accounts.getLoggedAccount()!),
  );

  sub.stream.listen(
    (event) => handleGiftWrap(
      event,
      ndk: ndk,
      seen: seen,
      decider: decider,
      smtp: smtp,
      queue: queue,
      eml: eml,
      recipientPubkey: pubkey,
      inboxRelays: inboxRelays,
      indexerRelays: indexerRelays,
      maxAge: maxAge,
    ),
  );
}
