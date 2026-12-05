

## 2026-12-05 — Schema audit correction

- Inspected `NeoContext.OnModelCreating`, `PlayerEntityConfiguration`, and `AccountEntityConfiguration`. The OCM model explicitly maps the tables as singular `player` and `account` (then snake_case naming is applied); corrected the integration SQL joins/FKs from plural table names to singular canonical names.
- Removed the unused `NeoServer.Data` ProjectReference from the isolated API project. API only requires Npgsql and should not load/compile the full legacy server data stack.
- Fantasy World PR #119 CI and Social Emulator Integration were reported failed on the current PR head. Workflow log retrieval returned a GitHub artifact 404, so exact failing step is not verified. Do not merge until CI is rerun and green.
# OpenCoreMMO — AI Handoff

## Current integration context

The repository is the user's fork of OpenCoreMMO and is designated as the authoritative MMORPG game core for Fantasy World.

- Upstream: https://github.com/OpenCoreMMO/OpenCoreMMO
- Fork: https://github.com/l7fish/OpenCoreMMO
- Integration architecture documentation: `docs/FANTASY_WORLD_INTEGRATION.md`
- Private API implementation PR: https://github.com/l7fish/OpenCoreMMO/pull/2
- Current implementation branch: `feat/fantasy-world-integration-api`
- Base branch: `develop`

## Phase 1 implementation status

- Added a separate .NET 10 ASP.NET Core project at `src/FantasyWorld.Integration.Api`.
- Added HMAC-SHA256 authentication for internal GET requests, 60-second timestamp tolerance, one-time nonce tracking and constant-time signature comparison.
- Added read-only player projection endpoint:
  `GET /internal/v1/players/{fantasyCharacterId}?firebaseUid={firebaseUid}`.
- Added SQL schema script `src/FantasyWorld.Integration.Api/sql/001_identity_links.sql`.
- Added setup documentation: `docs/FANTASY_WORLD_INTEGRATION_API.md`.

## Security and ownership rules

- Browser must never call this API directly.
- Node BFF verifies Firebase ID token with Firebase Admin and derives UID from the verified token.
- Node BFF calls this API using server-only HMAC secret; never expose secret to Vite/browser.
- Mapping row links Firebase UID + Fantasy World Firestore character ID to OCM AccountId + PlayerId.
- Projection query joins the mapped PlayerId and AccountId; no password fields are returned.
- API is read-only; it cannot provision accounts or self-assign mappings.
- Bind API to loopback/private interface and firewall it from public access.

## Not yet implemented

- No Firebase/OCM account provisioning or mapping workflow.
- No automatic Firestore migration.
- No Node worldPresence replacement.
- No movement, combat, inventory, quest or progression command bridge.
- No production PostgreSQL provisioning or database cutover.
- No .NET restore/build/test has been run in this environment.

## Next tasks

1. Run .NET 10 restore/build and fix any compile/runtime issues.
2. Verify PostgreSQL schema/table names against a real OCM database and apply the identity-link SQL.
3. Provision one test OCM Account/Player and create a manually audited identity link.
4. Configure the Fantasy World Node BFF HMAC client and call the read-only projection endpoint.
5. Compare the OCM projection with the matching Firestore test character.
6. Only after successful parity checks, design account/player provisioning and authoritative movement/combat command APIs.

## Important compatibility

OpenCoreMMO is a Tibia 8.60 TCP server. Ports 7171/7172 are legacy game protocol ports and are not browser endpoints. Fantasy World remains React + Node/Socket.IO; the browser communicates only with its BFF.


## Database naming verification correction (2026-12-05)

The EF model naming rule was verified from `NeoContext.OnModelCreating` and `StringExtensions`: all model table names have the `Entity` suffix removed and are converted to snake_case; every property column is also converted to snake_case. `PlayerEntityConfiguration` explicitly starts from `Player`, resulting in `player`. `AccountEntity` has no explicit `ToTable`; its `Accounts` DbSet convention name is normalized to `accounts`. The identity-link DDL therefore references `accounts(id)` and `player(id)`. The previous handoff note claiming a possible PascalCase mismatch was incorrect and is superseded by this verified mapping.

Still required before enabling the API: .NET 10 restore/build, and PostgreSQL integration verification against a disposable database created from the actual OCM schema. Do not apply the identity-link DDL to production as a test.


## 2026-12-05 — Phase 2 Firebase identity and OCM player provisioning

- Added signed POST `/internal/v1/players/link` to the private integration API.
- HMAC now signs the exact request-body SHA-256 hash for GET/POST. Middleware caps request bodies at 16 KiB and keeps timestamp, nonce replay and constant-time signature checks.
- Provisioning creates one OCM account per Firebase UID and one OCM player per Fantasy World character inside one PostgreSQL transaction.
- Added advisory transaction lock per Firebase UID and idempotent existing-link lookup.
- Added migration 002 with `fantasy_world_accounts`, composite Firebase/account FK, and retained Fantasy World profile metadata on character links.
- Generated OCM account credentials are random, service-only, never returned to the browser. OCM legacy account password remains a char(20) field; do not treat this credential as a human login password.
- OCM vocation remains 0 until Phase 3 defines a correct Fantasy World-to-OCM class model. No database DDL was applied and no player data was changed.
- .NET build and PostgreSQL integration tests remain required before deployment.


## Phase 2 merge confirmation — 2026-12-05

- OpenCoreMMO PR #3 merged into `develop`: `e3743c201ce6df44414974f86da4b3633d64ec6d`.
- The merged API adds signed POST `/internal/v1/players/link`, exact-body HMAC verification, 16 KiB body cap, per-Firebase-UID advisory transaction locking, idempotent account/player provisioning and SQL migration 002.
- Fantasy World PR #127 merged into `main`: `c9cbe32af3f33e79088211e8d097c1f18e85818d`; it adds the authenticated BFF endpoint and character-selection link action.
- GitHub Actions did not produce a usable build/test result for this change: no OCM workflow run was returned, and Fantasy World jobs repeatedly failed before creating any steps.
- No PostgreSQL DDL was applied and no real OCM account/player was created. Do not enable provisioning against live player data before disposable PostgreSQL verification and .NET/PNPM builds.


## Phase 2 disposable PostgreSQL verification harness

- Added `scripts/test-fantasy-world-provisioning.ps1` on the follow-up test branch.
- The script accepts the API's Npgsql connection string, but deliberately refuses databases whose name does not contain `test` or `dev`.
- It applies migrations 001/002, restores/builds the .NET 10 API, starts it on loopback, and exercises first create, retry idempotency, second character account reuse, global name collision, and invalid HMAC rejection.
- It cleans up generated test player/account records in its `finally` block.
- The script requires the pre-existing OCM schema and seeded world id 1. It does not test Firebase Admin/Node BFF ownership checks; those remain a separate Firebase Emulator end-to-end gate.
- Added a Windows GitHub Actions PowerShell parser check. Runtime execution against PostgreSQL still requires a disposable database.


## Phase 2 verification harness merge — 2026-12-05

- PR #4 merged into `develop`: `11d8642d6569451549d9ae3c499a44fb250c8508`.
- Added `scripts/test-fantasy-world-provisioning.ps1`: guarded disposable-database migrations, .NET restore/build, local API startup, first create, retry idempotency, second-character account reuse, duplicate-name transaction rollback and invalid-HMAC rejection.
- Added Windows PowerShell syntax validation to the OCM workflow.
- Runtime smoke test not yet executed; no PostgreSQL server or .NET 10 SDK is available in this execution environment.
