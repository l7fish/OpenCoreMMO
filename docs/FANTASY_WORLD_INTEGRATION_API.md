# Fantasy World Integration API

This project is a private HTTP adapter between the Fantasy World Node.js BFF and the OpenCoreMMO PostgreSQL player records.

## Current scope

- Public `GET /health` readiness endpoint.
- Private, read-only `GET /internal/v1/players/{fantasyCharacterId}?firebaseUid={uid}` projection.
- HMAC-SHA256 service authentication with a 60-second timestamp window, nonce replay rejection, and constant-time signature comparison.
- The lookup is constrained by both the verified Firebase UID and Fantasy World character ID through `fantasy_world_identity_links`; the browser must never call this API directly.
- No player creation, state mutation, movement, combat, inventory mutation, or automatic Firestore migration is implemented in this milestone.

## Configuration

Set these environment variables on the private API process:

- `OCM_POSTGRESQL_CONNECTION_STRING`: connection string for the same PostgreSQL database used by OpenCoreMMO.
- `FW_OCM_INTEGRATION_SECRET`: random secret with at least 32 UTF-8 bytes. Keep identical only on the Node BFF and this private API; never expose it to Vite/browser variables.
- `ASPNETCORE_URLS`: bind to a private interface, e.g. `http://127.0.0.1:7180` when both services share a host. Do not expose this port to the public internet.

## Database prerequisite

Before enabling the API, an administrator must provision the identity links after verifying ownership and creating the OCM account/player. The API creates no accounts and cannot self-assign a Firebase UID to an arbitrary OCM player.

```sql
CREATE TABLE IF NOT EXISTS fantasy_world_identity_links (
    firebase_uid varchar(128) NOT NULL,
    fantasy_character_id varchar(128) NOT NULL,
    ocm_account_id integer NOT NULL,
    ocm_player_id integer NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (firebase_uid, fantasy_character_id),
    UNIQUE (ocm_player_id)
);
```

The operator must ensure each `ocm_player_id` belongs to `ocm_account_id`. The endpoint repeats this ownership constraint in its join. Do not insert a mapping based only on browser-provided data.

## Request signing

For GET requests, calculate:

```text
canonical = METHOD + "\n" + the escaped path plus query string (URL pathname + search) + "\n" + UNIX_TIMESTAMP + "\n" + NONCE + "\n" + lowercase_hex(SHA256(empty_body))
signature = lowercase_hex(HMAC_SHA256(secret, UTF8(canonical)))
```

Send `X-FW-Timestamp`, `X-FW-Nonce`, and `X-FW-Signature`. Use a cryptographically random nonce for every request. The API rejects stale timestamps and repeated nonces.

## Build

From repository root:

```powershell
dotnet restore src/FantasyWorld.Integration.Api

dotnet build src/FantasyWorld.Integration.Api --configuration Release
```

This project references the existing `NeoServer.Data` project to share the canonical OpenCoreMMO entity/data model, but its first endpoint uses a narrow parameterized SQL projection to avoid exposing EF entities or account credentials.

## Next milestones

1. Add a controlled, audited identity-link provisioning workflow.
2. Add Node.js HMAC client and authenticated BFF projection route (Firebase Admin verifies the ID token first).
3. Add read-only character parity checks against Firestore for one test character.
4. Add server-authoritative movement and gameplay commands only after the OpenCoreMMO runtime command surface is exposed safely.
