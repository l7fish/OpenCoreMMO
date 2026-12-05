# Fantasy World Integration (l7fish fork)

Status: integration foundation / design only. No production identity bridge or browser gateway is implemented yet.

## Repository relationship

- Upstream: https://github.com/OpenCoreMMO/OpenCoreMMO
- Maintainer fork: https://github.com/l7fish/OpenCoreMMO
- Integration branch: `feat/fantasy-world-integration`
- Base branch: `develop`
- Runtime target: .NET 10 (confirmed by `AGENTS.md` and `src/Standalone/NeoServer.Server.Standalone.csproj`).
- License: GNU GPL v3. Preserve upstream notices and comply with GPLv3 when conveying modified/combined covered works.

Keep upstream changes mergeable: isolate Fantasy World integration code in a separate project/namespace, avoid unrelated core edits, and regularly merge upstream `develop` into this fork's integration branch after review.

## Product context

Fantasy World is a browser MMORPG product with:
- React + TypeScript frontend.
- Node.js / Express BFF and Socket.IO browser realtime gateway.
- Firebase Authentication (Google sign-in) and Firestore account/social data.
- Existing Fantasy World character schema, classes/races/appearance and social product semantics.

OpenCoreMMO is a .NET 10 MMORPG server emulator targeting Tibia 8.60 login/game protocol and OTClient-family clients. Its standalone app starts through `ServerBootstrap.StartAsync`; default protocol ports are 7171/7172. Its `AccountEntity` contains AccountName, EmailAddress, Password and Players; `PlayerEntity` contains classic OCM fields including Health/Mana/Experience/Level/Vocation/LookType/position/inventory and world relations. Its current `AccountRepository.GetAccount` and `GetPlayer` query the OCM account password as part of credential-based login. Do not pass Firebase tokens as OCM passwords or expose this credential repository to the web client.

## Non-negotiable architecture

1. OCM is the sole authority for game state after each character is migrated: world position, online game session, HP/MP, experience, level, vocation, combat, monsters, items, inventory, equipment, drops, currency and trade.
2. Fantasy World remains the web product shell: Google/Firebase identity, React UI and art, Node BFF/Socket.IO, friends, DMs, social chat, moderation, forums and product administration.
3. Browser never connects directly to OCM's legacy Tibia TCP ports 7171/7172. Browser only talks to the authenticated Fantasy World BFF.
4. Node must never independently calculate or persist authoritative game outcomes for an OCM-migrated character.
5. Firestore character documents are migration sources and product metadata until each character has been reconciled. Never bulk-delete or overwrite them during the first integration stage.

## Planned service topology

```
Browser (React)
  | HTTPS + Socket.IO, Firebase ID token
  v
Fantasy World Node BFF
  | verify Firebase ID token with Firebase Admin
  | authorize Firebase UID owns external character ID
  | issue short-lived signed internal assertion (audience, expiry, jti)
  v
OpenCoreMMO Integration API (new private ASP.NET Core service; proposed)
  | validate signature / audience / expiry / replay / external identity mapping
  | invoke OCM application/domain services
  v
OpenCoreMMO game runtime + relational persistence
```

The integration API is a new adapter surface, not the legacy Tibia login packet handler. It must be bound to a private interface/network and never expose EF entities or internal credentials.

## Identity bridge (proposed)

Add an OCM-side external identity mapping with a unique key on `(Provider, Subject)`, where Provider is `firebase` and Subject is Firebase UID. Link that identity to an OCM AccountId. Add a character link from Fantasy World external character ID to OCM PlayerId. Enforce unique constraints and audit link creation.

The Node gateway must:
- verify Firebase ID tokens using Firebase Admin (including revocation check);
- derive UID from the verified token, never from a browser-supplied ownerUid;
- verify the external character belongs to that UID;
- create a short-lived signed assertion for the OCM Integration API;
- never send a Firebase token to the legacy OCM password login;
- never send OCM database credentials to the browser.

The OCM adapter must:
- validate signature, issuer, audience, expiry and one-time jti/replay policy;
- resolve only the mapped account/player;
- reject unknown or cross-account character IDs;
- return explicit DTOs rather than EF entities;
- use idempotency keys for state-changing commands.

## First implementation milestones

### Milestone A — inspect and isolate integration surface
- Confirm OCM DI registrations, database context conventions, migrations and runtime lifecycle.
- Add an isolated `NeoServer.FantasyWorld.Integration` ASP.NET Core project (name provisional) or host integration endpoints in a separate process. Prefer separate process if it avoids changing the existing standalone startup lifecycle.
- Add integration options and secure configuration from environment/secrets; no secrets in appsettings or Git.
- Add tests for auth assertion validation and identity mapping.

### Milestone B — identity and read-only character projection
- Create external identity and external character mapping in relational DB.
- Provision one test OCM account/player with no browser password exchange.
- Read player stats, look, position and online state through DTOs.
- Node adds an OCM adapter behind a disabled-by-default feature flag.
- Test valid/revoked/expired token, invalid signature, replay, unmapped character, wrong owner, duplicate link, and OCM outage.

### Milestone C — authoritative world commands
- Forward movement intent and combat intent to OCM; OCM validates and resolves outcomes.
- Node republishes OCM-confirmed events through existing Socket.IO rooms.
- Test two browser clients observing the same canonical state.
- Disable legacy Node movement/combat state per migrated character.

### Milestone D — progressive migration and retirement
- Map Fantasy World class/race/stat/appearance concepts to OCM vocation/look/skills explicitly; no silent lossy mapping.
- Migrate one test character at a time with idempotent audit and reconciliation.
- Move inventory, equipment, currency, progression and other gameplay systems.
- Retire legacy Node adventure authority only after parity, data reconciliation and rollback acceptance.

## Compatibility risks that must be resolved before coding migrations

- Fantasy World has product-specific races, jobs/classes, stats and appearance options; OCM's Tibia 8.60 vocation/look/skill model is not a drop-in equivalent.
- OCM's existing account repository uses account credentials in query predicates. Firebase identity needs a separate trusted mapping, not credential reuse.
- The current `AGENTS.md` describes a `WebAPI` layer, but the expected `src/WebAPI/Program.cs` and `NeoServer.WebAPI.csproj` paths were not found in this branch during inspection. Verify actual solution/project layout before deciding host placement.
- Current `appsettings.json` defaults database active provider to `INMEMORY`; this is unsuitable for persistent multiplayer production. Select PostgreSQL and verify migrations/initialization before cutover.
- OCM is not a browser-native renderer/protocol; keep the React frontend and translate through the private adapter.

## Current verified source facts

- `AGENTS.md` states .NET 10 SDK, standalone restore/build/test commands, layered DDD structure, and optional PostgreSQL.
- `src/Standalone/NeoServer.Server.Standalone.csproj` targets `net10.0`.
- `src/Standalone/Program.cs` starts the server through `ServerBootstrap.StartAsync`.
- `src/Standalone/appsettings.json` has ports 7171/7172 and defaults database provider to `INMEMORY`; PostgreSQL connection template is present.
- `src/Database/NeoServer.Data/Entities/AccountEntity.cs` has OCM account fields and Players collection.
- `src/Database/NeoServer.Data/Entities/PlayerEntity.cs` has classic player state, appearance, position, vocation, world and inventory relations.
- `src/Database/NeoServer.Data/Repositories/AccountRepository.cs` queries AccountName/EmailAddress plus Password for account and player retrieval.
- `LICENSE` is GNU GPL v3.

## Validation status

This documentation branch has not changed runtime code and has not run dotnet restore/build/test. Do not represent the integration as complete until the implementation PRs and Windows host validation are complete.
