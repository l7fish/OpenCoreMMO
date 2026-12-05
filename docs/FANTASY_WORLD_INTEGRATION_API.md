# Fantasy World Integration API

This project is a private HTTP adapter between the Fantasy World Node.js BFF and the OpenCoreMMO PostgreSQL player records.

## Current scope

- Public `GET /health` readiness endpoint.
- Private `GET /internal/v1/players/{fantasyCharacterId}?firebaseUid={uid}` read-only projection.
- Private `POST /internal/v1/players/link` idempotent account/player provisioning operation, called only by the authenticated Fantasy World Node BFF.
- HMAC-SHA256 service authentication for GET and POST with a 60-second timestamp window, nonce replay rejection, exact request-body hashing, and constant-time signature comparison.
- One Firebase UID maps to one OCM account; each Firebase character maps to one OCM player. The API creates both records and the mapping in one PostgreSQL transaction.
- The API stores Fantasy World race/job/appearance/attributes/progression metadata on the link row. OCM vocation remains 0 until an explicit Phase 3 class mapping is designed.
- The browser must never call this API directly. No movement, combat, inventory mutation, or gameplay authority migration is implemented in this milestone.

## Configuration

Set these environment variables on the private API process:

- `OCM_POSTGRESQL_CONNECTION_STRING`: connection string for the same PostgreSQL database used by OpenCoreMMO.
- `FW_OCM_INTEGRATION_SECRET`: random secret with at least 32 UTF-8 bytes. Keep identical only on the Node BFF and this private API; never expose it to Vite/browser variables.
- `ASPNETCORE_URLS`: bind to a private interface, e.g. `http://127.0.0.1:7180` when both services share a host. Do not expose this port to the public internet.

## Database prerequisite

Apply the identity-link and account-map SQL files before enabling provisioning. The Node BFF verifies the Firebase ID token and Firestore character ownership before sending a signed request. The OCM API derives the account identity from the signed Firebase UID; it never accepts a browser-supplied OCM AccountId or PlayerId.

The current OpenCoreMMO EF model normalizes table and column names in `NeoContext.OnModelCreating`: it removes the `Entity` suffix and converts names to `snake_case`. `PlayerEntityConfiguration` explicitly names the player table `Player`, which is normalized to `player`. `AccountEntity` uses the `Accounts` DbSet name as its EF table convention, which is normalized to `accounts`. Its primary key and `PlayerEntity.AccountId` are therefore `id` and `account_id` respectively.

The .NET API uses an Npgsql connection string (`Host=...;Port=...;Database=...;Username=...;Password=...`), which is not directly interchangeable with a libpq `psql` connection string. Use the checked-in PowerShell smoke-test script; it parses the Npgsql string, applies both migrations, builds and starts the API, tests provisioning, and removes its test accounts/players afterward:

```powershell
$env:OCM_POSTGRESQL_CONNECTION_STRING = "Host=127.0.0.1;Port=5432;Database=fantasy_world_test;Username=postgres;Password=your-test-password"
.\scripts\test-fantasy-world-provisioning.ps1
```

The script refuses database names that do not contain `test` or `dev`. Run it only against a disposable database that already has the OpenCoreMMO core schema and seeded `worlds.id = 1`. It does not modify production data.

The SQL creates foreign keys to `accounts(id)` and `player(id)`. The endpoint additionally joins `player.account_id` to `ocm_account_id`, so a link cannot project a player from a different account. Do not insert a mapping based only on browser-provided data. Verify the live schema before applying DDL; never apply it to a production database as part of an application startup.

## Request signing

For both GET and POST requests, calculate:

```text
canonical = METHOD + "\\n" + the escaped path plus query string (URL pathname + search) + "\\n" + UNIX_TIMESTAMP + "\\n" + NONCE + "\\n" + lowercase_hex(SHA256(exact_UTF8_request_body))
signature = lowercase_hex(HMAC_SHA256(secret, UTF8(canonical)))
```

Send `X-FW-Timestamp`, `X-FW-Nonce`, and `X-FW-Signature`. Use a cryptographically random nonce for every request. The API rejects stale timestamps and repeated nonces.

## Build

From repository root:

```powershell
dotnet restore src/FantasyWorld.Integration.Api

dotnet build src/FantasyWorld.Integration.Api --configuration Release
```

The API is an isolated ASP.NET Core process and reads/writes only the narrow OpenCoreMMO account/player columns it needs through parameterized SQL transactions. It does not load the legacy Tibia TCP listeners or return OCM account credentials. OCM's current legacy AccountEntity stores a 20-character password in its existing char(20) field; provisioning generates a cryptographically random service-only password and never returns it to the browser. Do not reuse this credential for a human login.

## Next milestones

1. Add a controlled, audited identity-link provisioning workflow.
2. Add Node.js HMAC client and authenticated BFF projection route (Firebase Admin verifies the ID token first).
3. Add read-only character parity checks against Firestore for one test character.
4. Add server-authoritative movement and gameplay commands only after the OpenCoreMMO runtime command surface is exposed safely.


## Account and player provisioning

The Node BFF calls `POST /internal/v1/players/link` with the Firebase UID, Firestore character ID, name, gender, race, job, level, experience, appearance, attributes, and unspent points. The OCM API accepts only the HMAC-authenticated service request.

- A PostgreSQL transaction and per-Firebase-UID advisory lock make provisioning atomic and safe to retry.
- `fantasy_world_accounts` enforces one OCM account per Firebase UID.
- `fantasy_world_identity_links` enforces one OCM player per Fantasy World character and stores the profile metadata needed for Phase 3.
- OCM `accounts.account_name` and `email_address` are deterministic non-login aliases derived from a SHA-256 hash of the Firebase UID. The password is random and service-only.
- OCM `player.name` is the Fantasy World character name. A global OCM name collision returns HTTP 409; no duplicate player is created.
- OCM `player.vocation` is set to 0. Fantasy World jobs are not mapped to OCM's native vocation IDs in this phase.
- Gender is mapped using the verified OCM enum (female=0, male=1). OCM outfit look types use its default male/female starter look; Fantasy World appearance is preserved in link metadata.
- Initial OCM level and experience are copied from the Firestore character. Six Fantasy World attributes and unspent points are preserved as JSON/metadata on the link.

Do not enable the POST endpoint until both SQL files have been applied to a disposable PostgreSQL database and account/player creation, duplicate retries, name collisions, and transaction rollback have been tested.


## Disposable PostgreSQL smoke test

`scripts/test-fantasy-world-provisioning.ps1` verifies:

1. First signed request creates an OCM account and player.
2. Repeating the same Firebase UID + character ID returns the existing player.
3. A second character under the same Firebase UID reuses the same OCM account.
4. A different Firebase UID cannot claim a globally duplicated OCM player name.
5. A modified HMAC signature is rejected with HTTP 401.

The script applies migrations 001 and 002, restores/builds the .NET 10 API, starts it on loopback port 7181, and cleans up the test player/account rows. It does not exercise the Node BFF or Firebase Admin ownership check; those require the Fantasy World Node test/build and a later Firebase Emulator end-to-end test.
