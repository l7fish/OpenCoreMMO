# OpenCoreMMO Integration Development Log

## 2026-12-05 — Phase 1 private API foundation

- Added a separate ASP.NET Core .NET 10 project in `src/FantasyWorld.Integration.Api`.
- Added HMAC-SHA256 signed internal GET requests with timestamp and nonce replay checks.
- Added read-only player projection endpoint using Firebase UID + Fantasy World character ID mapping to OCM AccountId + PlayerId.
- Added identity-link SQL schema with foreign keys to OCM `accounts` and `players`.
- Added setup/signing documentation.
- Opened PR #2: https://github.com/l7fish/OpenCoreMMO/pull/2 (open, not merged at log creation).
- No OCM runtime gameplay code or legacy login handler was changed.
- No identity links or player data have been created/migrated.
- No .NET build/test was run; Windows/.NET 10 validation is required before merge.


## 2026-12-05 — OCM database schema verification and correction

- Inspected OCM `NeoContext.OnModelCreating`, `PlayerEntityConfiguration`, `AccountEntityConfiguration`, and `StringExtensions`. Confirmed explicit table mappings `Player` and `Account`, normalized by model convention to PostgreSQL tables `player` and `account`; properties are snake_case.
- Corrected integration player query to join `player`, and identity mapping foreign keys to `account(id)` and `player(id)`.
- Removed unused `NeoServer.Data` project reference from standalone Integration API project to isolate it from the full legacy runtime.
- Fantasy World PR #119's CI and Social Emulator Integration checks were failed on observed head SHA; workflow log endpoint returned BlobNotFound 404, exact failing step unknown. Re-run checks before merge.


## 2026-12-05 — Corrected EF table-name verification

- Re-read `NeoContext.OnModelCreating`, `StringExtensions.ToSnakeCase`, `PlayerEntityConfiguration`, `AccountEntityConfiguration`, and both entity classes.
- Corrected the previous entry: `AccountEntity` has no explicit `ToTable`; EF uses the `Accounts` DbSet name, then OCM normalizes it to `accounts`. `PlayerEntityConfiguration` maps `Player`, normalized to `player`.
- Confirmed `PlayerEntity.Experience` exists and the global convention maps it to `experience`.
- Fixed `001_identity_links.sql` to reference `accounts(id)` rather than `account(id)`; the player FK remains `player(id)`.
- Updated the integration API setup document to explain the actual EF mapping.
- No database was connected and no DDL was applied. .NET restore/build and PostgreSQL integration tests remain unrun because the current execution environment has no .NET SDK or PostgreSQL test instance.


## 2026-12-05 — Phase 2 OCM account/player provisioning

- Implemented signed POST endpoint and HMAC body verification.
- Added transaction-safe idempotent provisioning for account/player and Firebase identity link.
- Added SQL migration 002 and profile metadata columns.
- No build/test/database execution in this environment. Production database remains untouched.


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
