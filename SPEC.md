# Dungeon Crawler Co-op Roguelike — Stage 1 Frozen Specification (`SPEC.md`)

Authoritative contract for Stage 2+ Swarm agents. Do **not** alter frozen IDs, require paths, `EventBus` hooks, or `CombatAPI` signatures without explicit approval.

---

## 1. Hard Rules

1. **Dual Rojo Configs (One Universe: `Lobby` + `Game`)**
   - `lobby.project.json`:
     - `src/shared` -> `ReplicatedStorage.Shared`
     - `src/server/shared` -> `ServerScriptService.Shared`
     - `src/server/lobby` -> `ServerScriptService.Lobby` (optional until Stage 2+)
     - `src/client/lobby` -> `StarterPlayer.StarterPlayerScripts.Client` (optional until Stage 2+)
   - `game.project.json`:
     - `src/shared` -> `ReplicatedStorage.Shared`
     - `src/server/shared` -> `ServerScriptService.Shared`
     - `src/server/game` -> `ServerScriptService.Game` (optional until Stage 2+)
     - `src/client/game` -> `StarterPlayer.StarterPlayerScripts.Client` (optional until Stage 2+)
   - **Rojo Sync vs Editor Typecheck:**
     - Sync Lobby Studio place: `rojo serve lobby.project.json`
     - Sync Game Studio place: `rojo serve game.project.json` (never serve `dev.project.json` — it is for `luau-lsp` editor typechecking only)
2. **Backend ONLY**
   - Zero models, maps, VFX, SFX, animations, or UI instances.
   - Every gameplay action emits string keys (`AnimKey`, `VfxKey`, `SfxKey`) via `PresentationBus:Emit(eventType, payload)`.
3. **No Cyclic Requires / No Hardcoded Rules / Strict Luau**
   - Every `.luau` file begins with `--!strict`.
   - Avoid `any` everywhere except strict DataStore and Remote boundaries (`DataService`, `PresentationBus`).
   - Combat code **never** `if`-checks specific Rune, Class, or Race IDs; all modifiers/effects route through `EventBus` and `Services.CombatAPI`.
   - Maintain a strict one-way require DAG:
     - `src/shared/Config` & `src/shared/Types/RunTypes` & `src/shared/Net/Remotes` (Layer 0)
     - `src/shared/Types/ProfileTypes` & `src/shared/Types/CombatTypes` -> `RunTypes` (Layer 1)
     - `src/shared/Types/ContentTypes` -> `CombatTypes` (Layer 2)
     - `src/shared/Content/ContentRegistry` -> `Config`, `Types` (Layer 2)
     - `src/server/shared/*` (EventBus, StatCalculator, PresentationBus, TeleportAdapter -> EntityManager, DataService -> RunHandoffService, PackService) -> `ReplicatedStorage.Shared.*` and lower-layer `src/server/shared/*` (Layers 2–4)
     - `src/server/shared/Services` -> pre-wires core Stage 1 services and holds runtime `CombatAPI` & `RunBus` (Layer 4.5 — Stage 1 services never require `Services`)
     - `src/server/lobby/*` & `src/server/game/*` -> `ReplicatedStorage.Shared.*`, `ServerScriptService.Shared.*`, `Services` (Layer 5+)
4. **DLC-First Content**
   - Every content module under `src/shared/Content/{Weapons,Runes,Scrolls,Classes,Races,Monsters,Events,Puzzles,Acts}` must include `Id`, `PackId` (defaults to `"Base"`), and `Unlock: UnlockMetadata`.
   - Modules may return either a single definition table or an array of definition tables.
