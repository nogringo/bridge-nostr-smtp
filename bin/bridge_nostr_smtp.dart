import 'package:dotenv/dotenv.dart';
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

  // Only print gift wraps whose decrypted rumor is one of these kinds.
  const wantedKinds = {1301, 322};

  sub.stream.listen((event) async {
    try {
      final result = await ndk.giftWrap.fromGiftWrapWithInfo(giftWrap: event);
      final rumor = result.rumor;
      if (!wantedKinds.contains(rumor.kind)) return;

      print('\n=== Gift wrap received ===');
      print('author:  ${result.seal.pubKey}');
      print('kind:    ${rumor.kind}');
      print('content: ${rumor.content}');
    } catch (e) {
      print('Failed to decrypt: $e');
    }
  });
}
