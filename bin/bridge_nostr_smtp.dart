import 'package:bridge_nostr_smtp/src/email_mime.dart';
import 'package:dotenv/dotenv.dart';
import 'package:enough_mail_plus/enough_mail.dart';
import 'package:ndk/ndk.dart';
import 'package:ndk/shared/nips/nip01/bip340.dart';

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

  // --- Init NDK ---
  final ndk = Ndk(
    NdkConfig(
      eventVerifier: Bip340EventVerifier(),
      cache: MemCacheManager(),
      bootstrapRelays: relays,
    ),
  );

  // --- Login with the private key (required to decrypt) ---
  ndk.accounts.loginPrivateKey(pubkey: pubkey, privkey: privateKey);

  print('Listening for gift wraps for ${Nip19.encodePubKey(pubkey)} ...');

  // --- Subscribe to gift wraps (kind 1059) addressed to me ---
  final sub = ndk.requests.subscription(
    filter: Filter(kinds: [1059], pTags: [pubkey]),
  );

  sub.stream.listen((event) async {
    try {
      final result = await ndk.giftWrap.fromGiftWrapWithInfo(giftWrap: event);
      final rumor = result.rumor;
      if (!emailKinds.contains(rumor.kind)) return;

      // The authenticated author is the seal pubkey, not rumor.pubKey.
      final sender = result.seal.pubKey;
      final mime = await loadMime(ndk, rumor, sender, pubkey);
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
