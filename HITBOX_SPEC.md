# HITBOX_SPEC.md — ShapecastHitbox & Ranged Elevation-Lock Architecture

## 1. Core Architectural Rule (Wrapper-Only Access)
- **Vendor Location:** Place TeamSwordphin's `ShapecastHitbox` (v0.2.5) at `src/shared/Vendor/ShapecastHitbox/` (unmodified).
- **Strict Isolation Rule:** NO Weapon, Scroll, Rune, Monster, or UI module may ever `require` `ShapecastHitbox` directly.
- All hit detection flows through **`HitboxService`** (pure math + headless tests) and **`LiveHitboxAdapter`** (`src/server/game/Presentation/LiveHitboxAdapter.luau`, which owns `ShapecastHitbox` instances, `ProjectileRunner`, and entity-model resolution).
- **Backend Compatibility:** Frozen Stage 1 `CombatTypes.HitboxSpec` fields are reused without schema breaking:
  - `Shape`: `"Box" | "Sphere" | "Cone" | "Ray" | "Projectile"`
  - `Radius`: Spherecast radius (melee/projectile) OR horizontal XZ aim-corridor half-width (ranged).
  - `Range`: Max travel distance (ranged) or reach validation cap (melee).
  - `ProjectileSpeed`: Travel speed in studs/sec for ranged projectiles.
  - `MaxTargets`: Max hits per swing (melee) OR max pierce count before despawn (ranged). `1` = stops on first enemy hit.
  - `IncludeAllies`: Controls `RaycastParams` team filter.

---

## 2. Dual-Mode Execution (Live 3D vs. Headless Tests)
`HitboxService` supports an optional live backend registered at runtime by `WorldBridge`:
1. **Headless Mode (No Live Adapter — Edit Mode / `BackendTestHarness`):**
   - `HitboxService:Query(source, spec, origin)` runs synchronously using pure `entity.CFrame` math (existing behavior, 100% preserved).
2. **Live 3D Mode (`LiveHitboxAdapter` Registered on Server Boot):**
   - **Melee (`Box` / `Cone` / `Sphere` attached to Weapon):** Opens an async active hitbox window synced to `AnimationTimingProvider` (`WindupSeconds` delay -> `HitStart(ActiveSeconds)` -> `OnHit` fires `DamagePipeline:ApplyDamage` immediately as targets are touched -> `OnStopped` cleans up).
   - **Ranged (`Projectile` / `Ray`):** Resolves the Y-ignored elevation-locked 3D direction, spawns a lightweight server projectile carrier with `ShapecastHitbox` bound to it, and sweeps it along that locked ray each `Heartbeat` until `Range` is exhausted, terrain is hit, or `MaxTargets` enemies are pierced.
   - **AoE Bursts (`Fire_CinderFinale`, `Earth_BastionParry`, `Aether_VoidNova`):** Instantaneous radial/sphere queries still execute immediately via `HitboxService:Query` (no moving weapon sweep needed).

---

## 3. Melee Contract (`ShapecastHitbox` on Weapons & Monsters)