5. **DataStore & Teleport Safety**
   - Always run `RunHandoffService:WriteManifest(manifest)` (fresh UUID `TicketId`, returns `(true, nil)` on success / idempotent retry, `(false, err)` on failure) **and** `DataService:SaveAndRelease(player)` for every party member **before** calling `TeleportAdapter:TeleportPartyToGame(...)`.
   - Pass **only** `{ TicketId = manifest.TicketId }` in `TeleportData` (use `RunHandoffService:BuildTeleportData(manifest)`). `TeleportAdapter` rejects any extra keys.
   - Player profile keys follow RTBF pattern `"User_" .. tostring(userId)`. Positive `userId > 0` values are forwarded as `UpdateAsync` userIds metadata (negative Studio local-server test UserIds are permitted for profiles/manifests and omitted from DataStore `userIds` metadata).
   - `RunManifest.MemberLoadouts` uses `tostring(userId)` string keys (JSON/DataStore-safe).
6. **Test Contract**
   - Every test module under `Tests/` returns `function(): ()` using `assert()` and cleans up any mock state it mutates.

---

## 2. Canonical Require Paths (`--!strict`)

Use direct property paths (never `:WaitForChild()` inside `require(...)`) so Roblox Studio and `luau-lsp` statically resolve every type:

| Location | Shared Modules (`src/shared`) | Server Shared Modules (`src/server/shared`) |
| --- | --- | --- |
| Inside `src/shared/<Folder>` | `require(script.Parent.<Sibling>)` or `require(script.Parent.Parent.<Folder>.<Mod>)` | Forbidden (`shared` never requires `server`) |
| Inside `src/server/shared` | `local ReplicatedStorage = game:GetService("ReplicatedStorage")`<br>`require(ReplicatedStorage.Shared.<Folder>.<Mod>)` | `require(script.Parent.<Mod>)` |
| Inside `src/server/shared/Tests` | `require(ReplicatedStorage.Shared.<Folder>.<Mod>)` | `require(script.Parent.Parent.<Mod>)` |
| Inside `src/server/lobby` or `src/server/game` | `require(ReplicatedStorage.Shared.<Folder>.<Mod>)` | `local ServerScriptService = game:GetService("ServerScriptService")`<br>`require(ServerScriptService.Shared.<Mod>)` |

---

## 3. Frozen Content IDs (`src/shared/Config/ContentIds.luau`)

| Category | Frozen IDs |
| --- | --- |
| `Packs` | `"Base"`, `"DLC_TestPack"` |
| `Weapons` | `"Sword"`, `"Staff"`, `"Knife"` |
| `Classes` | `"AetherSpellcaster"`, `"RuneWhisperer"` |
| `Races` | `"Vessel"`, `"Cragborn"` |
| `Runes` | `"Earth_BastionParry"`, `"Water_TidalFlow"`, `"Fire_CinderFinale"`, `"Air_GaleBlink"`, `"Spirit_FracturedCadence"` |
| `Acts` | `"Act1_Forest"` |

### Key Frozen Constants (`CombatConstants.luau`)
- **Mana:** `GainOnHit = 12`, `GainOnParry = 25`, `OocRegenDelaySeconds = 4.0`, `OocRegenPerSecond = 15.0`
- **Parry:** `WindowSeconds = 0.25`, `PerfectWindowSeconds = 0.12`, `CooldownSeconds = 0.60`, `FailLockoutSeconds = 0.35`
- **Combo:** `ResetTimeoutSeconds = 1.5`
- **Act Pacing:** `EncountersPerCampfire = 4`, `CampfiresBeforeBoss = 5`, `RuneInterval = { Min = 4, Max = 5 }`
- **Extraction:** `Safe = 1.0`, `DescendMult = 1.75`, `Act2DefeatKeep = 0.40`
- **Scrolls:** `MaxScrollSlots = 2`

### Frozen Remotes (`src/shared/Net/Remotes.luau`)
- **Lobby:** `LobbyAction`, `LoadoutAction`, `MetaShopAction`, `LobbyStateSync`
- **Game:** `CombatIntent`, `MapAction`, `CampfireAction`, `ExtractionAction`, `PresentationEvent`, `RunStateSync`

