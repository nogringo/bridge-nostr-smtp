import 'package:ndk/ndk.dart';

/// Ask [relays] to delete the gift wrap [giftWrapId] (kind 5).
///
/// Signed with the bridge key, which is the wrap's `p` tag: NIP-59 has relays
/// honor that in place of the (random) wrap signer.
Future<void> deleteGiftWrap(
  Ndk ndk,
  String giftWrapId,
  List<String> relays,
) async {
  final deletion = Nip01Event(
    pubKey: ndk.accounts.getPublicKey()!,
    kind: 5,
    tags: [
      ['e', giftWrapId],
      ['k', '1059'],
    ],
    content: '',
  );
  await ndk.broadcast
      .broadcast(nostrEvent: deletion, specificRelays: relays)
      .broadcastDoneFuture;
}
