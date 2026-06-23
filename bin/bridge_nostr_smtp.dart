import 'package:bridge_nostr_smtp/src/decision.dart';
import 'package:bridge_nostr_smtp/src/delivery.dart';
import 'package:bridge_nostr_smtp/src/dsn.dart';
import 'package:bridge_nostr_smtp/src/eml_store.dart';
import 'package:bridge_nostr_smtp/src/email_mime.dart';
import 'package:bridge_nostr_smtp/src/logging.dart';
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

  // --- Load bootstrap relays from .env (comma-separated) ---
  final relays = (env['RELAYS'] ?? '')
      .split(',')
      .map((r) => r.trim())
      .where((r) => r.isNotEmpty)
      .toList();
  if (relays.isEmpty) {
    log.severe('Missing RELAYS in .env');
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
      bootstrapRelays: relays,
    ),
  );

  // --- Login with the private key (required to decrypt) ---
  ndk.accounts.loginPrivateKey(pubkey: pubkey, privkey: privateKey);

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
  startRetryLoop(ndk, decider, smtp, queue, eml, pubkey);

  log.info(
    'Listening for gift wraps for ${Nip19.encodePubKey(pubkey)} '
    'via ${relays.length} relay(s), SMTP smarthost $smtpHost',
  );

  // --- Subscribe to gift wraps (kind 1059) addressed to me ---
  // `since` lets relays drop the old backlog; the per-event check below also
  // catches anything older over a long-running process.
  final sub = ndk.requests.subscription(
    filter: Filter(
      kinds: [1059],
      pTags: [pubkey],
      since: DateTime.now().millisecondsSinceEpoch ~/ 1000 - maxAge.inSeconds,
    ),
  );

  sub.stream.listen((event) async {
    // Drop gift wraps older than the freshness window. created_at is readable
    // without decrypting, so this is instant; no DSN since the email-id is only
    // available after unwrapping.
    final cutoff =
        DateTime.now().millisecondsSinceEpoch ~/ 1000 - maxAge.inSeconds;
    if (event.createdAt < cutoff) return;

    // Skip gift wraps already handled (relay redelivery or a previous run).
    if (!await seen.reserve(event.id)) return;

    try {
      final result = await ndk.giftWrap.fromGiftWrapWithInfo(giftWrap: event);
      final rumor = result.rumor;
      if (!emailKinds.contains(rumor.kind)) return;

      // The authenticated author is the seal pubkey, not rumor.pubKey.
      final sender = result.seal.pubKey;

      // Bridge-bound emails only: they must carry SMTP routing. A rumor
      // without it is a regular nostr DM, not for the bridge, so skip it
      // before any ACK, Blossom fetch, or policy call.
      if (rumor.getFirstTag('mail-from') == null ||
          rumor.getTags('rcpt-to').isEmpty) {
        return;
      }

      // ACK receipt before fetching the MIME (which may hit Blossom).
      final emailId = rumor.getFirstTag('email-id');
      log.info(
        'email ${shortId(event.id)} received (kind ${rumor.kind}, '
        'id ${emailId ?? 'none'}) from ${shortId(sender)} '
        'to ${rumor.getTags('rcpt-to').join(', ')}',
      );
      if (emailId != null) {
        await sendDsn(
          ndk,
          emailId: emailId,
          senderPubkey: sender,
          status: 'queued',
          details: 'Email received by the bridge, queued for delivery',
        );
        log.fine('DSN queued sent for email-id $emailId');
      }

      await deliverEmail(
        ndk: ndk,
        decider: decider,
        smtp: smtp,
        queue: queue,
        eml: eml,
        eventId: event.id,
        rumor: rumor,
        sender: sender,
        emailId: emailId,
        recipientPubkey: pubkey,
        attempt: 0,
        hasEml: false,
      );
    } catch (e) {
      log.warning('failed to handle gift wrap ${shortId(event.id)}', e);
    }
  });
}