---

## 4. `EventBus` Contract (`src/server/shared/EventBus.luau`)

Every `Entity` owns an isolated `entity.Bus: CombatTypes.EventBus`; run-level hooks use `Services:GetRunBus()`.

### Exact Bus Routing Contract (Frozen)
- **Per-Entity (`entity.Bus`):** All combat, action, damage, dash, parry, scroll, and entity-scoped campfire hooks (`ModifyM1`, `ModifyM2`, `ModifyCritical`, `ModifyDash`, `ModifyParry`, `ModifyScrollCast`, `ModifyDamageOutgoing`, `ModifyDamageIncoming`, `ModifyCanLearnScroll`, `ModifyCampfireOptions` for the acting player; `OnM1Start`, `OnHit`, `OnCritical`, `OnM2Cast`, `OnDashStart`, `OnDashEnd`, `OnParrySuccess`, `OnParryFail`, `OnScrollCast`, `OnTakeDamage`, `OnShieldBreak`, `OnKill`).
- **Run-Wide (`Services:GetRunBus()`):** Encounter and run-wide hooks (`OnEncounterStart`, `OnEncounterClear`, `OnCampfireEnter`, plus global `ModifyCampfireOptions`).
- **Campfire Dual-Dispatch Rule:** `CampfireService` MUST run `entity.Bus.ModifyCampfireOptions:Run(ctx)` (with `ctx.Entity = actingEntity`) for the acting player **AND** `Services:GetRunBus().ModifyCampfireOptions:Run(ctx)` for global run hooks.

### Ordering & Cleanup Rules
- **Phase 1 (`Modify*`):** `channel:Subscribe(callback, priority?, isSpiritOverride?) -> DisconnectHandle`
  - Normal listeners (`isSpiritOverride ~= true`) run in ascending `Priority` (default `100`, FIFO tie-break).
  - Spirit overrides (`isSpiritOverride == true`) **always** run after all normal listeners, sorted by ascending `Priority` among themselves.
  - Invoked via `channel:Run(context) -> context` (mutates `context` in place).
- **Phase 2 (`On*`):** `channel:Subscribe(callback, priority?) -> DisconnectHandle`
  - Runs in ascending `Priority` (default `100`, FIFO tie-break).
  - Invoked via `channel:Emit(payload)`.
- **Disconnect Handle:** `handle:Disconnect()` (and `handle.Disconnect()`) is idempotent and safe to call mid-dispatch.

### Frozen `Modify*` Channels (10)
| Channel | Context Type (`CombatTypes`) |
| --- | --- |
| `ModifyM1` | `ActionContext` |
| `ModifyM2` | `ActionContext` |
| `ModifyCritical` | `ActionContext` |
| `ModifyDash` | `DashContext` |
| `ModifyParry` | `ParryContext` |
| `ModifyScrollCast` | `ScrollCastContext` |
| `ModifyDamageOutgoing` | `DamagePacket` |
| `ModifyDamageIncoming` | `DamagePacket` |
| `ModifyCampfireOptions` | `CampfireOptionsContext` |
| `ModifyCanLearnScroll` | `CanLearnScrollContext` |

### Frozen `On*` Channels (15)
| Channel | Payload Type (`CombatTypes`) |
| --- | --- |
| `OnM1Start` | `ActionContext` |
| `OnHit` | `HitEvent` |
| `OnCritical` | `ActionContext` |
| `OnM2Cast` | `ActionContext` |
| `OnDashStart` | `DashContext` |
| `OnDashEnd` | `DashContext` |
| `OnParrySuccess` | `ParryContext` |
| `OnParryFail` | `ParryContext` |
| `OnScrollCast` | `ScrollCastContext` |
| `OnTakeDamage` | `TakeDamageEvent` |
| `OnShieldBreak` | `ShieldBreakEvent` |
| `OnKill` | `KillEvent` |
| `OnEncounterStart` | `EncounterEvent` |
| `OnEncounterClear` | `EncounterEvent` |
| `OnCampfireEnter` | `CampfireEnterEvent` |

