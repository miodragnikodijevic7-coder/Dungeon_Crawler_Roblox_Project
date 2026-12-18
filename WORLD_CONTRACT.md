# WORLD_CONTRACT.md — 2.5D World, Asset & Blender Drop-In Contract

Authoritative drop-in contract for Roblox Studio assets, Blender MCP exports, and future Vespera / Vigil DLC content packs.
All runtime asset lookups flow through `src/shared/Assets/AssetRegistry.luau` and `src/shared/Assets/BiomePresentationRegistry.luau`. When a custom `Model` exists at the canonical path below, it is cloned directly; when absent, `AssetRegistry` generates a playable graybox fallback adhering to the exact same marker/attachment contract.

---

## 1. Canonical Folder Hierarchy (`ReplicatedStorage/Assets`)

```text
ReplicatedStorage
└── Assets
    ├── Weapons
    │   └── <WeaponId>                 # Model (e.g., Sword, Staff, Knife)
    ├── Monsters
    │   └── <MonsterId>                # Model (e.g., Act1_BriarStalker, Act1_HollowSovereign)
    ├── Projectiles
    │   └── <ProjectileId>             # Model (e.g., Aether_ArcaneLance, Staff_Bolt)
    ├── Arenas
    │   └── <ActId>                    # Folder (e.g., Act1_Forest, Act2_Dungeon, Vigil_*)
    │       └── <ArenaId>              # Model (e.g., Forest_Combat_ThicketPath)
    └── Props
        └── <PropId>                   # Model (e.g., Campfire, Act1_Event_VerdantRuneShrine)
```

> **Fallback resolution:** Arenas check `Assets/Arenas/<ActId>/<ArenaId>` first, then flat `Assets/Arenas/<ArenaId>`, then build a biome-styled 2.5D graybox room.

---

## 2. 2.5D Spatial & Camera Orientation Standard

Every Arena and Encounter Room uses a fixed right-handed Roblox 2.5D orientation:

| Axis | Meaning in 2.5D Arena | Gameplay Mapping |
| --- | --- | --- |
| **`-X` (Left)** | Room Entry (`PlayerSpawn_1..3`, entry trail extension) | `A` moves left (`-X`); players spawn facing **`+X`** |
| **`+X` (Right)** | Combat Front & Exit (`EnemySpawn_1..6`, `Interact_Anchor`, `Exit_Portal`) | `D` moves right (`+X`); enemies spawn facing **`-X`** |
| **`-Z` (Far / Background)** | Far edge & visual backdrop (`Backdrop` folder, distant cliffs/trees/pillars) | `W` moves deeper into the lane (`-Z`) |
| **`+Z` (Near / Foreground)** | Camera side (`CameraController` sits on **`+Z`** looking toward **`-Z`**) | `S` moves toward camera (`+Z`). **NEVER place tall opaque geometry on `+Z`.** |
| **`Y = 0`** | Main playable floor top surface (`Model.WorldPivot = CFrame.identity`) | Raised ledges sit at `+4.5..+6.0` studs for Y-ignored auto-pitch ranged combat |

---

## 3. Weapons (`ReplicatedStorage/Assets/Weapons/<WeaponId>`)

- **Type:** `Model` with `PrimaryPart` set to the main blade/shaft/body part.
- **Physics:** All descendant `BasePart`s are forced to `CanCollide = false`, `CanQuery = false`, `CanTouch = false`, `Massless = true`, `Anchored = false`.
- **Required Attachments (inside `PrimaryPart`):**
  - `Grip`: Snaps via `Motor6D` (`WeaponMotor_R`) to the character's `WeaponGrip_R` attachment (`RightHand` on R15, `Right Arm` on R6; `WorldBridge` also ensures `WeaponGrip_L` and `HumanoidRootPart.VfxCenter`).
  - `TrailStart` & `TrailEnd`: Drive client melee swing `Trail` (`VfxRouter`).
  - `VfxTip`: Anchor for weapon tip bursts and muzzle sparks.
- **ShapecastHitbox `DmgPoint` Attachments (`HITBOX_SPEC.md`):**
  - One or more `Attachment`s named/tagged `"DmgPoint"` with attributes:
    - `CastType`: `"Spherecast" | "Blockcast" | "Raycast"` (default `"Spherecast"`)
    - `CastRadius`: `number` (for `Spherecast`)
    - `CastSize`: `Vector3` (for `Blockcast`)
    - `CastCFrame`: `CFrame` (optional local cast offset)
  - If omitted, `AssetRegistry` auto-generates 2–3 evenly spaced `Spherecast` `DmgPoint`s from `Grip` toward `VfxTip`.

