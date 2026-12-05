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