---

## 5. `CombatAPI`, Cooldowns & Schema Contracts

Registered into `Services` at Game server bootstrap (`Services:SetCombatAPI(impl)`), retrieved via `Services:GetCombatAPI()`.

```luau
export type CombatAPI = {
    ApplyDamage: (self: CombatAPI, packet: DamagePacket) -> DamageResult,
    QueryHitbox: (self: CombatAPI, source: Entity, spec: HitboxSpec, origin: CFrame?) -> { Entity },
    SpendMana: (self: CombatAPI, entity: Entity, amount: number) -> boolean,
    AddMana: (self: CombatAPI, entity: Entity, amount: number) -> number,
    AddShield: (self: CombatAPI, entity: Entity, amount: number, duration: number?) -> number,
    Heal: (self: CombatAPI, entity: Entity, amount: number) -> (number, number), -- returns healed, overheal
    SetCooldownReduction: (self: CombatAPI, entity: Entity, cdr: number) -> (),
    TrimCooldowns: (self: CombatAPI, entity: Entity, prefix: string?, seconds: number) -> (),
    ApplyTempStatMod: (self: CombatAPI, entity: Entity, mod: TempStatModSpec) -> string,
}
```

### Cooldown Timestamp Contract (Frozen)
- `Entity.Cooldowns[key]` **ALWAYS** stores an **absolute `os.clock()` expiration timestamp** (never remaining duration).
- A cooldown is active iff `(entity.Cooldowns[key] or 0) > os.clock()`.
- `CombatAPI:TrimCooldowns(entity, prefix?, seconds)` subtracts `seconds` from every active timestamp whose key starts with `prefix` (or all keys when `prefix == nil`).

### Frozen Type Contract Highlights
- **`CombatTypes`**:
  - `HitboxShape`: `"Box" | "Sphere" | "Cone" | "Capsule" | "Projectile"`; `HitboxSpec.ProjectileSpeed: number?`.
  - `EquippedRefs`: tracks `WeaponId`, `ClassId`, `RaceId`, `RuneIds`, `RuneTiers: { [string]: number }`, `ScrollIds`, `ScrollTiers: { [string]: number }`.
  - `ActionContext`: includes `IsCritical: boolean?`, `RequiredComboSteps: number?`, `PoiseDamage: number?`.
  - `DamageResult`: includes `WasDodged: boolean?`.
  - `DashContext`: includes `DashMode: string?`.
  - `CampfireOptionsContext`: includes `Entity: Entity?`.
  - `ScrollCastContext`: includes `ScrollClassPool: { string }?`, `ScrollTier: number?`, `SlotIndex: number?`.
- **`ContentTypes`**:
  - `RarityType`: `"Common" | "Uncommon" | "Rare" | "Epic" | "Legendary" | "Mythic"`.
  - `RuneDef`: `MaxTier: number?`, `Bind: ((entity, api, tier) -> { DisconnectHandle })?`.
  - `WeaponDef`: `IsStarter: boolean?`, `M2DamageMult: number?`, `M2PoiseDamage: number?`, `OnM2Cast`, optional `CriticalCooldown: number?`.
  - `ClassDef`: `AllowedStarterWeapons: { string }?` (`nil` = any starter weapon allowed).
  - `MonsterDef`: `Archetype: ("Rusher" | "Bruiser" | "Zoner" | "Disruptor" | "Boss")?`, `ThreatCost: number?`.
  - `EventChoiceDef`: `HpCostPercent: number?`, `GrantRuneElement: ElementType?`, `TriggerAmbushThreatBudget: number?`.
  - `PuzzleDef`: `SolutionSteps: { string }?`, `MaxAttempts: number?`.
  - `ActDef`: `PlaceWeights: { [string]: number }?`, `ThreatBudgetBase: number?`, `ThreatBudgetPerDepth: number?`.