---

## 4. Monsters (`ReplicatedStorage/Assets/Monsters/<MonsterId>`)

- **Type:** `Model` with `PrimaryPart` named `HumanoidRootPart` (forward facing along local **`-Z`** so `CFrame.lookAt` faces players cleanly).
- **Collision & Queries:** Hurtbox/body parts MUST keep `CanQuery = true` so `ShapecastHitbox` detects melee and ranged hits.
- **Required Attachments (inside `PrimaryPart`):**
  - `HitOrigin`: Forward attack/projectile emit origin.
  - `VfxRoot`: Center-mass VFX/popup anchor.
  - `DmgPoint` (`Attachment`/`Bone` tagged `"DmgPoint"`): Melee sweep points for monster attacks (auto-generated if missing).
- **Scale & Grounding:**
  - Standard tier scale multipliers: `Normal = 1.0`, `Elite = 1.35`, `Boss = 2.05`.
  - `WorldBridge` aligns the model's bounding-box bottom (`Model:GetBoundingBox()`) flush onto `EnemySpawn_1..6` and stamps runtime attributes `EntityId`, `MonsterId`, `DisplayName`.

---

## 5. Projectiles (`ReplicatedStorage/Assets/Projectiles/<ProjectileId>`)

- **Type:** `Model` with lightweight `PrimaryPart` (`CanCollide = false`, `CanQuery = false`, `CanTouch = false`, `Anchored = true`, `Massless = true`).
- **Required Attachments:** At least one `DmgPoint` attachment with `CastType = "Spherecast"` and `CastRadius` (runtime enforces `MIN_PROJECTILE_SWEEP_RADIUS = 2.25` studs per `HITBOX_SPEC.md`; auto-generated if missing).
- **Visuals:** Server carriers are invisible hitboxes; smooth client projectile visuals render locally via `PresentationEvent` (`ProjectileSpawned`, `ProjectilePierce`, `ProjectileImpact`, `ProjectileExpired`).

---

## 6. Arenas (`ReplicatedStorage/Assets/Arenas/<ActId>/<ArenaId>`)

- **Type:** `Model` with `PrimaryPart` = main playable floor (`ArenaFloor`, top surface at local `Y = 0`) and `WorldPivot = CFrame.identity` (floor origin).
- **Required Sub-Structure:**
  - **`Geometry`:** Walkable matte floor (`CanCollide = true, CanQuery = true`), `-X` / `+X` faux trail extensions (`CanCollide = false`), and at least one raised walkable ledge (`+4.5..+5.8` studs, `CanCollide = true, CanQuery = true`) beneath `EnemySpawn_2` (and optionally `EnemySpawn_5`) in `Combat` / `Elite` / `Boss` / `Start` rooms.
  - **`ClipWalls`:** Invisible perimeter walls (`Transparency = 1`, `CanCollide = true`, `CanQuery = true`, `CastShadow = false`) bounding `±LengthX/2` and `±DepthZ/2` so players and `PhaseBlink` dashes stay cleanly inside the 2.5D lane.
  - **`Backdrop`:** Low-poly matte silhouettes placed strictly along **`-Z`** (`CanCollide = false, CanQuery = false`). Keep **`+Z`** completely clear for the camera.
  - **`Markers` (`Folder`):** Anchored invisible `BasePart`s (`Transparency = 1`, `CanCollide = false`, `CanQuery = false`, `CastShadow = false`):

| Marker Name | Count / Required | Placement & Facing | Attributes |
| --- | --- | --- | --- |
| `PlayerSpawn_1..3` | 3 (min `PlayerSpawn_1`) | `-X` entry side, gently spread in `Z`, facing **`+X`** | — |
| `EnemySpawn_1..6` | 6 (min `EnemySpawn_1`) | `+X` combat side, spread across `X`/`Z`, facing **`-X`**; `EnemySpawn_2` on raised ledge in Combat/Elite/Start | `ElevationY: number` |
| `Interact_Anchor` | 1 | Center-right (`+X`, slight `-Z`), facing **`-X`** | — |
| `Exit_Portal` | 1 | Far `+X` edge (`Z = 0`), facing **`-X`** | — |
| `CameraBounds` | 1 (`BasePart` or `Folder`) | Arena center | `MinX: number`, `MaxX: number`, `MinZ: number`, `MaxZ: number` |

