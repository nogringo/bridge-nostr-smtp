import 'package:bridge_nostr_smtp/src/deletion.dart';
import 'package:ndk/ndk.dart';
import 'package:test/test.dart';

import 'support/bridge.dart';

void main() {
  late Bridge bridge;

  setUp(() async => bridge = await Bridge.start());
  tearDown(() => bridge.close());

  test('is a kind 5 for the gift wrap, signed by the bridge key', () async {
    await deleteGiftWrap(bridge.ndk, 'wrap', [bridge.relay.url]);

    final event = bridge.relay.events.single;
    expect(event['kind'], 5);
    expect(event['pubkey'], bridge.pubkey);
    expect(event['tags'], [
      ['e', 'wrap'],
      ['k', '1059'],
    ]);
    expect(
      await Bip340EventVerifier().verify(Nip01EventModel.fromJson(event)),
      isTrue,
    );
  });
}
