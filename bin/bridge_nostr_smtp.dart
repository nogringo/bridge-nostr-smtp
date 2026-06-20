import 'package:bridge_nostr_smtp/src/dsn.dart';
import 'package:bridge_nostr_smtp/src/email_mime.dart';
import 'package:bridge_nostr_smtp/src/seen_store.dart';
import 'package:dotenv/dotenv.dart';
import 'package:enough_mail_plus/enough_mail.dart';
import 'package:ndk/ndk.dart';
import 'package:ndk/shared/nips/nip01/bip340.dart';
import 'package:sembast/sembast_io.dart' as sembast;

void main(List<String> arguments) async {
  // --- Load private key from .env (NSEC=nsec1... or hex) ---
  final env = DotEnv(includePlatformEnvironment: true)..load();
  final keyInput = env['NSEC'];
  if (keyInput == null || keyInput.isEmpty) {
    print('Missing NSEC in .env');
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
    print('Missing RELAYS in .env');
    return;
  }

  // --- Open the shared sembast database (ndk cache + dedup) ---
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

  print('Listening for gift wraps for ${Nip19.encodePubKey(pubkey)} ...');

  // --- Subscribe to gift wraps (kind 1059) addressed to me ---
  final sub = ndk.requests.subscription(
    filter: Filter(kinds: [1059], pTags: [pubkey]),
  );

  sub.stream.listen((event) async {
    // Skip gift wraps already handled (relay redelivery or a previous run).
    if (!await seen.reserve(event.id)) return;

    try {
      final result = await ndk.giftWrap.fromGiftWrapWithInfo(giftWrap: event);
      final rumor = result.rumor;
      if (!emailKinds.contains(rumor.kind)) return;

      // The authenticated author is the seal pubkey, not rumor.pubKey.
      final sender = result.seal.pubKey;

      // ACK receipt first: fetching the MIME may hit Blossom over the network.
      final emailId = rumor.getFirstTag('email-id');
      if (emailId != null) {
        await sendDsn(
          ndk,
          emailId: emailId,
          senderPubkey: sender,
          status: 'queued',
          details: 'Email received by the bridge, queued for delivery',
        );
        print('DSN sent (queued) for email-id $emailId');
      }

      final String mime;
      try {
        mime = await loadMime(ndk, rumor, sender, pubkey);
      } on PermanentMimeError catch (e) {
        // Malformed/undecryptable email: it will never be recoverable.
        if (emailId != null) {
          await sendDsn(
            ndk,
            emailId: emailId,
            senderPubkey: sender,
            status: 'failed',
            details: 'Email content is unrecoverable: $e',
          );
          print('DSN sent (failed) for email-id $emailId: $e');
        }
        return;
      } catch (e) {
        // Blob not retrievable yet (still uploading/propagating): temporary.
        if (emailId != null) {
          await sendDsn(
            ndk,
            emailId: emailId,
            senderPubkey: sender,
            status: 'delayed',
            details: 'Could not retrieve email content yet: $e',
          );
          print('DSN sent (delayed) for email-id $emailId: $e');
        }
        return;
      }

      final email = MimeMessage.parseFromText(mime);
      final body =
          email.decodeTextPlainPart() ??
          email.decodeTextHtmlPart() ??
          '(no text part)';

      print('\n=== Email received ===');
      print('author:  $sender');
      print('from:    ${email.from?.join(', ') ?? '-'}');
      print('to:      ${email.to?.join(', ') ?? '-'}');
      print('subject: ${email.decodeSubject() ?? '-'}');
      print('body:\n$body');
    } catch (e) {
      print('Failed to handle gift wrap: $e');
    }
  });
}