- **Runtime Attributes Stamped on `Workspace/ActiveArena` by `ArenaBridge`:**
  - `ActId: string` (resolved biome key, e.g., `"Act1_Forest"`, `"Act2_Dungeon"`)
  - `ActIndex: number`
  - `NodeId: string`
  - `NodeType: "Start" | "Combat" | "Elite" | "Event" | "Puzzle" | "Campfire" | "Boss"`
  - `ArenaId: string`
  - `RoomGeneration: number` (monotonic counter for camera snap on room change)
- **Runtime Events Emitted by `ArenaBridge` (`PresentationEvent`):**
  - `"ArenaLoaded"` — `{ ActId, ActIndex, NodeId, NodeType, ArenaId, RoomGeneration }`
  - `"InteractPromptTriggered"` (to triggering player) — `{ UserId, NodeId, NodeType, PropId, EncounterId, SfxKey }`
  - `"ExitPortalTriggered"` (to all clients) — `{ UserId, ActId, ActIndex, NodeId, NodeType, ArenaId, Phase, AvailableNextNodeIds, SfxKey }`

---

## 7. Props (`ReplicatedStorage/Assets/Props/<PropId>`)

- **Naming Conventions:**
  - Campfire: `"Campfire"`
  - Event shrines: `<EventId>` (e.g., `"Act1_Event_VerdantRuneShrine"`) or fallback `"Event_Shrine"`
  - Puzzle shrines: `<PuzzleId>` (e.g., `"Act1_Puzzle_WhisperingObelisks"`) or fallback `"Puzzle_Shrine"`
- **Contract:**
  - `Model` with `PrimaryPart` set, all structural parts `Anchored = true`, `WorldPivot` at floor bottom (`Y = 0`).
  - Contains a `PromptAnchor` `Attachment` positioned where the `ProximityPrompt` badge should float (`~3.0..3.6` studs above floor). If absent, `AssetRegistry:GetProp` creates one automatically on `PrimaryPart`.

---

## 8. Biomes & Future Vigil DLC Schema (`BiomePresentationRegistry.luau`)

Every Act/Biome (and future Vigil DLC pack) maps an `ActId` to a `BiomePresentationDef` (unregistered `ActId`s safely resolve to `"Default"`). New packs register at bootstrap via `BiomePresentationRegistry:RegisterBiome(actId, def)`.

```luau
export type ArenaNodeType = "Start" | "Combat" | "Elite" | "Event" | "Puzzle" | "Campfire" | "Boss"

export type BiomePresentationDef = {
    ActId: string,
    DisplayName: string,
    ArenaPools: { [ArenaNodeType]: { string } }, -- Deterministic seeded pick per (ActId, NodeType, NodeId, RunSeed)
    RoomDimensions: {
        [ArenaNodeType]: {
            LengthX: number,
            DepthZ: number,
            ElevationVariants: { number }, -- e.g. { 0, 4.8 } for ground + raised ledge
            SpawnSpreadZ: number,
            WallPadding: number,
        },
    },
    CameraDefaults: {
        OffsetZ: number,          -- Positive Z distance (looking toward -Z; SteepIso25D default ~26-28)
        HeightY: number,          -- Vertical height above player focus (SteepIso25D default ~32-34 for ~48°-52° downward pitch)
        LookAheadX: number,       -- Subtle X velocity look-ahead (default ~2.8-3.0)
        LookAheadZ: number,       -- Subtle Z velocity look-ahead (default ~2.0-2.2)
        Fov: number,              -- Field of view (45-46 for SteepIso25D readability; 52-54 for Side25D)
        PitchLookOffsetY: number, -- Vertical offset on look target (default ~1.4-1.5)
    },
    Side25DCameraDefaults: CameraDefaults?, -- Secondary flatter side-2.5D preset swapped live via F9 in Studio
    Atmosphere: {
        ClockTime: number,
        Brightness: number,
        Ambient: Color3,
        OutdoorAmbient: Color3,
        ColorShift_Top: Color3,
        FogColor: Color3,
        AtmosphereDensity: number,
        AtmosphereHaze: number,
        AtmosphereColor: Color3,
        AtmosphereDecay: Color3,
        ColorCorrectionSaturation: number,
        ColorCorrectionContrast: number,
        ColorCorrectionTint: Color3,
    },
    Palette: {
        FloorColor: Color3, FloorMaterial: Enum.Material,
        LaneTrimColor: Color3,
        TrailColor: Color3, TrailMaterial: Enum.Material,
        LedgeColor: Color3, LedgeMaterial: Enum.Material,
        BackdropPrimaryColor: Color3, BackdropSecondaryColor: Color3, BackdropMaterial: Enum.Material,
        AccentColor: Color3,
        StyleTag: "Forest" | "Dungeon" | "Default",
    },
}
```