- **`RunTypes`**:
  - `ElementalEliteType`: `"Earth" | "Water" | "Fire" | "Air" | "Aether"`; `RolledSquadEntry = { MonsterId: string, EliteElement: ElementalEliteType? }`.
  - `MapNode`: uses `Visited` and `Cleared` booleans, plus optional `RewardHint: string?` and `RolledSquad: { RolledSquadEntry }?`.
  - `ExtractionChoice`: strictly `"SafeExtract" | "Descend"`.

### StatCalculator Layer Semantics (`src/server/shared/StatCalculator.luau`)
- Evaluates `Override` first (highest `Priority` wins; most recent wins ties).
- Otherwise evaluates `(Base + sum(Flat)) * product(Mult)` where `Mult` starts at `1.0` (`1.25` = +25%, `0.8` = -20%).
- Timed modifiers expire automatically when `now >= mod.ExpiresAt`.

---

## 6. Core Server Services Summary

- **`EntityManager`**: `CreatePlayerEntity`, `CreateMonsterEntity`, `CreateEntity`, `SyncDerivedStats(entity, now?)`, `GetEntity`, `GetEntityByUserId`, `GetEntityByPlayer`, `GetAllEntities`, `GetEntitiesByTeam`, `GetLivingEntitiesByTeam`, `RemoveEntity`, `ClearAll`.
- **`PresentationBus`**: `Emit(eventType, payload)`, `EmitToPlayer(player, eventType, payload)`, `Subscribe(fn)`, `SetRemoteBroadcastEnabled(bool)`, `SetCaptureEnabled(bool)`, `GetCaptured()`, `ClearCaptured()`.
- **`DataService`**: `LoadProfile(player)`, `GetProfile(player)`, `MutateProfile(player, mutator)`, `SaveProfile(player)`, `SaveAndRelease(player)`, `RefreshSessionLocks()`, `StartAutoRefresh(interval?)`, `StopAutoRefresh()`, `OpenStore(storeName)`. Unlocks all 3 starter weapons (`Sword`, `Staff`, `Knife`), both classes (`AetherSpellcaster`, `RuneWhisperer`), `Vessel`, and `Act1_Forest` by default; auto-falls back to in-memory `MockDataStore` in Studio (including stores opened by `RunHandoffService`); runs 300s periodic lock refresh on live servers; `game:BindToClose` stops refresh and releases all active sessions.
- **`RunHandoffService`**: `GenerateTicketId()`, `WriteManifest(manifest)` -> `(boolean, string?)` (`(true, nil)` on success / idempotent retry), `ReadManifest(ticketId)`, `ValidateMember(manifest, player)`, `BuildTeleportData(manifest)`.
- **`TeleportAdapter`**: `ReserveServer(placeId)` (GUID-based `TeleportOptions.ReservedServerId`), `TeleportToReservedServer(placeId, reservedServerId, players, teleportData)`, `TeleportPartyToGame(placeId, players, teleportData)`, `TeleportToLobby(placeId, players)`. Defaults to headless mock mode in Studio.
- **`PackService`**: `RegisterPack(packDef)`, `PlayerOwnsPack(player, packId)` (never caches failed `MarketplaceService` calls), `ValidateHostPacks(host, requestedPackIds)`, `BuildRunContentPool(host, lobbyConfig, unlockedIds?)`, `GrantUnlock(player, contentId, packId?, profileOverride?)`, `ReconcilePendingUnlocks(player, profileOverride?)`.
- **`ContentRegistry`**: `Init(root?)`, `Register(category, def)`, `RegisterModulePayload(category, payload)`, `GetById`, `GetCategory`, `GetPackId`, `GetByCategory`, `GetByPack`, `GetByElement`, `GetByClassPool`, `GetByRarity`, `GetByTag`, `Query(filter)`.
