# Decision Protocol

`DECISION_URL` enables an optional HTTP decision step before the bridge sends an
email out over SMTP. After a gift wrap is received and its MIME resolved, the
bridge asks the decision endpoint whether the email may be delivered.

When `DECISION_URL` is not set, every email is allowed.

## Configuration

```sh
DECISION_URL=https://policy.example.com/decision
DECISION_TOKEN=change-me
DECISION_PAYLOAD_MODE=minimal
```

- `DECISION_URL`: optional `http://` or `https://` endpoint.
- `DECISION_TOKEN`: optional bearer token, sent as `Authorization: Bearer <token>`.
- `DECISION_PAYLOAD_MODE`: `minimal`, `summary`, or `full`. Defaults to `minimal`.

## Request

The bridge sends `POST application/json`:

```json
{
  "protocol": "nostr-smtp.decision.v1",
  "mode": "minimal",
  "giftWrapId": "<kind 1059 event id>",
  "nostrSender": "<hex pubkey>",
  "rumor": {
    "id": "<event id>",
    "pubkey": "<rumor pubkey, unsigned and untrusted>",
    "created_at": 1735401600,
    "kind": 1301,
    "tags": [
      ["email-id", "550e8400-e29b-41d4-a716-446655440000"],
      ["mail-from", "alice@nostr.mail"],
      ["rcpt-to", "bob@example.com"]
    ]
  },
  "headers": [
    ["From", "alice@nostr.mail"],
    ["To", "bob@example.com"],
    ["Subject", "Hello"],
    ["Date", "Sat, 28 Dec 2024 12:00:00 +0000"]
  ]
}
```

Always present:

- `giftWrapId`: the wrapping kind 1059 event id (the bridge's dedup key).
- `nostrSender`: the authenticated seal pubkey (hex). Use this for sender
  identity, not `rumor.pubkey`, which is unsigned and forgeable.
- `rumor`: the kind 1301/322 event **without its `content`** field (id, pubkey,
  created_at, kind, tags). The `decryption-key` and `decryption-nonce` tags are
  stripped so the Blossom blob key is never sent to the policy endpoint.
- `headers`: the email MIME headers as ordered `[name, value]` tuples.

Payload modes add the body progressively:

- `minimal`: the fields above (rumor without content + headers).
- `summary`: all `minimal` fields plus the decoded plain-text body in
  `textBody` (no attachments).
- `full`: all `minimal` fields plus the full RFC 2822 MIME as a UTF-8 string in
  `rawMime`.

## Response

A valid response is `200 application/json` with one of these bodies:

```json
{ "decision": "allow" }
```

```json
{
  "decision": "deny",
  "message": "Delivery rejected by recipient policy"
}
```

Decision behavior:

- `allow`: the bridge delivers the email.
- `deny`: the bridge does not deliver. The email is permanently failed and the
  sender receives a DSN with status `failed`; `message` is included as the
  human-readable reason.

Any timeout, network error, non-200 response, invalid JSON, or unknown decision
is treated as a temporary internal error: the bridge does not deliver, the email
is re-queued and retried later (with the existing backoff), and the sender
receives a DSN with status `delayed` noting an internal error. Once the retry
schedule is exhausted, the email is failed.