### Built-In Biome Presets (Steep Isometric 2.5D Default + Open Clearing Dimensions)
- **Camera Defaults (`SteepIso25D` default; `Side25D` secondary via `F9` in Studio):**
  - `Act1_Forest` & `Default`: `HeightY = 34`, `OffsetZ = 28`, `Fov = 46`, `PitchLookOffsetY = 1.5`, `LookAheadX = 3.0`, `LookAheadZ = 2.2` (~49.3° downward pitch from `+Z` toward `-Z`, 1:1 WASD screen axes).
  - `Act2_Dungeon`: `HeightY = 32`, `OffsetZ = 26`, `Fov = 45`, `PitchLookOffsetY = 1.4`, `LookAheadX = 2.8`, `LookAheadZ = 2.0` (~49.7° downward pitch, slightly tighter crypt framing).
- **Room Dimensions (Open Clearing Proportions for 360° Dodging):**
  - `Act1_Forest` & `Default`: `Start = 56×40`, `Combat = 72×52`, `Elite = 82×58`, `Boss = 82×58`, `Campfire / Event / Puzzle = 58×44`.
  - `Act2_Dungeon`: `Start = 54×38`, `Combat = 68×48`, `Elite = 78×54`, `Boss = 80×56`, `Campfire / Event / Puzzle = 56×42`.
- **`Act1_Forest` Atmosphere:** Washed-out, matte overcast twilight forest (`ClockTime = 17.4`, low saturation `-0.24`, muted slate-moss fog, soft dusk lighting).
- **`Act2_Dungeon` Atmosphere:** Deeper muted stone-shadow crypt (`ClockTime = 20.5`, darker cool ambient, charcoal haze, higher contrast `0.14` for crisp silhouettes).
- **`Default` Atmosphere:** Safe neutral overcast twilight fallback for future Vigil DLC acts.

---

## 9. Blender MCP Export Checklist

When authoring assets in Blender for drop-in import to Roblox Studio (`FBX` / `GLB`):
1. **Scale & Units:** Author using Roblox stud scale (1 stud ≈ `0.28 m`; typical player character height ≈ `5.5` studs, standard weapon length `2.3–5.4` studs, open clearing floor `54–82` studs X by `38–58` studs Z).
2. **Axis & Orientation:** Apply transforms (`Ctrl+A` Rotation & Scale) before export. Export with **Y Up** for Roblox:
   - Weapons: blade/tip extends along **`+Y`**, grip handle at origin.
   - Monsters: front face points along **`-Z`** in Roblox space, feet resting on **`Y = 0`**.
   - Arenas: entry on **`-X`**, exit on **`+X`**, backdrop strictly on **`-Z`**, main playable floor top surface at **`Y = 0`**, camera side **`+Z`** unobstructed.
   - Props: resting flush on **`Y = 0`**, front facing **`-Z`** (rotated to face `-X` by `Interact_Anchor`).
3. **Art Direction:** Matte roughness (`0.75–0.95`), muted desaturated albedo (matching `Atmosphere` low-saturation presets), crisp low-poly silhouettes, and emissive/Neon accents reserved strictly for gameplay telegraphs, shrines, and active portals.
4. **Post-Import Setup in Studio:** Place inside `ReplicatedStorage/Assets/<Category>/...`, assign `Model.PrimaryPart` and `Model.WorldPivot`, verify required `Attachment`s / `Markers` above, and test immediately in Play Mode (`F6` to step rooms, `F7` to toggle free-cam orbit, `F8` to toggle presentation log, `F9` to swap `SteepIso25D` <-> `Side25D` camera presets).