### 3.1 Model & Attachment Standard
Every 3D Weapon model (`Assets/Weapons/<WeaponId>`) and Monster rig (`Assets/Monsters/<MonsterId>`) must follow:
- **Rigging:** `PrimaryPart` contains `Grip` (snaps to character `WeaponGrip_R` via `Motor6D` named `WeaponMotor_R`).
- **Visuals:** `TrailStart`, `TrailEnd`, and `VfxTip` attachments.
- **Shapecast Hitbox Points:** One or more `Attachment` instances inside the blade/weapon `PrimaryPart` (authored via TeamSwordphin's Shapecast Editor plugin or Attributes):
  - Named `DmgPoint` (or tagged per ShapecastHitbox conventions) with cast attributes (`CastType = "Blockcast" | "Spherecast" | "Raycast"`, `Size` or `Radius`, `CFrame` offset).
  - **Graybox Fallback:** If a weapon model has no `DmgPoint` attachments yet, `AssetRegistry` auto-generates 2–3 evenly spaced `Spherecast` `DmgPoint` attachments along `Grip` -> `VfxTip` sized from the weapon's `HitboxSpec`.

### 3.2 Lifecycle & Anti-Leak Rules
`LiveHitboxAdapter` caches **one** `ShapecastHitbox` per equipped weapon/monster model (rebuilt only on weapon swap or despawn):
1. Configure `RaycastParams` (`Exclude` attacker's own character + allies unless `spec.IncludeAllies == true`, plus ignore VFX/debris folders).
2. Maintain a fresh per-swing `hitEntityIds: { [string]: boolean }` set and `hitsCount = 0`.
3. **Stationary Point-Blank Safety:** On `HitStart`, run one lightweight `WorldRoot:GetPartBoundsInRadius` / `GetPartBoundsInBox` check at the weapon's initial pose so enemies standing completely still inside the blade still register.
4. Start sweep with `hitbox:HitStart(activeSeconds)`:
   - In `:OnHit(raycastResult, _segmentHit)`:
     - Resolve `raycastResult.Instance` -> ancestor `Model` -> `EntityId` attribute -> `EntityManager:GetEntity(entityId)`.
     - Ignore if nil, dead, same team (unless `IncludeAllies`), or already in `hitEntityIds`.
     - If `spec.MaxTargets ~= nil` and `hitsCount >= spec.MaxTargets`, ignore and call `hitbox:HitStop()`.
     - Mark `hitEntityIds[target.Id] = true`, increment `hitsCount`, and invoke the swing's `onTargetHit(target, raycastResult.Position)` callback (which routes straight into `DamagePipeline:ApplyDamage`).
   - In `:OnStopped(cleanCallbacks)`:
     - **MANDATORY:** Call `cleanCallbacks()` every time to prevent callback stacking across swings.
     - Emit end-of-swing trail disable if needed.
5. **Cancellation Safety:** If the attacker dies, gets staggered (`PoiseBreak`), or swaps weapons mid-swing, `WorldBridge` immediately calls `hitbox:HitStop()` on their active hitbox.

---

## 4. Ranged Weapon & Scroll Contract (Y-Ignored Auto-Pitch, Zero Prediction)

### 4.1 Aiming Rule (Full 360° XZ Character-Facing Targeting -> Exact 3D Elevation Lock)
Players aim strictly by **character facing** in the horizontal plane (XZ)—never by mouse or camera raycasting. Attack/scroll/dash start snaps the player's `HumanoidRootPart` XZ yaw toward their flattened XZ `MoveDirection` (when moving, else current XZ `LookVector`). Elevation differences (slopes, ledges, tall/flying enemies) and 360° XZ lateral offsets are resolved automatically at the moment of firing—**with ZERO velocity prediction or movement leading**:

1. **Extract Origin, Facing & Perpendicular Axes (`spawnPos`, `aimXZ`, `perpXZ`):**
   - Originate directly from the attacker's `HumanoidRootPart.Position` (falling back to `origin.Position` / `source.CFrame.Position` if no HRP exists).
   - Flatten the attacker's `HumanoidRootPart.CFrame.LookVector` onto XZ: `flatLook = Vector3.new(look.X, 0, look.Z)`.
   - `aimXZ = flatLook.Unit` (fallback `Vector3.new(0, 0, -1)` if degenerate) and perpendicular axis `perpXZ = Vector3.new(-aimXZ.Z, 0, aimXZ.X)`. Mouse cursor world positions are never used.
2. **Full 360° XZ Directional Corridor + Soft-Aim Cone Scan (Ignores Y):**
   - Tunable top-level constants exposed by `LiveHitboxAdapter`:
     - `MIN_CORRIDOR_HALF_WIDTH = 6.0` (lateral corridor forgiveness in arbitrary XZ space, studs)
     - `SOFT_AIM_CONE_DEGREES = 28` (forward half-angle soft-aim cone in XZ, degrees)
     - `MIN_PROJECTILE_SWEEP_RADIUS = 2.25` (minimum projectile `Spherecast` sweep radius, studs)
   - Let `corridorHalfWidth = math.max(spec.Radius or 2.5, MIN_CORRIDOR_HALF_WIDTH)` and `softConeHalfDeg = math.max(SOFT_AIM_CONE_DEGREES, (spec.AngleDegrees or 0) * 0.5)`.
   - Iterate all living hostile entities (or allies if `IncludeAllies`) from `EntityManager:GetAllEntities()`:
     - Let `targetPos = target.CFrame.Position` (instantaneous center mass / torso; NO velocity added).
     - Compute 2D horizontal vector: `deltaXZ = Vector3.new(targetPos.X - spawnPos.X, 0, targetPos.Z - spawnPos.Z)`.
     - Forward projection along aim axis: `forwardDist = deltaXZ:Dot(aimXZ)`.
     - Perpendicular lateral offset in arbitrary 360° XZ space: `lateralOffset = math.abs(deltaXZ:Dot(perpXZ))` (works identically along X, Z, or diagonals).
     - Reject if `forwardDist <= 0` (behind caster), `forwardDist > spec.Range`, or `deltaXZ.Magnitude > spec.Range + targetHitRadius`.
     - **Dual Acceptance Check (Ignores Y completely):** Accept if EITHER:
       - `lateralOffset <= corridorHalfWidth + targetHitRadius`, **OR**
       - `lateralOffset <= forwardDist * math.tan(math.rad(softConeHalfDeg)) + targetHitRadius` (inside the forward `SOFT_AIM_CONE_DEGREES` half-angle cone).
   - **Target Selection:** Among accepted targets, prioritize **tightest angular alignment combined with nearest forward distance** (`score = (atan2(lateralOffset, forwardDist) / rad(softConeHalfDeg)) * 1.6 + (forwardDist / spec.Range)`, tie-breaking by lowest `lateralOffset`, then lowest `forwardDist`).
3. **Compute Locked 3D Launch Direction (`launchDir`) & Sweep Floor:**
   - **If a target was found:**
     ```luau
     launchDir = (selectedTargetCenter - spawnPos).Unit
     ```
     *(Pure straight line to where the enemy is standing at fire-time. Zero lead/prediction—if they move laterally while the projectile travels, it misses fairly.)*
   - **If NO target was found in the corridor or soft-aim cone:**
     ```luau
     launchDir = aimXZ -- perfectly flat (Y = 0)
     ```
   - Ranged projectile `Spherecast` sweeps enforce a minimum radius of `MIN_PROJECTILE_SWEEP_RADIUS = 2.25` (`math.max(spec.Radius or 1.5, MIN_PROJECTILE_SWEEP_RADIUS)`).

### 4.2 Projectile Execution via `ShapecastHitbox`
1. Spawn (or pull from pool) a lightweight invisible server carrier `Part` (or cloned `Assets/Projectiles/<ProjectileId>` model with `DmgPoint` attachments, defaulting to a single `Spherecast` attachment of radius `spec.Radius or 1.5`).
2. Place carrier at `CFrame.lookAt(spawnPos, spawnPos + launchDir)`.
3. Bind `ShapecastHitbox.new(carrier, raycastParams)` and call `:HitStart(maxLifetime)` where `maxLifetime = spec.Range / speed`.
4. Emit `PresentationBus:Emit("ProjectileSpawned", { ProjectileId, Origin = spawnPos, Direction = launchDir, Speed = speed, Range = spec.Range, VfxKey, SfxKey })` so clients render smooth local projectile visuals with zero server physics lag.
5. Each `Heartbeat(dt)`, `ProjectileRunner` steps the carrier:
   - `carrier.CFrame += launchDir * (speed * dt)`
   - `ShapecastHitbox` automatically sweeps between the previous frame's position and the new position (zero tunneling at any speed).
6. In `:OnHit(raycastResult, _segmentHit)`:
   - **Environment/Wall Hit (no `EntityId`):** Despawn projectile, call `hitbox:HitStop()`, emit `ProjectileImpact`.
   - **Entity Hit:** Apply `DamagePipeline:ApplyDamage(packet)` (deduped via `hitEntityIds`). Increment `hitsCount`. If `spec.MaxTargets ~= nil and hitsCount >= spec.MaxTargets`, call `hitbox:HitStop()`, emit `ProjectileImpact`, and despawn carrier.
7. In `:OnStopped(cleanCallbacks)`: Call `cleanCallbacks()`, destroy/recycle carrier, and emit `ProjectileExpired` if it wasn't already impacted.

---

## 5. Module Responsibility Matrix

| Module | Allowed | Forbidden |
|---|---|---|
| `src/shared/Content/Weapons/*` & `Scrolls/*` | Declare `HitboxSpec`, `Presentation` keys, and damage logic via `CombatAPI`. | Requiring `ShapecastHitbox`, touching `Workspace`, or doing manual raycasts. |
| `WeaponComboEngine.luau` | Trigger `HitboxService:ExecuteAttackWindow(...)` (async in live 3D, sync in headless tests) and route hits to `DamagePipeline`. | Knowing whether `ShapecastHitbox` or pure math produced the hit. |
| `HitboxService.luau` | Expose `Query()` (sync math / AoE), `ExecuteMeleeWindow()`, and `LaunchProjectile()`; delegate to `LiveHitboxAdapter` when registered. | Requiring `ShapecastHitbox` directly (keeps headless tests zero-dependency). |
| `LiveHitboxAdapter.luau` | Own all `ShapecastHitbox` instances, `ProjectileRunner`, Y-ignored XZ corridor solver, `cleanCallbacks()` cleanup, and stationary overlap safety. | Calculating damage, Mana, Runes, or cooldowns. |
| `AssetRegistry.luau` | Provide Weapon/Monster/Projectile models with `DmgPoint` attachments (auto-generating graybox fallbacks if missing). | Running combat hit detection. |