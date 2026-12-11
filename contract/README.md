# SDK HTTP contract

[openapi.json](openapi.json) is the SDK-only snapshot exported from the backend. It contains native SDK operations, their referenced schemas, and the push envelope delivered outside HTTP. Fixtures: [state](state.example.json), [notification](notification.example.json), [advanced notification](notification.advanced.example.json), [person-message notification](notification.communication.example.json), and [notification with buttons](notification.actions.example.json).

## Protocol

- Registration returns an installation credential and state. Subsequent calls use bearer authentication; mutations use `Idempotency-Key` and association IDs where specified.
- State reads and user writes return a unified snapshot. Tags/email belong to the subscriber; push state belongs to the installation.
- Login sends an external ID and an optional `identityToken`: an ID token from the project's connected sign-in provider (OpenID Connect), or an HS256 JWT signed by the customer's server. Without a valid token the login is unverified: it cannot read or change an existing user's tags, email or events (its push token is still accepted), and projects in required mode reject it with 403. State reports `identityVerification` (`none`, `verified` or `asserted`); SDKs with an identity token provider verify a `none` or `asserted` login with `POST …/verify-identity` without logging in again, and keep writes rejected with `IDENTITY_VERIFICATION_REQUIRED` until then. Logout creates a new anonymous association. Stale-association mutations are rejected.
- Network failures, HTTP 408/429, and server errors retry with backoff. Event retries retain their IDs and original occurrence time.

## Push payloads

FCM uses a data-only message: `data.notification_dev` is the serialized notification fixture. Do not include an FCM `notification` block.

APNs uses `aps.alert` plus a `notification_dev` JSON object. Background alerts can appear before SDK validation; receipt reporting covers SDK-observed messages.

The optional `communication` object supplies the sender's opaque ID, display name,
optional avatar URL, and a stable conversation ID for genuine one-to-one messages.
It is independent of the delivery/association identifiers used for receipt and tap
attribution. Communication notifications use the sender avatar rather than an
`imageUrl` attachment; promotional offers should use ordinary notification images.
The corresponding native SDK release, app capabilities/configuration and rebuilt
app are required before enabling this new presentation.

The optional `actions` array carries 1–4 buttons with localized titles. The SDK
drops malformed buttons (invalid IDs, blank titles, repeated IDs) and keeps the
first 4 without discarding the delivery. A tap is reported once per delivery and
button as an `action` interaction with `actionId`; the backend derives the open for
buttons where `opensApp` is not `false`, so the SDK never also sends `opened` for
a button tap. `UNKNOWN_ACTION` rejections are not retried.

## API generation

Gradle generates internal Kotlin APIs/models from this snapshot; builds need no backend checkout or Node.js. Generated sources are not committed.

Maintainers update backend schemas and generate the backend contract first. From the backend checkout, export to this repository (replace the path):

```sh
pnpm export:sdk /path/to/notification.dev-SDKs/contract/openapi.json
pnpm export:sdk /path/to/notification.dev-SDKs/contract/openapi.json --check
```

Commit the snapshot with matching SDK changes; do not edit it manually. From the SDK repository root:

```sh
./gradlew :core:generateSdkApi
```
