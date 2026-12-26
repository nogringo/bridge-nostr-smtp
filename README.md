# bridge-nostr-smtp

> [!IMPORTANT]
> This project is no longer maintained. It is replaced by [nostr-mail-server](https://github.com/nogringo/nostr-mail-server), a single server that receives and sends email for your domains over Nostr. To run your own, follow the [self-hosting guide](https://nostrmail.org/self-host/).

A bridge that delivers [nostr-mail](https://github.com/nogringo/nostr-mail)
emails to the legacy email world over SMTP.

It listens for NIP-59 gift-wrapped emails (kind 1301/322) addressed to its key,
resolves the RFC 2822 MIME (inline or from Blossom), optionally asks a policy
endpoint whether delivery is allowed, hands the message to a configured SMTP
smarthost, and reports the outcome back to the sender as a Delivery Status
Notification (kind 7679).

## How it works

For each incoming gift wrap:

1. **Filter** out wraps older than the freshness window and ones already
   handled (persistent dedup), then unwrap and authenticate the sender via the
   seal pubkey.
2. **Gate**: only emails carrying `mail-from` / `rcpt-to` (bridge-bound) are
   processed; a plain nostr DM is skipped.
3. **ACK** the sender with a `queued` DSN.
4. **Resolve** the MIME (inline content, or an AES-GCM encrypted blob fetched
   from Blossom) and store the `.eml` on disk.
5. **Decide** (optional): ask `DECISION_URL` whether the email may be sent
   (see [docs/DecisionProtocol.md](docs/DecisionProtocol.md)).
6. **Deliver** over the SMTP smarthost and send a `delivered` / `failed` DSN.
7. **Clean up**: once an email is delivered or permanently failed, drop its
   `.eml` and ask the DM relays to delete its gift wrap (a kind 5 signed by the
   bridge key, which NIP-59 relays honor for the wrap's `p` tag).

Temporary failures (blob not available yet, policy endpoint down, SMTP 4xx) are
re-queued with backoff in a persistent queue, so retries survive a restart.

## Quick start (Docker)

```sh
cp .env.example .env   # fill in NSEC, SMTP_*, ...
docker compose up -d
```

The image is published to `ghcr.io/nogringo/bridge-nostr-smtp`. State (the
sembast database and resolved `.eml` files) is persisted in the `bridge-data`
volume.

## Configuration

All configuration is read from `.env` (or the container environment). See
[.env.example](.env.example).

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `NSEC` | yes | | Bridge private key (`nsec1...` or hex). |
| `INDEXER_RELAYS` | no | `wss://purplepag.es,wss://user.kindpag.es,wss://indexer.coracle.social` | Comma-separated indexer relays where NIP-65 relay lists (kind 10002) are read. Other lists are then read from each user's NIP-65 write relays: the bridge's kind 10050 DM relays (where gift wraps are read) and the Blossom server lists (kind 10063). The bridge exits if its key has no NIP-65 write relays or no DM relays. |
| `SMTP_HOST` | yes | | SMTP smarthost; the bridge exits without it. |
| `SMTP_PORT` | no | `587` | SMTP port. |
| `SMTP_SECURE` | no | `false` | `true` for implicit TLS (e.g. 465); otherwise STARTTLS. |
| `SMTP_USERNAME` | no | | SMTP auth user (LOGIN). |
| `SMTP_PASSWORD` | no | | SMTP auth password. |
| `SMTP_CLIENT_DOMAIN` | no | `localhost` | Hostname announced in EHLO. |
| `MAX_GIFTWRAP_AGE_DAYS` | no | `4` | Drop gift wraps older than this. |
| `DECISION_URL` | no | | Optional policy endpoint; when unset every email is allowed. |
| `DECISION_TOKEN` | no | | Bearer token for the policy endpoint. |
| `DECISION_PAYLOAD_MODE` | no | `minimal` | `minimal`, `summary`, or `full`. |
| `DB_PATH` | no | `bridge.db` | sembast database path. |
| `EML_DIR` | no | `eml` | Directory for resolved `.eml` files. |

## Running from source

Requires the Dart SDK (`^3.12.1`).

```sh
dart pub get
cp .env.example .env   # fill it in
dart run bin/bridge_nostr_smtp.dart
```
