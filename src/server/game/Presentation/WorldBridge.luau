--!strict

-- Server World Bridge connecting headless combat entities to live 3D Roblox Workspace rigs:
--   1. Attachment -> Motor6D weapon rigging (WeaponGrip_R/L, VfxCenter, WeaponMotor_R; zero Roblox Tools).
--   2. Live HumanoidRootPart.CFrame -> entity.CFrame sync & MoveSpeed -> WalkSpeed with smooth Swing Commitment.
--   3. Crisp Dash (PhaseBlink safe raycasted teleport / standard AssemblyLinearVelocity impulse) & Knockback (zero BodyVelocity).
--   4. Monster mirroring in Workspace/ActiveEncounter with EntityId attributes, overhead BillboardGuis,
--      and Studio instant-test respawnable Training Dummies (12 studs ground + 18 studs elevated +5 on platform).
--   5. Throttled ~10Hz (plus immediate on vitals/equip changes) HUD sync reusing RunStateSync ({ Hud = ... }).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")
local Workspace = game:GetService("Workspace")

local AssetRegistry = require(ReplicatedStorage.Shared.Assets.AssetRegistry)
local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

local HitboxService = require(script.Parent.Parent.Combat.HitboxService)
local MotionService = require(script.Parent.Parent.Combat.MotionService)
local StatusEffectService = require(script.Parent.Parent.Combat.StatusEffectService)
local WeaponComboEngine = require(script.Parent.Parent.Combat.WeaponComboEngine)
local ScrollService = require(script.Parent.Parent.Systems.ScrollService)

local LiveHitboxAdapter = require(script.Parent.LiveHitboxAdapter)

export type EnemySpawnProvider = (slotIndex: number, entity: CombatTypes.Entity) -> CFrame?
export type PlayerSpawnProvider = (player: Player) -> CFrame?

export type HudSnapshot = {
	EntityId: string,
	CombatState: CombatTypes.CombatState,
	HP: number,
	MaxHP: number,
	Shield: number,
	Mana: number,
	MaxMana: number,
	Poise: number,
	MaxPoise: number,
	ComboStep: number,
	ComboMaxSteps: number,
	WeaponId: string?,
	ClassId: string?,
	RaceId: string?,
	RuneTiers: { [string]: number },
	ScrollIds: { string },
	ScrollTiers: { [string]: number },
	CooldownsRemaining: { [string]: number },
}

type SwingState = {
	StartTime: number,
	WindupSeconds: number,
	ActiveSeconds: number,
	RecoverySeconds: number,
	ActionKind: string,
	ComboStep: number,
	IsCritical: boolean,
	ActiveHand: CombatTypes.ActiveHand,
}

type ChargePoseState = {
	StartTime: number,
	MaxChargeSeconds: number,
	WeaponId: string,
}

type DashImpulseState = {
	Kind: "Dash" | "Lunge",
	DirectionXZ: Vector3,
	Distance: number,
	Duration: number,
	StartedAt: number,
	EndsAt: number,
	CruiseEndRatio: number,
	PeakSpeed: number,
	WallInset: number,
	Constraint: LinearVelocity?,
}

type MonsterImpulseState = {
	Velocity: Vector3,
	EndsAt: number,
}

type LiveLiftState = {
	EntityId: string,
	IsPlayer: boolean,
	AlignPosition: AlignPosition?,
	TargetY: number,
	FloorY: number,
	BottomOffset: number,
}

type IntendedFacingHint = {
	Direction: Vector3,
	ReceivedAt: number,
}

type PlayerRigBinding = {
	Player: Player,
	EntityId: string,
	Character: Model?,
	Humanoid: Humanoid?,
	RootPart: BasePart?,
	RightHand: BasePart?,
	WeaponGripR: Attachment?,
	WeaponMotor: Motor6D?,
	WeaponModel: Model?,
	LeftHand: BasePart?,
	WeaponGripL: Attachment?,
	WeaponMotorL: Motor6D?,
	WeaponModelL: Model?,
	WieldMode: CombatTypes.WieldMode,
	WeaponId: string?,
	LastWalkSpeed: number,
	LastHudSentAt: number,
	LastHudVitalsHash: string,
	CharacterAddedConn: RBXScriptConnection?,
	DiedConn: RBXScriptConnection?,
	BusHandles: { CombatTypes.DisconnectHandle },
}

type MonsterVisualEntry = {
	EntityId: string,
	Model: Model,
	PrimaryPart: BasePart,
	BaseCFrame: CFrame,
	RecoilOffset: Vector3,
	HpFill: Frame,
	HpLabel: TextLabel,
	ShieldFill: Frame,
	ShieldBar: Frame,
	PoiseFill: Frame,
	NameLabel: TextLabel,
	LastStateKey: string,
	DeathMarkedAt: number?,
}

type DummySpawnSpec = {
	ContentId: string,
	DisplayName: string,
	CFrame: CFrame,
	IsElevated: boolean,
}

local ENCOUNTER_FOLDER_NAME = "ActiveEncounter"
local EQUIPPED_WEAPON_NAME = "EquippedWeapon"
local EQUIPPED_WEAPON_L_NAME = "EquippedWeapon_L"
local WEAPON_MOTOR_NAME = "WeaponMotor_R"
local WEAPON_MOTOR_L_NAME = "WeaponMotor_L"
local HUD_SYNC_INTERVAL = 0.10 -- ~10Hz
local SWING_COMMITMENT_SPEED_MULT = 0.45
local PARRY_STANCE_SPEED_MULT = 0.35
local DUMMY_RESPAWN_SECONDS = 2.5
local MONSTER_DEATH_LINGER_SECONDS = 0.45
local FACING_HINT_TTL_SECONDS = 0.45
local YAW_ALIGNED_DOT_THRESHOLD = 0.995
local DASH_DISTANCE_STUDS = CombatConstants.Dash.Distance
local DASH_DURATION_SECONDS = CombatConstants.Dash.DurationSeconds
local DASH_ATTACK_CANCEL_RATIO = CombatConstants.Dash.AttackCancelRatio
local DASH_CRUISE_END_RATIO = 0.60
local LUNGE_CRUISE_END_RATIO = 0.35
local DASH_WALL_INSET_STUDS = 1.75
local LUNGE_WALL_INSET_STUDS = 1.50
local DASH_CONSTRAINT_NAME = "DashLinearVelocity"
local DASH_LINEAR_MAX_FORCE = 65000
local LIFT_CONSTRAINT_NAME = "MotionLiftAlignPosition"
local LIFT_ALIGN_MAX_FORCE = 120000
local ACTIVE_ARENA_NAME = "ActiveArena"
local ARENA_WALL_INSET_STUDS = 2.2
local MONSTER_LIFT_SMOOTH_RATE = 14.0

local FACING_SNAP_INTENTS: { [string]: boolean } = {
	M1 = true,
	M2 = true,
	M2Start = true,
	M2Release = true,
	Scroll1 = true,
	Scroll2 = true,
	Dash = true,
}

local _initialized = false
local _proceduralWeaponSwingEnabled = true
local _studioDummiesSpawned = false
local _startClearingActive = false
local _dummyGeneration = 0
local _enemySpawnSlotCounter = 0
local _enemySpawnProvider: EnemySpawnProvider? = nil
local _playerSpawnProvider: PlayerSpawnProvider? = nil
local _encounterFolder: Folder? = nil
local _runStateSyncRemote: RemoteEvent? = nil
local _presentationHandle: CombatTypes.DisconnectHandle? = nil
local _combatIntentConn: RBXScriptConnection? = nil

local _playerBindingsByUserId: { [number]: PlayerRigBinding } = {}
local _playerBindingsByEntityId: { [string]: PlayerRigBinding } = {}
local _intendedFacingByEntityId: { [string]: IntendedFacingHint } = {}
local _lastDashDirByEntityId: { [string]: Vector3 } = {}
local _swingByEntityId: { [string]: SwingState } = {}
local _chargePoseByEntityId: { [string]: ChargePoseState } = {}
local _dashImpulseByEntityId: { [string]: DashImpulseState } = {}
local _monsterImpulseByEntityId: { [string]: MonsterImpulseState } = {}
local _liveLiftByEntityId: { [string]: LiveLiftState } = {}
local _hudDirtyByEntityId: { [string]: boolean } = {}
local _monsterVisualsById: { [string]: MonsterVisualEntry } = {}
local _dummySpecsByEntityId: { [string]: DummySpawnSpec } = {}
local _assignedMonsterSlotByEntityId: { [string]: number } = {}

local function getOrCreateEncounterFolder(): Folder
	if _encounterFolder ~= nil and _encounterFolder.Parent ~= nil then
		return _encounterFolder
	end
	local existing = Workspace:FindFirstChild(ENCOUNTER_FOLDER_NAME)
	if existing ~= nil and existing:IsA("Folder") then
		_encounterFolder = existing
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = ENCOUNTER_FOLDER_NAME
	folder.Parent = Workspace
	_encounterFolder = folder
	return folder
end

local function ensureAttachment(parent: BasePart, name: string, cf: CFrame): Attachment
	local existing = parent:FindFirstChild(name)
	if existing ~= nil and existing:IsA("Attachment") then
		return existing
	end
	local att = Instance.new("Attachment")
	att.Name = name
	att.CFrame = cf
	att.Parent = parent
	return att
end

local function findHandPart(character: Model, side: "Right" | "Left"): (BasePart?, boolean)
	local r15Name = side .. "Hand"
	local r15Part = character:FindFirstChild(r15Name)
	if r15Part ~= nil and r15Part:IsA("BasePart") then
		return r15Part, true
	end
	local r6Name = side .. " Arm"
	local r6Part = character:FindFirstChild(r6Name)
	if r6Part ~= nil and r6Part:IsA("BasePart") then
		return r6Part, false
	end
	return nil, false
end

local function isFiniteNumber(n: number): boolean
	return n == n and math.abs(n) ~= math.huge
end

local function flattenXZ(vec: Vector3): Vector3
	if not isFiniteNumber(vec.X) or not isFiniteNumber(vec.Z) then
		return Vector3.new(0, 0, -1)
	end
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return Vector3.new(0, 0, -1)
end

local function tryFlattenXZ(vec: Vector3): Vector3?
	if not isFiniteNumber(vec.X) or not isFiniteNumber(vec.Z) then
		return nil
	end
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return nil
end

-- Immediately orients a player's HumanoidRootPart XZ yaw (and entity.CFrame) toward their intended
-- 360° facing direction on attack/scroll start. Skips redundant server hrp.CFrame writes when already
-- aligned and preserves linear velocity while zeroing angular velocity so walls/enemies never induce spin.
local function snapPlayerFacingXZ(entityId: string, overrideDir: Vector3?, skipHrpWrite: boolean?): ()
	local binding = _playerBindingsByEntityId[entityId]
	local entity = EntityManager:GetEntity(entityId)
	if binding == nil or entity == nil then
		return
	end
	if entity.CombatState == "Dead" or entity.CombatState == "Staggered" or entity.HP <= 0 then
		return
	end

	local hrp = binding.RootPart
	if hrp == nil or hrp.Parent == nil then
		return
	end

	local dirXZ: Vector3? = if overrideDir ~= nil then tryFlattenXZ(overrideDir) else nil
	if dirXZ == nil then
		local hint = _intendedFacingByEntityId[entityId]
		if hint ~= nil and (os.clock() - hint.ReceivedAt) <= FACING_HINT_TTL_SECONDS then
			dirXZ = hint.Direction
		end
	end
	if dirXZ == nil then
		return
	end

	local pos = hrp.Position
	local snappedCF = CFrame.lookAt(pos, pos + dirXZ, Vector3.yAxis)
	if skipHrpWrite ~= true then
		local currentLook = flattenXZ(hrp.CFrame.LookVector)
		if currentLook:Dot(dirXZ) < YAW_ALIGNED_DOT_THRESHOLD then
			local prevVel = hrp.AssemblyLinearVelocity
			hrp.CFrame = snappedCF
			hrp.AssemblyLinearVelocity = prevVel
		end
		hrp.AssemblyAngularVelocity = Vector3.zero
	end
	entity.CFrame = snappedCF
end

local function computeEasedMotionSpeed(motion: DashImpulseState, now: number): number
	local progress = math.clamp((now - motion.StartedAt) / math.max(0.01, motion.Duration), 0, 1)
	if progress >= 1 then
		return 0
	end
	local cruise = motion.CruiseEndRatio
	if progress <= cruise then
		return motion.PeakSpeed
	end
	local decelT = math.clamp((progress - cruise) / math.max(0.01, 1 - cruise), 0, 1)
	return motion.PeakSpeed * (1 - decelT)
end

local function buildWallRaycastParams(character: Model?): RaycastParams
	local rayParams = RaycastParams.new()
	rayParams.FilterType = Enum.RaycastFilterType.Exclude
	rayParams.RespectCanCollide = true
	local exclude: { Instance } = {}
	if character ~= nil then
		table.insert(exclude, character)
	end
	local enc = Workspace:FindFirstChild(ENCOUNTER_FOLDER_NAME)
	if enc ~= nil then
		table.insert(exclude, enc)
	end
	local projFolder = Workspace:FindFirstChild("CombatProjectiles")
	if projFolder ~= nil then
		table.insert(exclude, projFolder)
	end
	local vfxFolder = Workspace:FindFirstChild("CombatVfx")
	if vfxFolder ~= nil then
		table.insert(exclude, vfxFolder)
	end
	local activeArena = Workspace:FindFirstChild(ACTIVE_ARENA_NAME)
	if activeArena ~= nil then
		for _, ignoreName in ipairs({ "Backdrop", "Markers", "Interactables", "ExitPortalVisual" }) do
			local sub = activeArena:FindFirstChild(ignoreName)
			if sub ~= nil then
				table.insert(exclude, sub)
			end
		end
	end
	rayParams.FilterDescendantsInstances = exclude
	return rayParams
end

local function clearDashMotion(entityId: string, hrpOverride: BasePart?, stopVelocity: boolean?): ()
	local activeDash = _dashImpulseByEntityId[entityId]
	if activeDash ~= nil then
		if activeDash.Constraint ~= nil and activeDash.Constraint.Parent ~= nil then
			activeDash.Constraint:Destroy()
		end
		_dashImpulseByEntityId[entityId] = nil
	end

	local hrp = hrpOverride
	if hrp == nil then
		local binding = _playerBindingsByEntityId[entityId]
		if binding ~= nil then
			hrp = binding.RootPart
		end
	end
	if hrp ~= nil and hrp.Parent ~= nil then
		local existing = hrp:FindFirstChild(DASH_CONSTRAINT_NAME)
		if existing ~= nil then
			existing:Destroy()
		end
		if stopVelocity == true and not hrp.Anchored then
			local curVel = hrp.AssemblyLinearVelocity
			hrp.AssemblyLinearVelocity = Vector3.new(0, curVel.Y, 0)
			hrp.AssemblyAngularVelocity = Vector3.zero
		end
	end
end

local function startBoundedLinearMotion(
	entityId: string,
	hrp: BasePart,
	character: Model?,
	rawDirXZ: Vector3,
	distance: number,
	duration: number,
	kind: "Dash" | "Lunge"
): boolean
	if hrp.Anchored then
		return false
	end

	local dirXZ = tryFlattenXZ(rawDirXZ)
	if dirXZ == nil or distance <= 0.05 or duration <= 0.01 then
		clearDashMotion(entityId, hrp, true)
		return false
	end

	-- Clean replacement: never stack overlapping Dash/Lunge movers.
	clearDashMotion(entityId, hrp, false)

	local wallInset = if kind == "Dash" then DASH_WALL_INSET_STUDS else LUNGE_WALL_INSET_STUDS
	local rayParams = buildWallRaycastParams(character)
	local wallHit = Workspace:Raycast(hrp.Position, dirXZ * (distance + wallInset), rayParams)
	local safeDistance = distance
	if wallHit ~= nil then
		safeDistance = math.max(0, (wallHit.Position - hrp.Position).Magnitude - wallInset)
	end
	if safeDistance <= 0.15 then
		clearDashMotion(entityId, hrp, true)
		return false
	end

	local cruiseEndRatio = if kind == "Dash" then DASH_CRUISE_END_RATIO else LUNGE_CRUISE_END_RATIO
	local areaFactor = 0.5 * (1 + cruiseEndRatio)
	local peakSpeed = safeDistance / (duration * areaFactor)
	if kind == "Dash" then
		peakSpeed = math.clamp(peakSpeed, 28, 92)
	else
		peakSpeed = math.clamp(peakSpeed, 14, 52)
	end

	local rootAttachment = ensureAttachment(hrp, "VfxCenter", CFrame.identity)
	local lv = Instance.new("LinearVelocity")
	lv.Name = DASH_CONSTRAINT_NAME
	lv.Attachment0 = rootAttachment
	lv.RelativeTo = Enum.ActuatorRelativeTo.World
	lv.VelocityConstraintMode = Enum.VelocityConstraintMode.Plane
	lv.PrimaryTangentAxis = Vector3.xAxis
	lv.SecondaryTangentAxis = Vector3.zAxis
	lv.PlaneVelocity = Vector2.new(dirXZ.X * peakSpeed, dirXZ.Z * peakSpeed)
	lv.ForceLimitMode = Enum.ForceLimitMode.Magnitude
	lv.MaxForce = DASH_LINEAR_MAX_FORCE
	lv.Parent = hrp

	hrp.AssemblyAngularVelocity = Vector3.zero

	local now = os.clock()
	_dashImpulseByEntityId[entityId] = {
		Kind = kind,
		DirectionXZ = dirXZ,
		Distance = safeDistance,
		Duration = duration,
		StartedAt = now,
		EndsAt = now + duration,
		CruiseEndRatio = cruiseEndRatio,
		PeakSpeed = peakSpeed,
		WallInset = wallInset,
		Constraint = lv,
	}
	return true
end

local function recordCombatIntentFacingHint(player: Player, rawIntent: unknown, rawPayload: unknown): ()
	if typeof(rawIntent) ~= "string" or not FACING_SNAP_INTENTS[rawIntent] then
		return
	end
	if typeof(rawPayload) ~= "table" then
		return
	end

	local binding = _playerBindingsByUserId[player.UserId]
	if binding == nil then
		return
	end

	local tbl = rawPayload :: { [string]: unknown }
	local dirXZ: Vector3? = nil

	local rawDir = tbl["Direction"]
	if typeof(rawDir) == "Vector3" then
		dirXZ = tryFlattenXZ(rawDir :: Vector3)
	end

	if dirXZ == nil then
		local rawTarget = tbl["TargetPosition"]
		local hrp = binding.RootPart
		if typeof(rawTarget) == "Vector3" and hrp ~= nil and hrp.Parent ~= nil then
			dirXZ = tryFlattenXZ((rawTarget :: Vector3) - hrp.Position)
		end
	end

	if dirXZ ~= nil then
		_intendedFacingByEntityId[binding.EntityId] = {
			Direction = dirXZ,
			ReceivedAt = os.clock(),
		}
	end
end

local function cloneNumberMap(source: { [string]: number }): { [string]: number }
	local copy: { [string]: number } = {}
	for k, v in pairs(source) do
		copy[k] = v
	end
	return copy
end

local function buildHudSnapshot(entity: CombatTypes.Entity, now: number): HudSnapshot
	local cooldownsRemaining: { [string]: number } = {}
	for key, expiresAt in pairs(entity.Cooldowns) do
		local rem = math.max(0, expiresAt - now)
		if rem > 0.01 then
			cooldownsRemaining[key] = rem
		end
	end

	local comboMaxSteps = 3
	local weaponDef = WeaponComboEngine:GetWeaponDef(entity.Equipped.WeaponId)
	if weaponDef ~= nil and #weaponDef.ComboSteps > 0 then
		comboMaxSteps = #weaponDef.ComboSteps
	end

	return {
		EntityId = entity.Id,
		CombatState = entity.CombatState,
		HP = math.floor(entity.HP + 0.5),
		MaxHP = math.floor(entity.MaxHP + 0.5),
		Shield = math.floor(entity.Shield + 0.5),
		Mana = math.floor(entity.Mana + 0.5),
		MaxMana = math.floor(entity.MaxMana + 0.5),
		Poise = math.floor(entity.Poise + 0.5),
		MaxPoise = math.floor(entity.MaxPoise + 0.5),
		ComboStep = entity.ComboStep,
		ComboMaxSteps = comboMaxSteps,
		WeaponId = entity.Equipped.WeaponId,
		ClassId = entity.Equipped.ClassId,
		RaceId = entity.Equipped.RaceId,
		RuneTiers = cloneNumberMap(entity.Equipped.RuneTiers),
		ScrollIds = table.clone(entity.Equipped.ScrollIds),
		ScrollTiers = cloneNumberMap(entity.Equipped.ScrollTiers),
		CooldownsRemaining = cooldownsRemaining,
	}
end

local function computeVitalsHash(entity: CombatTypes.Entity): string
	return string.format(
		"%d|%d|%d|%d|%d|%d|%d|%s|%s|%d|%d",
		math.floor(entity.HP + 0.5),
		math.floor(entity.MaxHP + 0.5),
		math.floor(entity.Shield + 0.5),
		math.floor(entity.Mana + 0.5),
		math.floor(entity.Poise + 0.5),
		entity.ComboStep,
		#entity.Equipped.ScrollIds,
		entity.CombatState,
		entity.Equipped.WeaponId or "",
		#entity.Equipped.RuneIds,
		math.floor(entity.MaxMana + 0.5)
	)
end

local function pushHudForBinding(binding: PlayerRigBinding, now: number): ()
	local entity = EntityManager:GetEntity(binding.EntityId)
	if entity == nil then
		return
	end
	local remote: RemoteEvent
	if _runStateSyncRemote ~= nil then
		remote = _runStateSyncRemote
	else
		remote = Remotes.GetGameRemotes().RunStateSync
		_runStateSyncRemote = remote
	end

	local snapshot = buildHudSnapshot(entity, now)
	binding.LastHudSentAt = now
	binding.LastHudVitalsHash = computeVitalsHash(entity)
	_hudDirtyByEntityId[entity.Id] = nil

	remote:FireClient(binding.Player, {
		Hud = snapshot,
	})
end

local function markEntityHudDirty(entityId: string?): ()
	if entityId ~= nil and entityId ~= "" then
		_hudDirtyByEntityId[entityId] = true
	end
end

local function clearEquippedWeaponVisual(binding: PlayerRigBinding): ()
	if binding.WeaponMotor ~= nil then
		if binding.WeaponMotor.Parent ~= nil then
			binding.WeaponMotor:Destroy()
		end
		binding.WeaponMotor = nil
	end
	if binding.WeaponModel ~= nil then
		if binding.WeaponModel.Parent ~= nil then
			binding.WeaponModel:Destroy()
		end
		binding.WeaponModel = nil
	end
	if binding.WeaponMotorL ~= nil then
		if binding.WeaponMotorL.Parent ~= nil then
			binding.WeaponMotorL:Destroy()
		end
		binding.WeaponMotorL = nil
	end
	if binding.WeaponModelL ~= nil then
		if binding.WeaponModelL.Parent ~= nil then
			binding.WeaponModelL:Destroy()
		end
		binding.WeaponModelL = nil
	end
	binding.WieldMode = "Single"
	binding.WeaponId = nil
end

local function equipWeaponOnBinding(binding: PlayerRigBinding, weaponId: string?): ()
	local character = binding.Character
	local rightHand = binding.RightHand
	local weaponGripR = binding.WeaponGripR
	local leftHand = binding.LeftHand
	local weaponGripL = binding.WeaponGripL
	if character == nil or character.Parent == nil or rightHand == nil or rightHand.Parent == nil or weaponGripR == nil then
		return
	end

	-- Remove any stale weapons or motors on this character (both hands).
	clearEquippedWeaponVisual(binding)
	local existingWeapon = character:FindFirstChild(EQUIPPED_WEAPON_NAME)
	if existingWeapon ~= nil then
		existingWeapon:Destroy()
	end
	local existingWeaponL = character:FindFirstChild(EQUIPPED_WEAPON_L_NAME)
	if existingWeaponL ~= nil then
		existingWeaponL:Destroy()
	end
	local existingMotor = rightHand:FindFirstChild(WEAPON_MOTOR_NAME)
	if existingMotor ~= nil then
		existingMotor:Destroy()
	end
	if leftHand ~= nil then
		local existingMotorL = leftHand:FindFirstChild(WEAPON_MOTOR_L_NAME)
		if existingMotorL ~= nil then
			existingMotorL:Destroy()
		end
	end

	if weaponId == nil or weaponId == "" then
		LiveHitboxAdapter:BindWeaponModel(binding.EntityId, nil, nil)
		return
	end

	local weaponModel = AssetRegistry:GetWeaponModel(weaponId)
	weaponModel.Name = EQUIPPED_WEAPON_NAME
	weaponModel:SetAttribute("WeaponId", weaponId)
	weaponModel:SetAttribute("OwnerEntityId", binding.EntityId)
	weaponModel:SetAttribute("Hand", "Right")

	local primary = weaponModel.PrimaryPart
	if primary == nil then
		weaponModel:Destroy()
		LiveHitboxAdapter:BindWeaponModel(binding.EntityId, nil, nil)
		return
	end

	local weaponGrip = AssetRegistry:GetAttachment(weaponModel, "Grip")
	local gripCFrame = if weaponGrip ~= nil then weaponGrip.CFrame else CFrame.identity

	-- Snap initial world CFrame before parenting & attaching Motor6D to prevent first-frame flicker.
	weaponModel:PivotTo(rightHand.CFrame * weaponGripR.CFrame * gripCFrame:Inverse())
	weaponModel.Parent = character

	local motor = Instance.new("Motor6D")
	motor.Name = WEAPON_MOTOR_NAME
	motor.Part0 = rightHand
	motor.Part1 = primary
	motor.C0 = weaponGripR.CFrame
	motor.C1 = gripCFrame
	motor.Parent = rightHand

	binding.WeaponModel = weaponModel
	binding.WeaponMotor = motor
	binding.WeaponId = weaponId

	local weaponDef = WeaponComboEngine:GetWeaponDef(weaponId)
	local wieldMode: CombatTypes.WieldMode = if weaponDef ~= nil and weaponDef.WieldMode == "Dual" then "Dual" else "Single"
	binding.WieldMode = wieldMode

	local weaponModelL: Model? = nil
	if wieldMode == "Dual" and leftHand ~= nil and leftHand.Parent ~= nil and weaponGripL ~= nil then
		local offHand = AssetRegistry:GetWeaponModel(weaponId)
		offHand.Name = EQUIPPED_WEAPON_L_NAME
		offHand:SetAttribute("WeaponId", weaponId)
		offHand:SetAttribute("OwnerEntityId", binding.EntityId)
		offHand:SetAttribute("Hand", "Left")

		local primaryL = offHand.PrimaryPart
		if primaryL ~= nil then
			local weaponGripAttL = AssetRegistry:GetAttachment(offHand, "Grip")
			local gripCFrameL = if weaponGripAttL ~= nil then weaponGripAttL.CFrame else CFrame.identity
			local mirrorRot = CFrame.Angles(0, math.pi, 0)

			offHand:PivotTo(leftHand.CFrame * weaponGripL.CFrame * mirrorRot * gripCFrameL:Inverse())
			offHand.Parent = character

			local motorL = Instance.new("Motor6D")
			motorL.Name = WEAPON_MOTOR_L_NAME
			motorL.Part0 = leftHand
			motorL.Part1 = primaryL
			motorL.C0 = weaponGripL.CFrame * mirrorRot
			motorL.C1 = gripCFrameL
			motorL.Parent = leftHand

			binding.WeaponModelL = offHand
			binding.WeaponMotorL = motorL
			weaponModelL = offHand
		else
			offHand:Destroy()
		end
	end

	LiveHitboxAdapter:BindWeaponModel(binding.EntityId, weaponModel, weaponModelL)
end

-- Computes procedural Motor6D C0 offset during a melee/cast swing so graybox weapons visually swing
-- AND sweep their ShapecastHitbox DmgPoints cleanly across the front arc even with placeholder AnimKeys.
local function computeProceduralSwingOffset(swing: SwingState, elapsed: number, hand: ("Right" | "Left")?): CFrame
	local windup = math.max(0.03, swing.WindupSeconds)
	local active = math.max(0.05, swing.ActiveSeconds)
	local recovery = math.max(0.05, swing.RecoverySeconds)

	local sideSign = if hand == "Left" then -1 else 1
	local isEvenStep = (swing.ComboStep % 2) == 0
	local isM2 = swing.ActionKind == "M2"
	local isCrit = swing.IsCritical

	local startYaw = (if isM2 then math.rad(12) elseif isEvenStep then math.rad(72) else math.rad(-68)) * sideSign
	local endYaw = (if isM2 then math.rad(-18) elseif isEvenStep then math.rad(-78) else math.rad(78)) * sideSign
	local windupPitch = if isM2 then math.rad(42) elseif isCrit then math.rad(35) else math.rad(18)
	local activePitch = if isM2 then math.rad(-25) else math.rad(-10)
	local reachZ = if isM2 then -2.4 elseif isCrit then -2.0 else -1.55

	if elapsed < windup then
		local t = math.clamp(elapsed / windup, 0, 1)
		local ease = t * t
		return CFrame.new(0, 0.35 * ease, 0.45 * ease)
			* CFrame.Angles(windupPitch * ease, startYaw * ease, 0)
	elseif elapsed < windup + active then
		local t = math.clamp((elapsed - windup) / active, 0, 1)
		-- Fast snap through the front cleave arc.
		local sweep = 1 - (1 - t) * (1 - t)
		local yaw = startYaw + (endYaw - startYaw) * sweep
		local pitch = windupPitch + (activePitch - windupPitch) * sweep
		local forwardReach = reachZ * math.sin(math.pi * math.clamp(0.15 + sweep * 0.85, 0, 1))
		local lateralX = -math.sin(yaw) * 0.85
		return CFrame.new(lateralX, 0.25, forwardReach)
			* CFrame.Angles(pitch, yaw, math.rad(if isEvenStep then 18 else -18) * sideSign)
	else
		local t = math.clamp((elapsed - windup - active) / recovery, 0, 1)
		local inv = 1 - t
		return CFrame.new(0, 0.1 * inv, reachZ * 0.25 * inv)
			* CFrame.Angles(activePitch * inv, endYaw * inv, 0)
	end
end

local function computeProceduralChargeOffset(elapsed: number, maxChargeSeconds: number, now: number, hand: "Right" | "Left"): CFrame
	local alpha = math.clamp(elapsed / math.max(0.05, maxChargeSeconds), 0, 1)
	local sideSign = if hand == "Left" then -1 else 1
	local tremble = math.sin(now * 48) * 0.045 * alpha
	return CFrame.new(0.18 * alpha * sideSign, 0.28 * alpha + tremble, 0.58 * alpha)
		* CFrame.Angles(math.rad(28 * alpha) + tremble, math.rad(14 * alpha) * sideSign, 0)
end

local function createMonsterBillboard(primary: BasePart, displayName: string, tier: string): (
	Frame,
	TextLabel,
	Frame,
	Frame,
	Frame,
	TextLabel
)
	local billboard = Instance.new("BillboardGui")
	billboard.Name = "OverheadStatus"
	billboard.Size = UDim2.fromOffset(172, 54)
	billboard.StudsOffset = Vector3.new(0, primary.Size.Y * 0.5 + 2.8, 0)
	billboard.AlwaysOnTop = true
	billboard.MaxDistance = 95
	billboard.Adornee = primary
	billboard.Parent = primary

	local root = Instance.new("Frame")
	root.Name = "Container"
	root.Size = UDim2.fromScale(1, 1)
	root.BackgroundColor3 = Color3.fromRGB(16, 18, 24)
	root.BackgroundTransparency = 0.28
	root.BorderSizePixel = 0
	root.Parent = billboard

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 6)
	corner.Parent = root

	local stroke = Instance.new("UIStroke")
	stroke.Color = if tier == "Boss"
		then Color3.fromRGB(220, 140, 255)
		elseif tier == "Elite" then Color3.fromRGB(245, 196, 82)
		else Color3.fromRGB(70, 78, 92)
	stroke.Thickness = 1.2
	stroke.Parent = root

	local nameLabel = Instance.new("TextLabel")
	nameLabel.Name = "NameLabel"
	nameLabel.Size = UDim2.new(1, -8, 0, 16)
	nameLabel.Position = UDim2.fromOffset(4, 2)
	nameLabel.BackgroundTransparency = 1
	nameLabel.Font = Enum.Font.GothamBold
	nameLabel.Text = displayName
	nameLabel.TextColor3 = Color3.fromRGB(242, 244, 248)
	nameLabel.TextSize = 12
	nameLabel.TextTruncate = Enum.TextTruncate.AtEnd
	nameLabel.Parent = root

	local hpBar = Instance.new("Frame")
	hpBar.Name = "HpBar"
	hpBar.Size = UDim2.new(1, -12, 0, 13)
	hpBar.Position = UDim2.fromOffset(6, 20)
	hpBar.BackgroundColor3 = Color3.fromRGB(40, 20, 24)
	hpBar.BorderSizePixel = 0
	hpBar.Parent = root

	local hpCorner = Instance.new("UICorner")
	hpCorner.CornerRadius = UDim.new(0, 3)
	hpCorner.Parent = hpBar

	local hpFill = Instance.new("Frame")
	hpFill.Name = "Fill"
	hpFill.Size = UDim2.fromScale(1, 1)
	hpFill.BackgroundColor3 = Color3.fromRGB(222, 68, 72)
	hpFill.BorderSizePixel = 0
	hpFill.Parent = hpBar

	local hpFillCorner = Instance.new("UICorner")
	hpFillCorner.CornerRadius = UDim.new(0, 3)
	hpFillCorner.Parent = hpFill

	local hpLabel = Instance.new("TextLabel")
	hpLabel.Name = "HpText"
	hpLabel.Size = UDim2.fromScale(1, 1)
	hpLabel.BackgroundTransparency = 1
	hpLabel.Font = Enum.Font.GothamMedium
	hpLabel.Text = "100 / 100"
	hpLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
	hpLabel.TextSize = 10
	hpLabel.ZIndex = 2
	hpLabel.Parent = hpBar

	local shieldBar = Instance.new("Frame")
	shieldBar.Name = "ShieldBar"
	shieldBar.Size = UDim2.new(1, -12, 0, 4)
	shieldBar.Position = UDim2.fromOffset(6, 35)
	shieldBar.BackgroundColor3 = Color3.fromRGB(24, 46, 58)
	shieldBar.BorderSizePixel = 0
	shieldBar.Visible = false
	shieldBar.Parent = root

	local shieldFill = Instance.new("Frame")
	shieldFill.Name = "Fill"
	shieldFill.Size = UDim2.fromScale(0, 1)
	shieldFill.BackgroundColor3 = Color3.fromRGB(95, 220, 255)
	shieldFill.BorderSizePixel = 0
	shieldFill.Parent = shieldBar

	local poiseBar = Instance.new("Frame")
	poiseBar.Name = "PoiseBar"
	poiseBar.Size = UDim2.new(1, -12, 0, 6)
	poiseBar.Position = UDim2.fromOffset(6, 42)
	poiseBar.BackgroundColor3 = Color3.fromRGB(48, 38, 18)
	poiseBar.BorderSizePixel = 0
	poiseBar.Parent = root

	local poiseCorner = Instance.new("UICorner")
	poiseCorner.CornerRadius = UDim.new(0, 2)
	poiseCorner.Parent = poiseBar

	local poiseFill = Instance.new("Frame")
	poiseFill.Name = "Fill"
	poiseFill.Size = UDim2.fromScale(1, 1)
	poiseFill.BackgroundColor3 = Color3.fromRGB(242, 188, 66)
	poiseFill.BorderSizePixel = 0
	poiseFill.Parent = poiseBar

	return hpFill, hpLabel, shieldFill, shieldBar, poiseFill, nameLabel
end

local function resolveMonsterDisplayMetadata(entity: CombatTypes.Entity): (string, "Normal" | "Elite" | "Boss", string?)
	local dummySpec = _dummySpecsByEntityId[entity.Id]
	if dummySpec ~= nil then
		return dummySpec.DisplayName, "Normal", nil
	end

	local contentId = entity.ContentId or "Monster"
	local displayName = contentId
	local tier: "Normal" | "Elite" | "Boss" = "Normal"
	local eliteElement: string? = nil

	if ContentRegistry:GetCategory(contentId) == "Monsters" then
		local raw = ContentRegistry:GetById(contentId)
		if raw ~= nil then
			local def = (raw :: unknown) :: ContentTypes.MonsterDef
			displayName = def.Name
			tier = def.Tier
		end
	end

	for tagName, flag in pairs(entity.Tags) do
		if flag and string.sub(tagName, 1, 13) == "EliteElement_" then
			eliteElement = string.sub(tagName, 14)
			if tier == "Normal" then
				tier = "Elite"
			end
		end
	end
	if entity.Tags["Boss"] == true then
		tier = "Boss"
	end

	if eliteElement ~= nil then
		displayName = string.format("[%s] %s", eliteElement, displayName)
	end

	return displayName, tier, eliteElement
end

local function updateMonsterBillboard(entry: MonsterVisualEntry, entity: CombatTypes.Entity): ()
	local hpInt = math.floor(entity.HP + 0.5)
	local maxHpInt = math.max(1, math.floor(entity.MaxHP + 0.5))
	local shieldInt = math.floor(entity.Shield + 0.5)
	local poiseInt = math.floor(entity.Poise + 0.5)
	local _maxPoiseInt = math.max(1, math.floor(entity.MaxPoise + 0.5))

	local stateKey = string.format("%d|%d|%d|%d|%s", hpInt, maxHpInt, shieldInt, poiseInt, entity.CombatState)
	if entry.LastStateKey == stateKey then
		return
	end
	entry.LastStateKey = stateKey

	local hpRatio = math.clamp(entity.HP / math.max(1, entity.MaxHP), 0, 1)
	entry.HpFill.Size = UDim2.fromScale(hpRatio, 1)
	if shieldInt > 0 then
		entry.HpLabel.Text = string.format("%d/%d (+%d)", hpInt, maxHpInt, shieldInt)
		entry.ShieldBar.Visible = true
		entry.ShieldFill.Size = UDim2.fromScale(math.clamp(entity.Shield / math.max(1, entity.MaxHP), 0, 1), 1)
	else
		entry.HpLabel.Text = string.format("%d / %d", hpInt, maxHpInt)
		entry.ShieldBar.Visible = false
	end

	local poiseRatio = if entity.MaxPoise > 0 then math.clamp(entity.Poise / entity.MaxPoise, 0, 1) else 0
	entry.PoiseFill.Size = UDim2.fromScale(poiseRatio, 1)
	entry.PoiseFill.BackgroundColor3 = if entity.CombatState == "Staggered"
		then Color3.fromRGB(255, 92, 92)
		else Color3.fromRGB(242, 188, 66)

	local baseName = entry.Model:GetAttribute("DisplayName")
	if typeof(baseName) == "string" then
		entry.NameLabel.Text = if entity.CombatState == "Staggered" then (baseName .. " [STAGGERED]") else baseName
	end
end

local function computeModelBottomOffset(model: Model, primary: BasePart): number
	local bbCF, bbSize = model:GetBoundingBox()
	local bottomY = bbCF.Position.Y - bbSize.Y * 0.5
	return math.max(primary.Size.Y * 0.5, primary.Position.Y - bottomY)
end

local function alignCFrameToSurface(surfaceCF: CFrame, bottomOffset: number): CFrame
	return CFrame.new(surfaceCF.Position + Vector3.new(0, bottomOffset, 0)) * surfaceCF.Rotation
end

local function ensureMonsterMirrored(entity: CombatTypes.Entity): MonsterVisualEntry?
	local existing = _monsterVisualsById[entity.Id]
	if existing ~= nil then
		if existing.Model.Parent == nil then
			_monsterVisualsById[entity.Id] = nil
		else
			updateMonsterBillboard(existing, entity)
			return existing
		end
	end

	if entity.CombatState == "Dead" or entity.HP <= 0 then
		return nil
	end

	local displayName, tier, eliteElement = resolveMonsterDisplayMetadata(entity)
	local isDummy = entity.Tags["TrainingDummy"] == true
	local model = AssetRegistry:GetMonsterModel(entity.ContentId or "DefaultMonster", {
		Tier = tier,
		EliteElement = eliteElement,
		DisplayName = displayName,
		IsTrainingDummy = isDummy,
	})
	model.Name = entity.Id
	model:SetAttribute("EntityId", entity.Id)
	model:SetAttribute("MonsterId", entity.ContentId or "Monster")
	model:SetAttribute("DisplayName", displayName)

	local primary = model.PrimaryPart
	if primary == nil then
		model:Destroy()
		return nil
	end

	-- Keep graybox/mirror monster PrimaryPart anchored in Pass 1/2A so static encounters & dummies stand cleanly on platforms.
	primary.Anchored = true

	-- Route non-dummy encounter monsters onto the active arena's EnemySpawn_1..6 markers (syncing both rig and entity.CFrame).
	local enemySpawnProvider = _enemySpawnProvider
	if not isDummy and enemySpawnProvider ~= nil and _assignedMonsterSlotByEntityId[entity.Id] == nil then
		_enemySpawnSlotCounter += 1
		local slotIndex = _enemySpawnSlotCounter
		_assignedMonsterSlotByEntityId[entity.Id] = slotIndex
		local rawSpawnCF = enemySpawnProvider(slotIndex, entity)
		if rawSpawnCF ~= nil then
			local bottomOffset = computeModelBottomOffset(model, primary)
			entity.CFrame = alignCFrameToSurface(rawSpawnCF, bottomOffset)
		end
	end

	model:PivotTo(entity.CFrame)
	model.Parent = getOrCreateEncounterFolder()

	local hpFill, hpLabel, shieldFill, shieldBar, poiseFill, nameLabel =
		createMonsterBillboard(primary, displayName, tier)

	local entry: MonsterVisualEntry = {
		EntityId = entity.Id,
		Model = model,
		PrimaryPart = primary,
		BaseCFrame = entity.CFrame,
		RecoilOffset = Vector3.zero,
		HpFill = hpFill,
		HpLabel = hpLabel,
		ShieldFill = shieldFill,
		ShieldBar = shieldBar,
		PoiseFill = poiseFill,
		NameLabel = nameLabel,
		LastStateKey = "",
		DeathMarkedAt = nil,
	}

	_monsterVisualsById[entity.Id] = entry
	LiveHitboxAdapter:BindEntityModel(entity.Id, model)
	updateMonsterBillboard(entry, entity)
	return entry
end

local function destroyMonsterVisual(entityId: string): ()
	_assignedMonsterSlotByEntityId[entityId] = nil
	_monsterImpulseByEntityId[entityId] = nil
	local activeLift = _liveLiftByEntityId[entityId]
	if activeLift ~= nil and not activeLift.IsPlayer then
		_liveLiftByEntityId[entityId] = nil
	end
	local entry = _monsterVisualsById[entityId]
	if entry == nil then
		return
	end
	_monsterVisualsById[entityId] = nil
	LiveHitboxAdapter:UnbindEntity(entityId)
	if entry.Model.Parent ~= nil then
		entry.Model:Destroy()
	end
end

local function spawnSingleTrainingDummy(spec: DummySpawnSpec): CombatTypes.Entity
	local dummy = EntityManager:CreateMonsterEntity(spec.ContentId, {
		MaxHP = 300,
		MaxPoise = 80,
		MoveSpeed = 0,
		CFrame = spec.CFrame,
		Tags = {
			TrainingDummy = true,
			ElevatedDummy = spec.IsElevated,
		},
	})
	_dummySpecsByEntityId[dummy.Id] = spec
	ensureMonsterMirrored(dummy)
	return dummy
end

local function despawnTrainingDummiesInternal(): ()
	_dummyGeneration += 1
	_studioDummiesSpawned = false

	local dummyIds: { string } = {}
	local seen: { [string]: boolean } = {}
	for entityId in pairs(_dummySpecsByEntityId) do
		seen[entityId] = true
		table.insert(dummyIds, entityId)
	end
	for _, entity in ipairs(EntityManager:GetAllEntities()) do
		if entity.Kind == "Monster" and entity.Tags["TrainingDummy"] == true and not seen[entity.Id] then
			seen[entity.Id] = true
			table.insert(dummyIds, entity.Id)
		end
	end

	table.clear(_dummySpecsByEntityId)
	for _, entityId in ipairs(dummyIds) do
		destroyMonsterVisual(entityId)
		EntityManager:RemoveEntity(entityId)
	end

	local folder = Workspace:FindFirstChild(ENCOUNTER_FOLDER_NAME)
	if folder ~= nil then
		local fallbackPlatform = folder:FindFirstChild("TrainingPlatform_Elevated")
		if fallbackPlatform ~= nil then
			fallbackPlatform:Destroy()
		end
	end
end

local function spawnStartClearingDummiesAtMarkers(groundMarkerCF: CFrame, elevatedMarkerCF: CFrame): ()
	if not RunService:IsStudio() or not _startClearingActive or _studioDummiesSpawned then
		return
	end

	-- Never spawn training dummies if real encounter monsters already exist.
	for _, e in ipairs(EntityManager:GetAllEntities()) do
		if e.Kind == "Monster" and e.Tags["TrainingDummy"] ~= true and e.CombatState ~= "Dead" and e.HP > 0 then
			return
		end
	end

	_studioDummiesSpawned = true
	local folder = getOrCreateEncounterFolder()

	-- Training dummy graybox StandPost extends 3.8 studs below torso center.
	local dummyBottomOffset = 3.8

	local groundCF = alignCFrameToSurface(groundMarkerCF, dummyBottomOffset)
	spawnSingleTrainingDummy({
		ContentId = "TrainingDummy_Ground",
		DisplayName = "Training Dummy (Melee)",
		CFrame = groundCF,
		IsElevated = false,
	})

	-- If the Start arena already provides a raised ledge at EnemySpawn_2 (Y > 1.0), stand directly on it;
	-- otherwise provide a fallback +5m platform for custom flat arenas.
	local resolvedElevatedSurfaceCF = elevatedMarkerCF
	local existingPlatform = folder:FindFirstChild("TrainingPlatform_Elevated")
	if existingPlatform ~= nil then
		existingPlatform:Destroy()
	end
	if elevatedMarkerCF.Position.Y <= 1.0 then
		local platformHeight = 4.8
		local platform = Instance.new("Part")
		platform.Name = "TrainingPlatform_Elevated"
		platform.Size = Vector3.new(7, platformHeight, 7)
		platform.Color = Color3.fromRGB(92, 102, 118)
		platform.Material = Enum.Material.Concrete
		platform.TopSurface = Enum.SurfaceType.Smooth
		platform.BottomSurface = Enum.SurfaceType.Smooth
		platform.Anchored = true
		platform.CanCollide = true
		platform.CanQuery = true
		platform.CFrame = CFrame.new(
			elevatedMarkerCF.Position.X,
			elevatedMarkerCF.Position.Y + platformHeight * 0.5,
			elevatedMarkerCF.Position.Z
		)
		platform.Parent = folder
		resolvedElevatedSurfaceCF = CFrame.new(
			elevatedMarkerCF.Position + Vector3.new(0, platformHeight, 0)
		) * elevatedMarkerCF.Rotation
	end

	local elevatedCF = alignCFrameToSurface(resolvedElevatedSurfaceCF, dummyBottomOffset)
	spawnSingleTrainingDummy({
		ContentId = "TrainingDummy_Elevated",
		DisplayName = "Training Dummy (+5m Ranged)",
		CFrame = elevatedCF,
		IsElevated = true,
	})
end

local function findGroundHeight(samplePos: Vector3, fallbackY: number): number
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local exclude: { Instance } = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character ~= nil then
			table.insert(exclude, p.Character)
		end
	end
	local enc = Workspace:FindFirstChild(ENCOUNTER_FOLDER_NAME)
	if enc ~= nil then
		table.insert(exclude, enc)
	end
	params.FilterDescendantsInstances = exclude

	local hit = Workspace:Raycast(samplePos + Vector3.new(0, 12, 0), Vector3.new(0, -40, 0), params)
	if hit ~= nil then
		return hit.Position.Y
	end
	return fallbackY
end

local function spawnStudioTrainingDummiesIfNeeded(playerRoot: BasePart): ()
	if not RunService:IsStudio() or _studioDummiesSpawned then
		return
	end
	-- When ArenaBridge manages rooms, Training Dummies are strictly restricted to the initial Start clearing.
	if _enemySpawnProvider ~= nil then
		if not _startClearingActive then
			return
		end
		-- ArenaBridge spawns dummies directly onto EnemySpawn_1 / EnemySpawn_2 once the Start clearing is mounted.
		return
	end

	-- Legacy standalone fallback (no ArenaBridge active): spawn relative to player root.
	for _, e in ipairs(EntityManager:GetAllEntities()) do
		if e.Kind == "Monster" and e.CombatState ~= "Dead" and e.HP > 0 then
			return
		end
	end

	_studioDummiesSpawned = true
	local folder = getOrCreateEncounterFolder()

	local originPos = playerRoot.Position
	local fwdXZ = flattenXZ(playerRoot.CFrame.LookVector)
	local rightXZ = flattenXZ(playerRoot.CFrame.RightVector)
	local fallbackGroundY = originPos.Y - 3.0

	-- 1. Ground Training Dummy: 12 studs ahead at ground level (melee ShapecastHitbox testing).
	local groundBasePos = originPos + fwdXZ * 12
	local groundY = findGroundHeight(groundBasePos, fallbackGroundY)
	local groundDummyPos = Vector3.new(groundBasePos.X, groundY + 3.8, groundBasePos.Z)
	local groundLookTarget = Vector3.new(originPos.X, groundDummyPos.Y, originPos.Z)

	spawnSingleTrainingDummy({
		ContentId = "TrainingDummy_Ground",
		DisplayName = "Training Dummy (Melee)",
		CFrame = CFrame.lookAt(groundDummyPos, groundLookTarget),
		IsElevated = false,
	})

	-- 2. Elevated Training Dummy: 18 studs ahead (+3.5 studs right for clear line of sight), elevated +5 studs on a platform.
	local elevatedBasePos = originPos + fwdXZ * 18 + rightXZ * 3.5
	local elevGroundY = findGroundHeight(elevatedBasePos, fallbackGroundY)
	local platformHeight = 5.0
	local platformTopY = elevGroundY + platformHeight

	local existingPlatform = folder:FindFirstChild("TrainingPlatform_Elevated")
	if existingPlatform ~= nil then
		existingPlatform:Destroy()
	end
	local platform = Instance.new("Part")
	platform.Name = "TrainingPlatform_Elevated"
	platform.Size = Vector3.new(7, platformHeight, 7)
	platform.Color = Color3.fromRGB(92, 102, 118)
	platform.Material = Enum.Material.Concrete
	platform.TopSurface = Enum.SurfaceType.Smooth
	platform.BottomSurface = Enum.SurfaceType.Smooth
	platform.Anchored = true
	platform.CanCollide = true
	platform.CanQuery = true
	platform.CFrame = CFrame.new(elevatedBasePos.X, elevGroundY + platformHeight * 0.5, elevatedBasePos.Z)
	platform.Parent = folder

	local elevatedDummyPos = Vector3.new(elevatedBasePos.X, platformTopY + 3.8, elevatedBasePos.Z)
	local elevatedLookTarget = Vector3.new(originPos.X, elevatedDummyPos.Y, originPos.Z)

	spawnSingleTrainingDummy({
		ContentId = "TrainingDummy_Elevated",
		DisplayName = "Training Dummy (+5m Ranged)",
		CFrame = CFrame.lookAt(elevatedDummyPos, elevatedLookTarget),
		IsElevated = true,
	})
end

local function computePlayerHrpOffset(binding: PlayerRigBinding): number
	local hrp = binding.RootPart
	local humanoid = binding.Humanoid
	if humanoid ~= nil and humanoid.Parent ~= nil and hrp ~= nil and hrp.Parent ~= nil then
		return math.max(2.6, humanoid.HipHeight + hrp.Size.Y * 0.5 + 0.15)
	end
	return 3.0
end

local function clampPositionToActiveArena(pos: Vector3): Vector3
	local activeArena = Workspace:FindFirstChild(ACTIVE_ARENA_NAME)
	if activeArena == nil or not activeArena:IsA("Model") then
		return pos
	end

	local floor: BasePart? = nil
	local geometry = activeArena:FindFirstChild("Geometry")
	if geometry ~= nil then
		local arenaFloor = geometry:FindFirstChild("ArenaFloor")
		if arenaFloor ~= nil and arenaFloor:IsA("BasePart") then
			floor = arenaFloor
		end
	end
	if floor == nil and activeArena.PrimaryPart ~= nil then
		floor = activeArena.PrimaryPart
	end
	if floor == nil then
		return pos
	end

	local localPos = floor.CFrame:PointToObjectSpace(pos)
	local maxHalfX = math.max(1.0, floor.Size.X * 0.5 - ARENA_WALL_INSET_STUDS)
	local maxHalfZ = math.max(1.0, floor.Size.Z * 0.5 - ARENA_WALL_INSET_STUDS)
	local clampedX = math.clamp(localPos.X, -maxHalfX, maxHalfX)
	local clampedZ = math.clamp(localPos.Z, -maxHalfZ, maxHalfZ)
	local worldClamped = floor.CFrame:PointToWorldSpace(Vector3.new(clampedX, localPos.Y, clampedZ))
	return Vector3.new(worldClamped.X, pos.Y, worldClamped.Z)
end

local function resolveSafeFloorHeight(samplePos: Vector3, fallbackY: number): number
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.RespectCanCollide = true

	local exclude: { Instance } = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character ~= nil then
			table.insert(exclude, p.Character)
		end
	end

	-- Exclude monster models in ActiveEncounter while keeping elevated platform BaseParts walkable.
	local enc = Workspace:FindFirstChild(ENCOUNTER_FOLDER_NAME)
	if enc ~= nil then
		for _, child in ipairs(enc:GetChildren()) do
			if child:IsA("Model") then
				table.insert(exclude, child)
			end
		end
	end

	local projFolder = Workspace:FindFirstChild("CombatProjectiles")
	if projFolder ~= nil then
		table.insert(exclude, projFolder)
	end
	local vfxFolder = Workspace:FindFirstChild("CombatVfx")
	if vfxFolder ~= nil then
		table.insert(exclude, vfxFolder)
	end

	local activeArena = Workspace:FindFirstChild(ACTIVE_ARENA_NAME)
	if activeArena ~= nil then
		for _, ignoreName in ipairs({ "ClipWalls", "Backdrop", "Markers", "Interactables", "ExitPortalVisual" }) do
			local sub = activeArena:FindFirstChild(ignoreName)
			if sub ~= nil then
				table.insert(exclude, sub)
			end
		end
	end

	params.FilterDescendantsInstances = exclude

	local castStartY = math.max(samplePos.Y + 12.0, 26.0)
	local hit = Workspace:Raycast(Vector3.new(samplePos.X, castStartY, samplePos.Z), Vector3.new(0, -70, 0), params)
	if hit ~= nil and hit.Normal.Y >= 0.45 then
		return hit.Position.Y
	end

	if activeArena ~= nil and activeArena:IsA("Model") then
		local geometry = activeArena:FindFirstChild("Geometry")
		local arenaFloor = if geometry ~= nil then geometry:FindFirstChild("ArenaFloor") else activeArena.PrimaryPart
		if arenaFloor ~= nil and arenaFloor:IsA("BasePart") then
			return arenaFloor.Position.Y + arenaFloor.Size.Y * 0.5
		end
	end

	return fallbackY
end

local function clearLiveLiftForEntity(entityId: string, hrpOverride: BasePart?): ()
	local activeLift = _liveLiftByEntityId[entityId]
	_liveLiftByEntityId[entityId] = nil

	if activeLift ~= nil and activeLift.AlignPosition ~= nil and activeLift.AlignPosition.Parent ~= nil then
		activeLift.AlignPosition:Destroy()
	end

	local hrp = hrpOverride
	if hrp == nil then
		local binding = _playerBindingsByEntityId[entityId]
		if binding ~= nil then
			hrp = binding.RootPart
		end
	end
	if hrp ~= nil and hrp.Parent ~= nil then
		local existing = hrp:FindFirstChild(LIFT_CONSTRAINT_NAME)
		if existing ~= nil then
			existing:Destroy()
		end
	end
end

local function buildLiveMotionAdapter(): MotionService.LiveMotionAdapter
	local adapter: MotionService.LiveMotionAdapter = {
		GetCFrame = function(_self: MotionService.LiveMotionAdapter, entity: CombatTypes.Entity): CFrame?
			local binding = _playerBindingsByEntityId[entity.Id]
			if binding ~= nil and binding.RootPart ~= nil and binding.RootPart.Parent ~= nil then
				return binding.RootPart.CFrame
			end
			local visual = _monsterVisualsById[entity.Id]
			if visual ~= nil and visual.Model.Parent ~= nil and visual.PrimaryPart.Parent ~= nil then
				return visual.PrimaryPart.CFrame
			end
			return nil
		end,

		SafeMove = function(
			_self: MotionService.LiveMotionAdapter,
			entity: CombatTypes.Entity,
			targetCFrame: CFrame,
			opts: CombatTypes.SafeMoveOpts?
		): (boolean, CFrame)
			local clampArena = if opts == nil or opts.ClampToArena == nil then true else opts.ClampToArena
			local allowAirborne = opts ~= nil and opts.AllowAirborne == true
			local zeroVel = if opts == nil or opts.ZeroVelocity == nil then true else opts.ZeroVelocity

			local desiredPos = if clampArena
				then clampPositionToActiveArena(targetCFrame.Position)
				else targetCFrame.Position
			local rot = targetCFrame.Rotation

			local binding = _playerBindingsByEntityId[entity.Id]
			if
				binding ~= nil
				and binding.Character ~= nil
				and binding.Character.Parent ~= nil
				and binding.RootPart ~= nil
				and binding.RootPart.Parent ~= nil
			then
				local hrp = binding.RootPart
				local offsetY = computePlayerHrpOffset(binding)
				local floorY = resolveSafeFloorHeight(desiredPos, hrp.Position.Y - offsetY)
				local minY = floorY + offsetY
				local finalY = if allowAirborne then math.max(desiredPos.Y, minY) else minY
				local placedCF = CFrame.new(desiredPos.X, finalY, desiredPos.Z) * rot

				clearDashMotion(entity.Id, hrp)
				local activeLift = _liveLiftByEntityId[entity.Id]
				if activeLift ~= nil and activeLift.AlignPosition ~= nil and activeLift.AlignPosition.Parent ~= nil then
					activeLift.FloorY = floorY
					activeLift.AlignPosition.Position = Vector3.new(desiredPos.X, finalY, desiredPos.Z)
				end

				binding.Character:PivotTo(placedCF)
				if zeroVel then
					hrp.AssemblyLinearVelocity = Vector3.zero
					hrp.AssemblyAngularVelocity = Vector3.zero
				end
				entity.CFrame = hrp.CFrame
				return true, hrp.CFrame
			end

			local visual = _monsterVisualsById[entity.Id]
			if visual ~= nil and visual.Model.Parent ~= nil and visual.PrimaryPart.Parent ~= nil then
				local offsetY = computeModelBottomOffset(visual.Model, visual.PrimaryPart)
				local floorY = resolveSafeFloorHeight(desiredPos, visual.BaseCFrame.Position.Y - offsetY)
				local minY = floorY + offsetY
				local finalY = if allowAirborne then math.max(desiredPos.Y, minY) else minY
				local placedCF = CFrame.new(desiredPos.X, finalY, desiredPos.Z) * rot

				_monsterImpulseByEntityId[entity.Id] = nil
				visual.BaseCFrame = placedCF
				visual.RecoilOffset = Vector3.zero

				local activeLift = _liveLiftByEntityId[entity.Id]
				if activeLift ~= nil then
					activeLift.FloorY = floorY
					activeLift.BottomOffset = offsetY
					if allowAirborne then
						activeLift.TargetY = finalY
					end
				end

				visual.Model:PivotTo(placedCF)
				if not visual.PrimaryPart.Anchored and zeroVel then
					visual.PrimaryPart.AssemblyLinearVelocity = Vector3.zero
					visual.PrimaryPart.AssemblyAngularVelocity = Vector3.zero
				end
				entity.CFrame = placedCF
				return true, placedCF
			end

			local fallbackFloorY = resolveSafeFloorHeight(desiredPos, desiredPos.Y)
			local fallbackY = if allowAirborne then math.max(desiredPos.Y, fallbackFloorY) else fallbackFloorY
			local fallbackCF = CFrame.new(desiredPos.X, fallbackY, desiredPos.Z) * rot
			entity.CFrame = fallbackCF
			return true, fallbackCF
		end,

		ApplyImpulse = function(
			_self: MotionService.LiveMotionAdapter,
			entity: CombatTypes.Entity,
			velocityVector: Vector3,
			durationSeconds: number
		): boolean
			local binding = _playerBindingsByEntityId[entity.Id]
			if binding ~= nil and binding.RootPart ~= nil and binding.RootPart.Parent ~= nil then
				local hrp = binding.RootPart
				if hrp.Anchored then
					return false
				end
				if math.abs(velocityVector.Y) < 0.5 then
					local flatDir = tryFlattenXZ(velocityVector)
					if flatDir ~= nil then
						local distance = Vector3.new(velocityVector.X, 0, velocityVector.Z).Magnitude * math.max(0.05, durationSeconds)
						return startBoundedLinearMotion(
							entity.Id,
							hrp,
							binding.Character,
							flatDir,
							distance,
							math.clamp(durationSeconds, 0.08, 0.30),
							"Lunge"
						)
					end
				end

				clearDashMotion(entity.Id, hrp, false)
				if durationSeconds <= 0.05 then
					hrp.AssemblyLinearVelocity = velocityVector
					return true
				end

				local rootAttachment = ensureAttachment(hrp, "VfxCenter", CFrame.identity)
				local lv = Instance.new("LinearVelocity")
				lv.Name = DASH_CONSTRAINT_NAME
				lv.Attachment0 = rootAttachment
				lv.RelativeTo = Enum.ActuatorRelativeTo.World
				lv.ForceLimitMode = Enum.ForceLimitMode.Magnitude
				lv.MaxForce = DASH_LINEAR_MAX_FORCE
				lv.VelocityConstraintMode = Enum.VelocityConstraintMode.Vector
				lv.VectorVelocity = velocityVector
				lv.Parent = hrp

				local now = os.clock()
				_dashImpulseByEntityId[entity.Id] = {
					Kind = "Lunge",
					DirectionXZ = flattenXZ(velocityVector),
					Distance = velocityVector.Magnitude * durationSeconds,
					Duration = durationSeconds,
					StartedAt = now,
					EndsAt = now + durationSeconds,
					CruiseEndRatio = 1.0,
					PeakSpeed = velocityVector.Magnitude,
					WallInset = LUNGE_WALL_INSET_STUDS,
					Constraint = lv,
				}
				return true
			end

			local visual = _monsterVisualsById[entity.Id]
			if visual ~= nil and visual.Model.Parent ~= nil and visual.PrimaryPart.Parent ~= nil then
				if visual.PrimaryPart.Anchored then
					_monsterImpulseByEntityId[entity.Id] = {
						Velocity = velocityVector,
						EndsAt = os.clock() + durationSeconds,
					}
				else
					visual.PrimaryPart.AssemblyLinearVelocity = velocityVector
				end
				return true
			end

			entity.CFrame = entity.CFrame + velocityVector * durationSeconds
			return true
		end,

		StartLunge = function(
			_self: MotionService.LiveMotionAdapter,
			entity: CombatTypes.Entity,
			directionXZ: Vector3,
			distance: number,
			durationSeconds: number
		): boolean
			local binding = _playerBindingsByEntityId[entity.Id]
			if binding ~= nil and binding.RootPart ~= nil and binding.RootPart.Parent ~= nil then
				-- Live player M1 lunges are client-owned (via PresentationEvent StepImpulse/StepDuration)
				-- to prevent server-side HumanoidRootPart rollback/rubberbanding.
				return true
			end
			local visual = _monsterVisualsById[entity.Id]
			if visual ~= nil and visual.Model.Parent ~= nil and visual.PrimaryPart.Parent ~= nil then
				local safeDur = math.max(0.05, durationSeconds)
				local dir = flattenXZ(directionXZ)
				local vel = dir * (distance / safeDur)
				if visual.PrimaryPart.Anchored then
					_monsterImpulseByEntityId[entity.Id] = {
						Velocity = vel,
						EndsAt = os.clock() + safeDur,
					}
				else
					visual.PrimaryPart.AssemblyLinearVelocity = vel
				end
				return true
			end
			entity.CFrame = entity.CFrame + flattenXZ(directionXZ) * math.max(0, distance)
			return true
		end,

		StartLift = function(
			_self: MotionService.LiveMotionAdapter,
			entity: CombatTypes.Entity,
			heightOffset: number,
			_durationSeconds: number
		): boolean
			local binding = _playerBindingsByEntityId[entity.Id]
			if binding ~= nil and binding.RootPart ~= nil and binding.RootPart.Parent ~= nil then
				local hrp = binding.RootPart
				clearDashMotion(entity.Id, hrp)
				clearLiveLiftForEntity(entity.Id, hrp)

				local offsetY = computePlayerHrpOffset(binding)
				local floorY = resolveSafeFloorHeight(hrp.Position, hrp.Position.Y - offsetY)
				local holdY = floorY + offsetY + math.max(0, heightOffset)
				local holdPos = Vector3.new(hrp.Position.X, holdY, hrp.Position.Z)

				local rootAttachment = ensureAttachment(hrp, "VfxCenter", CFrame.identity)
				local align = Instance.new("AlignPosition")
				align.Name = LIFT_CONSTRAINT_NAME
				align.Mode = Enum.PositionAlignmentMode.OneAttachment
				align.Attachment0 = rootAttachment
				align.Position = holdPos
				align.MaxForce = LIFT_ALIGN_MAX_FORCE
				align.Responsiveness = 30
				align.RigidityEnabled = false
				align.Parent = hrp

				hrp.AssemblyLinearVelocity = Vector3.zero
				_liveLiftByEntityId[entity.Id] = {
					EntityId = entity.Id,
					IsPlayer = true,
					AlignPosition = align,
					TargetY = holdY,
					FloorY = floorY,
					BottomOffset = offsetY,
				}
				return true
			end

			local visual = _monsterVisualsById[entity.Id]
			if visual ~= nil and visual.Model.Parent ~= nil and visual.PrimaryPart.Parent ~= nil then
				local offsetY = computeModelBottomOffset(visual.Model, visual.PrimaryPart)
				local existingLift = _liveLiftByEntityId[entity.Id]
				local floorY = if existingLift ~= nil
					then existingLift.FloorY
					else resolveSafeFloorHeight(visual.BaseCFrame.Position, visual.BaseCFrame.Position.Y - offsetY)
				local targetY = floorY + offsetY + math.max(0, heightOffset)

				_liveLiftByEntityId[entity.Id] = {
					EntityId = entity.Id,
					IsPlayer = false,
					AlignPosition = nil,
					TargetY = targetY,
					FloorY = floorY,
					BottomOffset = offsetY,
				}
				return true
			end

			local pos = entity.CFrame.Position
			entity.CFrame = CFrame.new(pos.X, pos.Y + math.max(0, heightOffset), pos.Z) * entity.CFrame.Rotation
			return true
		end,

		ReleaseLift = function(
			_self: MotionService.LiveMotionAdapter,
			entity: CombatTypes.Entity,
			slamFloor: boolean
		): boolean
			local activeLift = _liveLiftByEntityId[entity.Id]
			local hadLift = activeLift ~= nil

			local binding = _playerBindingsByEntityId[entity.Id]
			if
				binding ~= nil
				and binding.Character ~= nil
				and binding.Character.Parent ~= nil
				and binding.RootPart ~= nil
				and binding.RootPart.Parent ~= nil
			then
				local hrp = binding.RootPart
				clearLiveLiftForEntity(entity.Id, hrp)

				local offsetY = computePlayerHrpOffset(binding)
				local floorY = resolveSafeFloorHeight(hrp.Position, if activeLift ~= nil then activeLift.FloorY else (hrp.Position.Y - offsetY))
				if slamFloor then
					local landedCF = CFrame.new(hrp.Position.X, floorY + offsetY, hrp.Position.Z) * hrp.CFrame.Rotation
					binding.Character:PivotTo(landedCF)
					hrp.AssemblyLinearVelocity = Vector3.zero
					hrp.AssemblyAngularVelocity = Vector3.zero
					entity.CFrame = hrp.CFrame
				else
					local curVel = hrp.AssemblyLinearVelocity
					hrp.AssemblyLinearVelocity = Vector3.new(curVel.X, math.min(curVel.Y, 0), curVel.Z)
				end
				return hadLift
			end

			clearLiveLiftForEntity(entity.Id, nil)

			local visual = _monsterVisualsById[entity.Id]
			if visual ~= nil and visual.Model.Parent ~= nil and visual.PrimaryPart.Parent ~= nil then
				local offsetY = computeModelBottomOffset(visual.Model, visual.PrimaryPart)
				local basePos = visual.BaseCFrame.Position
				local floorY = resolveSafeFloorHeight(basePos, if activeLift ~= nil then activeLift.FloorY else (basePos.Y - offsetY))
				local landedCF = CFrame.new(basePos.X, floorY + offsetY, basePos.Z) * visual.BaseCFrame.Rotation
				visual.BaseCFrame = landedCF
				visual.RecoilOffset = Vector3.zero
				visual.Model:PivotTo(landedCF)
				entity.CFrame = landedCF
				return hadLift
			end

			return hadLift
		end,

		ClearEntity = function(_self: MotionService.LiveMotionAdapter, entityId: string): ()
			clearLiveLiftForEntity(entityId, nil)
			clearDashMotion(entityId, nil)
			_monsterImpulseByEntityId[entityId] = nil
		end,

		OnRoomCleanup = function(_self: MotionService.LiveMotionAdapter): ()
			for entityId in pairs(table.clone(_liveLiftByEntityId)) do
				clearLiveLiftForEntity(entityId, nil)
			end
			table.clear(_liveLiftByEntityId)
			table.clear(_monsterImpulseByEntityId)
		end,
	}

	return adapter
end

local function teleportBindingToSurfaceCFrame(binding: PlayerRigBinding, surfaceCF: CFrame): boolean
	local character = binding.Character
	local hrp = binding.RootPart
	if character == nil or character.Parent == nil or hrp == nil or hrp.Parent == nil then
		return false
	end

	local hrpOffsetY = 3.2
	local humanoid = binding.Humanoid
	if humanoid ~= nil and humanoid.Parent ~= nil then
		hrpOffsetY = math.max(2.6, humanoid.HipHeight + hrp.Size.Y * 0.5 + 0.35)
	end

	clearDashMotion(binding.EntityId, hrp)
	local placedCF = CFrame.new(surfaceCF.Position + Vector3.new(0, hrpOffsetY, 0)) * surfaceCF.Rotation
	character:PivotTo(placedCF)
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.AssemblyAngularVelocity = Vector3.zero

	local entity = EntityManager:GetEntity(binding.EntityId)
	if entity ~= nil then
		entity.CFrame = hrp.CFrame
	end
	return true
end

local function grantStudioTestScrollsIfEmpty(entity: CombatTypes.Entity): ()
	if not RunService:IsStudio() then
		return
	end
	if #entity.Equipped.ScrollIds > 0 then
		return
	end
	-- Equip Aether_ArcaneLance (Slot 1) and Aether_VoidNova (Slot 2) in Studio so Y-ignored ranged & AoE scrolls work on Play.
	ScrollService:LearnScroll(entity, "Aether_ArcaneLance")
	ScrollService:LearnScroll(entity, "Aether_VoidNova")
end

local function bindPlayerCharacter(binding: PlayerRigBinding, character: Model): ()
	local entity = EntityManager:GetEntity(binding.EntityId)
	if entity == nil then
		return
	end

	if binding.DiedConn ~= nil then
		binding.DiedConn:Disconnect()
		binding.DiedConn = nil
	end

	local hrp = character:WaitForChild("HumanoidRootPart", 10)
	local humanoid = character:WaitForChild("Humanoid", 10)
	if hrp == nil or not hrp:IsA("BasePart") or humanoid == nil or not humanoid:IsA("Humanoid") then
		return
	end

	-- Guard against character replacing while waiting.
	if binding.Player.Character ~= character then
		return
	end

	local rightHand, isRightR15 = findHandPart(character, "Right")
	local leftHand, isLeftR15 = findHandPart(character, "Left")
	if rightHand == nil then
		-- Wait briefly for limbs to finish assembling on spawn.
		local r15Wait = character:WaitForChild("RightHand", 3) or character:WaitForChild("Right Arm", 3)
		if r15Wait ~= nil and r15Wait:IsA("BasePart") then
			rightHand = r15Wait
			isRightR15 = (r15Wait.Name == "RightHand")
		end
	end
	if leftHand == nil then
		local lWait = character:FindFirstChild("LeftHand") or character:FindFirstChild("Left Arm")
		if lWait ~= nil and lWait:IsA("BasePart") then
			leftHand = lWait
			isLeftR15 = (lWait.Name == "LeftHand")
		end
	end

	-- Ensure required character grip & VFX attachments exist (supports both R15 & R6).
	ensureAttachment(hrp, "VfxCenter", CFrame.identity)
	local weaponGripR: Attachment? = nil
	if rightHand ~= nil then
		local gripOffsetR = if isRightR15 then CFrame.new(0, -0.15, 0) else CFrame.new(0, -1.0, 0)
		weaponGripR = ensureAttachment(rightHand, "WeaponGrip_R", gripOffsetR)
	end
	local weaponGripL: Attachment? = nil
	if leftHand ~= nil then
		local gripOffsetL = if isLeftR15 then CFrame.new(0, -0.15, 0) else CFrame.new(0, -1.0, 0)
		weaponGripL = ensureAttachment(leftHand, "WeaponGrip_L", gripOffsetL)
	end

	-- Disable Roblox's sluggish AutoRotate so instant 8-way/360° facing snaps have zero interpolation.
	humanoid.AutoRotate = false

	character:SetAttribute("EntityId", entity.Id)
	entity.CFrame = hrp.CFrame

	binding.Character = character
	binding.Humanoid = humanoid
	binding.RootPart = hrp
	binding.RightHand = rightHand
	binding.WeaponGripR = weaponGripR
	binding.LeftHand = leftHand
	binding.WeaponGripL = weaponGripL
	binding.LastWalkSpeed = -1

	LiveHitboxAdapter:BindEntityModel(entity.Id, character)
	equipWeaponOnBinding(binding, entity.Equipped.WeaponId)

	binding.DiedConn = humanoid.Died:Connect(function()
		HitboxService:CancelEntityHitboxes(entity.Id)
		_swingByEntityId[entity.Id] = nil
		_chargePoseByEntityId[entity.Id] = nil
		clearDashMotion(entity.Id, hrp)
		clearLiveLiftForEntity(entity.Id, hrp)
		LiveHitboxAdapter:BindWeaponModel(entity.Id, nil, nil)
	end)

	-- Place newly spawned character onto the active arena's PlayerSpawn_1..3 (facing +X into the room).
	if _playerSpawnProvider ~= nil then
		local spawnCF = _playerSpawnProvider(binding.Player)
		if spawnCF ~= nil then
			teleportBindingToSurfaceCFrame(binding, spawnCF)
			task.defer(function()
				if binding.Character == character and binding.RootPart == hrp and hrp.Parent ~= nil and _playerSpawnProvider ~= nil then
					local deferredCF = _playerSpawnProvider(binding.Player)
					if deferredCF ~= nil and (hrp.Position - deferredCF.Position).Magnitude > 6.0 then
						teleportBindingToSurfaceCFrame(binding, deferredCF)
					end
				end
			end)
		end
	end

	spawnStudioTrainingDummiesIfNeeded(hrp)
	markEntityHudDirty(entity.Id)
end

local function applyDashPhysics(entityId: string, payload: PresentationBus.PresentationPayload): ()
	local binding = _playerBindingsByEntityId[entityId]
	local entity = EntityManager:GetEntity(entityId)
	if binding == nil or entity == nil or binding.RootPart == nil or binding.Character == nil then
		return
	end

	local hrp = binding.RootPart
	local isBlink = payload["IsBlink"] == true or payload["DashMode"] == "PhaseBlink"
	local rawDistance = payload["Distance"]
	local distance = if typeof(rawDistance) == "number" then math.max(0, rawDistance) else DASH_DISTANCE_STUDS
	local rawIFrames = payload["IFrameSeconds"]
	local iframeSeconds = if typeof(rawIFrames) == "number" then math.max(0.10, rawIFrames) else DASH_DURATION_SECONDS

	-- DefenseService:TryDash displaced entity.CFrame along finalDir * distance; fall back to cached
	-- ModifyDash direction -> fresh CombatIntent facing hint -> HRP LookVector.
	local delta = entity.CFrame.Position - hrp.Position
	local dashDir: Vector3
	local cachedDashDir = _lastDashDirByEntityId[entityId]
	_lastDashDirByEntityId[entityId] = nil

	if delta.Magnitude > 0.25 then
		dashDir = flattenXZ(delta)
	elseif cachedDashDir ~= nil then
		dashDir = cachedDashDir
	else
		local hint = _intendedFacingByEntityId[entityId]
		if hint ~= nil and (os.clock() - hint.ReceivedAt) <= FACING_HINT_TTL_SECONDS then
			dashDir = hint.Direction
		else
			dashDir = flattenXZ(hrp.CFrame.LookVector)
		end
	end

	clearDashMotion(entityId, hrp, true)

	if isBlink then
		-- Instant safe raycasted blink displacement (no BodyVelocity, never clips into solid walls).
		local rayParams = buildWallRaycastParams(binding.Character)
		local targetPos = hrp.Position + dashDir * distance
		local wallHit = Workspace:Raycast(hrp.Position, dashDir * distance, rayParams)
		if wallHit ~= nil then
			local safeDist = math.max(0, (wallHit.Position - hrp.Position).Magnitude - DASH_WALL_INSET_STUDS)
			targetPos = hrp.Position + dashDir * safeDist
		end

		local targetCF = CFrame.lookAt(targetPos, targetPos + dashDir, Vector3.yAxis)
		binding.Character:PivotTo(targetCF)
		hrp.AssemblyLinearVelocity = Vector3.new(0, math.min(hrp.AssemblyLinearVelocity.Y, 0), 0)
		hrp.AssemblyAngularVelocity = Vector3.zero
		entity.CFrame = hrp.CFrame
	else
		-- Tight, bounded, ease-out XZ-plane LinearVelocity motion with clean stop (zero post-dash slide).
		local duration = math.clamp(iframeSeconds, 0.16, 0.28)
		startBoundedLinearMotion(entityId, hrp, binding.Character, dashDir, distance, duration, "Dash")
		entity.CFrame = hrp.CFrame
	end
end

local function applyLungePhysics(entityId: string, displacement: Vector3): ()
	local binding = _playerBindingsByEntityId[entityId]
	if binding == nil or binding.RootPart == nil then
		return
	end
	local hrp = binding.RootPart
	local dir = flattenXZ(displacement)
	local distance = math.clamp(displacement.Magnitude, 0.5, 6.0)
	startBoundedLinearMotion(entityId, hrp, binding.Character, dir, distance, 0.13, "Lunge")
end

local function applyKnockback(sourceId: string?, targetId: string?, isPoiseBreak: boolean): ()
	if targetId == nil or targetId == "" then
		return
	end
	local targetEntity = EntityManager:GetEntity(targetId)
	if targetEntity == nil then
		return
	end

	local sourceEntity = if sourceId ~= nil then EntityManager:GetEntity(sourceId) else nil
	local pushDir: Vector3
	if sourceEntity ~= nil then
		pushDir = flattenXZ(targetEntity.CFrame.Position - sourceEntity.CFrame.Position)
	else
		pushDir = flattenXZ(-targetEntity.CFrame.LookVector)
	end

	-- Player or unanchored character knockback via AssemblyLinearVelocity (NO BodyVelocity!).
	local playerBinding = _playerBindingsByEntityId[targetId]
	if playerBinding ~= nil and playerBinding.RootPart ~= nil and not playerBinding.RootPart.Anchored then
		local knockSpeed = if isPoiseBreak then 46 else 32
		playerBinding.RootPart.AssemblyLinearVelocity = Vector3.new(pushDir.X * knockSpeed, 12, pushDir.Z * knockSpeed)
		return
	end

	-- Anchored monster / training dummy smooth recoil shove.
	local monsterVisual = _monsterVisualsById[targetId]
	if monsterVisual ~= nil then
		if monsterVisual.PrimaryPart.Anchored then
			local shoveDist = if isPoiseBreak then 2.2 else 1.4
			monsterVisual.RecoilOffset = pushDir * shoveDist
		else
			local knockSpeed = if isPoiseBreak then 42 else 28
			monsterVisual.PrimaryPart.AssemblyLinearVelocity = Vector3.new(pushDir.X * knockSpeed, 10, pushDir.Z * knockSpeed)
		end
	end
end

local function handlePresentationEvent(eventType: string, payload: PresentationBus.PresentationPayload): ()
	if eventType == "WeaponEquipped" then
		local entityId = payload["EntityId"]
		local weaponId = payload["WeaponId"]
		if typeof(entityId) == "string" then
			local binding = _playerBindingsByEntityId[entityId]
			if binding ~= nil then
				equipWeaponOnBinding(binding, if typeof(weaponId) == "string" then weaponId else nil)
			end
			markEntityHudDirty(entityId)
		end
	elseif eventType == "M2ChargeStart" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			local explicitFacing = if typeof(payload["FacingDirection"]) == "Vector3"
				then payload["FacingDirection"] :: Vector3
				else nil
			snapPlayerFacingXZ(entityId, explicitFacing)
			_swingByEntityId[entityId] = nil
			local maxCharge = if typeof(payload["MaxChargeSeconds"]) == "number" then payload["MaxChargeSeconds"] :: number else 0.85
			local weaponId = if typeof(payload["WeaponId"]) == "string" then payload["WeaponId"] :: string else ""
			_chargePoseByEntityId[entityId] = {
				StartTime = os.clock(),
				MaxChargeSeconds = maxCharge,
				WeaponId = weaponId,
			}
			markEntityHudDirty(entityId)
		end
	elseif eventType == "M2ChargeCancel" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			_chargePoseByEntityId[entityId] = nil
			markEntityHudDirty(entityId)
		end
	elseif eventType == "WeaponM1" or eventType == "WeaponCritical" or eventType == "WeaponM2" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			local explicitFacing = if typeof(payload["FacingDirection"]) == "Vector3"
				then payload["FacingDirection"] :: Vector3
				else nil
			-- Never overwrite a live player's client-owned HumanoidRootPart.CFrame during M1/Critical
			-- to eliminate backward position rollback while still aligning server entity.CFrame for hitboxes.
			local skipServerHrpSnap = eventType == "WeaponM1" or eventType == "WeaponCritical"
			snapPlayerFacingXZ(entityId, explicitFacing, skipServerHrpSnap)
			if eventType == "WeaponM2" then
				_chargePoseByEntityId[entityId] = nil
			end

			local windup = if typeof(payload["WindupSeconds"]) == "number" then payload["WindupSeconds"] :: number else 0.14
			local active = if typeof(payload["ActiveSeconds"]) == "number" then payload["ActiveSeconds"] :: number else 0.12
			local recovery = if typeof(payload["RecoverySeconds"]) == "number" then payload["RecoverySeconds"] :: number else 0.18
			local comboStep = if typeof(payload["ComboStep"]) == "number" then payload["ComboStep"] :: number else 1
			local isCritical = payload["IsCritical"] == true or eventType == "WeaponCritical"
			local rawHand = payload["ActiveHand"]
			local activeHand: CombatTypes.ActiveHand = if rawHand == "Left" or rawHand == "Both" or rawHand == "Right"
				then rawHand :: CombatTypes.ActiveHand
				else "Right"

			_swingByEntityId[entityId] = {
				StartTime = os.clock(),
				WindupSeconds = windup,
				ActiveSeconds = active,
				RecoverySeconds = recovery,
				ActionKind = if eventType == "WeaponM2" then "M2" elseif isCritical then "Critical" else "M1",
				ComboStep = comboStep,
				IsCritical = isCritical,
				ActiveHand = activeHand,
			}

			local lunge = payload["LungeDisplacement"]
			if
				typeof(lunge) == "Vector3"
				and (lunge :: Vector3).Magnitude > 0.1
				and _playerBindingsByEntityId[entityId] == nil
			then
				applyLungePhysics(entityId, lunge :: Vector3)
			end

			markEntityHudDirty(entityId)
		end
	elseif eventType == "MeleeSwingStopped" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			_swingByEntityId[entityId] = nil
		end
	elseif eventType == "DashStart" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			HitboxService:CancelEntityHitboxes(entityId)
			_swingByEntityId[entityId] = nil
			_chargePoseByEntityId[entityId] = nil
			-- Do NOT write hrp.CFrame or overwrite entity.CFrame here: DefenseService already displaced
			-- entity.CFrame along the dash vector and server CFrame writes stall client-owned velocity.
			applyDashPhysics(entityId, payload)
			markEntityHudDirty(entityId)
		end
	elseif eventType == "ParryStart" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			HitboxService:CancelEntityHitboxes(entityId)
			_swingByEntityId[entityId] = nil
			_chargePoseByEntityId[entityId] = nil
			markEntityHudDirty(entityId)
		end
	elseif eventType == "DamageApplied" then
		local sourceId = if typeof(payload["SourceId"]) == "string" then payload["SourceId"] :: string else nil
		local targetId = if typeof(payload["TargetId"]) == "string" then payload["TargetId"] :: string else nil
		local isCrit = payload["IsCritical"] == true
		local poiseBroken = payload["PoiseBroken"] == true

		if targetId ~= nil then
			local monsterVisual = _monsterVisualsById[targetId]
			local targetEntity = EntityManager:GetEntity(targetId)
			if monsterVisual ~= nil and targetEntity ~= nil then
				updateMonsterBillboard(monsterVisual, targetEntity)
			end
			if isCrit or poiseBroken then
				applyKnockback(sourceId, targetId, poiseBroken)
			end
		end

		markEntityHudDirty(sourceId)
		markEntityHudDirty(targetId)
	elseif eventType == "PoiseBreak" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			HitboxService:CancelEntityHitboxes(entityId)
			_swingByEntityId[entityId] = nil
			_chargePoseByEntityId[entityId] = nil
			local monsterVisual = _monsterVisualsById[entityId]
			local entity = EntityManager:GetEntity(entityId)
			if monsterVisual ~= nil and entity ~= nil then
				updateMonsterBillboard(monsterVisual, entity)
			end
			markEntityHudDirty(entityId)
		end
	elseif eventType == "EntityKilled" then
		local victimId = payload["VictimId"]
		local killerId = payload["KillerId"]
		if typeof(victimId) == "string" then
			HitboxService:CancelEntityHitboxes(victimId)
			_swingByEntityId[victimId] = nil
			_chargePoseByEntityId[victimId] = nil
			clearDashMotion(victimId, nil)
			clearLiveLiftForEntity(victimId, nil)
			_monsterImpulseByEntityId[victimId] = nil

			local monsterVisual = _monsterVisualsById[victimId]
			if monsterVisual ~= nil then
				monsterVisual.DeathMarkedAt = os.clock()
				local victimEntity = EntityManager:GetEntity(victimId)
				if victimEntity ~= nil then
					updateMonsterBillboard(monsterVisual, victimEntity)
				end
			end

			-- Auto-respawn Studio Training Dummies cleanly ONLY while still in the Start clearing.
			local dummySpec = _dummySpecsByEntityId[victimId]
			if dummySpec ~= nil then
				_dummySpecsByEntityId[victimId] = nil
				local capturedGen = _dummyGeneration
				task.delay(DUMMY_RESPAWN_SECONDS, function()
					destroyMonsterVisual(victimId)
					EntityManager:RemoveEntity(victimId)
					local allowRespawn = _initialized
						and _dummyGeneration == capturedGen
						and (_enemySpawnProvider == nil or _startClearingActive)
					if allowRespawn then
						spawnSingleTrainingDummy(dummySpec)
					end
				end)
			end

			markEntityHudDirty(victimId)
		end
		if typeof(killerId) == "string" then
			markEntityHudDirty(killerId)
		end
	elseif eventType == "StatusApplied" then
		local entityId = payload["EntityId"]
		local statusId = payload["StatusId"]
		if typeof(entityId) == "string" then
			if statusId == "Stun" or statusId == "Suspend" then
				_swingByEntityId[entityId] = nil
			end
			markEntityHudDirty(entityId)
		end
	elseif eventType == "ArenaLoaded" then
		MotionService:OnRoomCleanup()
	elseif eventType == "ScrollCast" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			local fallbackDir: Vector3? = nil
			local rawTarget = payload["TargetPosition"]
			local binding = _playerBindingsByEntityId[entityId]
			if typeof(rawTarget) == "Vector3" and binding ~= nil and binding.RootPart ~= nil and binding.RootPart.Parent ~= nil then
				fallbackDir = tryFlattenXZ((rawTarget :: Vector3) - binding.RootPart.Position)
			end
			snapPlayerFacingXZ(entityId, fallbackDir)
			markEntityHudDirty(entityId)
		end
	elseif eventType == "DashEnd" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			local active = _dashImpulseByEntityId[entityId]
			if active ~= nil and active.Kind == "Dash" then
				clearDashMotion(entityId, nil, true)
			end
			markEntityHudDirty(entityId)
		end
	elseif
		eventType == "ShieldGranted"
		or eventType == "ShieldBreak"
		or eventType == "EntityHealed"
		or eventType == "ScrollLearned"
		or eventType == "ScrollBurned"
		or eventType == "RuneEquipped"
		or eventType == "ParrySuccess"
		or eventType == "ParryFail"
	then
		local entityId = payload["EntityId"] or payload["TargetId"] or payload["DefenderId"]
		if typeof(entityId) == "string" then
			markEntityHudDirty(entityId)
		end
	end
end

local WorldBridge = {}

function WorldBridge:SetProceduralWeaponSwingEnabled(enabled: boolean): ()
	_proceduralWeaponSwingEnabled = enabled
end

function WorldBridge:GetDashCancelRatio(): number
	return DASH_ATTACK_CANCEL_RATIO
end

function WorldBridge:SetEnemySpawnProvider(provider: EnemySpawnProvider?): ()
	_enemySpawnProvider = provider
end

function WorldBridge:SetPlayerSpawnProvider(provider: PlayerSpawnProvider?): ()
	_playerSpawnProvider = provider
end

function WorldBridge:SetStartClearingActive(active: boolean): ()
	_startClearingActive = active
	if not active then
		despawnTrainingDummiesInternal()
	end
end

function WorldBridge:SpawnStartTrainingDummies(groundMarkerCF: CFrame, elevatedMarkerCF: CFrame): ()
	spawnStartClearingDummiesAtMarkers(groundMarkerCF, elevatedMarkerCF)
end

function WorldBridge:DespawnTrainingDummies(): ()
	despawnTrainingDummiesInternal()
end

function WorldBridge:ResetEnemySpawnSlots(): ()
	_enemySpawnSlotCounter = 0
	table.clear(_assignedMonsterSlotByEntityId)
end

function WorldBridge:TeleportPlayerToCFrame(player: Player, surfaceCF: CFrame): boolean
	local binding = _playerBindingsByUserId[player.UserId]
	if binding ~= nil then
		return teleportBindingToSurfaceCFrame(binding, surfaceCF)
	end
	local character = player.Character
	if character == nil or character.Parent == nil then
		return false
	end
	local hrp = character:FindFirstChild("HumanoidRootPart")
	if hrp == nil or not hrp:IsA("BasePart") then
		return false
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local hrpOffsetY = if humanoid ~= nil
		then math.max(2.6, humanoid.HipHeight + hrp.Size.Y * 0.5 + 0.35)
		else 3.2
	local placedCF = CFrame.new(surfaceCF.Position + Vector3.new(0, hrpOffsetY, 0)) * surfaceCF.Rotation
	character:PivotTo(placedCF)
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.AssemblyAngularVelocity = Vector3.zero
	return true
end

function WorldBridge:PlaceActiveMonstersOnArena(): ()
	if not _initialized then
		return
	end
	local enemySpawnProvider = _enemySpawnProvider
	for _, entity in ipairs(EntityManager:GetAllEntities()) do
		if entity.Kind == "Monster" and entity.Tags["TrainingDummy"] ~= true and entity.CombatState ~= "Dead" and entity.HP > 0 then
			local visual = ensureMonsterMirrored(entity)
			if visual ~= nil and enemySpawnProvider ~= nil and _assignedMonsterSlotByEntityId[entity.Id] == nil then
				_enemySpawnSlotCounter += 1
				local slotIndex = _enemySpawnSlotCounter
				_assignedMonsterSlotByEntityId[entity.Id] = slotIndex
				local rawSpawnCF = enemySpawnProvider(slotIndex, entity)
				if rawSpawnCF ~= nil then
					local bottomOffset = computeModelBottomOffset(visual.Model, visual.PrimaryPart)
					local placedCF = alignCFrameToSurface(rawSpawnCF, bottomOffset)
					entity.CFrame = placedCF
					visual.BaseCFrame = placedCF
					visual.RecoilOffset = Vector3.zero
					visual.Model:PivotTo(placedCF)
				end
			end
		end
	end
end

-- Exposes ground height raycast matching MotionService / LiveMotionAdapter floor detection.
function WorldBridge:ResolveGroundY(samplePos: Vector3, fallbackY: number): number
	return resolveSafeFloorHeight(samplePos, fallbackY)
end

-- Smoothly moves anchored monster models across the XZ floor while preserving MotionService lift/impulse
-- and hit-recoil springs without fighting WorldBridge:Tick.
function WorldBridge:SetMonsterKinematicCFrame(
	entityId: string,
	targetCFrame: CFrame,
	raycastGround: boolean?
): (boolean, CFrame?)
	local entity = EntityManager:GetEntity(entityId)
	if entity == nil or entity.CombatState == "Dead" or entity.HP <= 0 then
		return false, nil
	end

	local visual = _monsterVisualsById[entityId]
	if visual == nil or visual.Model.Parent == nil or visual.PrimaryPart.Parent == nil then
		if _initialized then
			visual = ensureMonsterMirrored(entity)
		end
	end
	if visual == nil or visual.Model.Parent == nil or visual.PrimaryPart.Parent == nil then
		entity.CFrame = targetCFrame
		return true, targetCFrame
	end

	local activeLift = _liveLiftByEntityId[entityId]
	local placedCF: CFrame
	if activeLift ~= nil and not activeLift.IsPlayer then
		-- Preserve active vertical Lift height; update horizontal XZ and facing only.
		local targetPos = targetCFrame.Position
		placedCF = CFrame.new(targetPos.X, visual.BaseCFrame.Position.Y, targetPos.Z) * targetCFrame.Rotation
	elseif raycastGround ~= false then
		local offsetY = computeModelBottomOffset(visual.Model, visual.PrimaryPart)
		local floorY = resolveSafeFloorHeight(targetCFrame.Position, targetCFrame.Position.Y - offsetY)
		placedCF = CFrame.new(targetCFrame.Position.X, floorY + offsetY, targetCFrame.Position.Z) * targetCFrame.Rotation
	else
		placedCF = targetCFrame
	end

	visual.BaseCFrame = placedCF
	entity.CFrame = placedCF
	visual.Model:PivotTo(placedCF + visual.RecoilOffset)
	return true, placedCF
end

function WorldBridge:Init(): ()
	if _initialized then
		return
	end
	_initialized = true

	getOrCreateEncounterFolder()
	LiveHitboxAdapter:Init()
	MotionService:SetLiveAdapter(buildLiveMotionAdapter())
	local gameRemotes = Remotes.GetGameRemotes()
	_runStateSyncRemote = gameRemotes.RunStateSync

	if _combatIntentConn ~= nil then
		_combatIntentConn:Disconnect()
		_combatIntentConn = nil
	end
	if RunService:IsServer() then
		_combatIntentConn = gameRemotes.CombatIntent.OnServerEvent:Connect(recordCombatIntentFacingHint)
	end

	if _presentationHandle ~= nil then
		_presentationHandle:Disconnect()
	end
	_presentationHandle = PresentationBus:Subscribe(handlePresentationEvent)
end

function WorldBridge:AttachPlayer(player: Player, entity: CombatTypes.Entity): ()
	if not _initialized then
		WorldBridge:Init()
	end

	WorldBridge:DetachPlayer(player)

	grantStudioTestScrollsIfEmpty(entity)

	local busHandles: { CombatTypes.DisconnectHandle } = {
		entity.Bus.ModifyM1:Subscribe(function(_ctx: CombatTypes.ActionContext)
			snapPlayerFacingXZ(entity.Id, nil, true)
		end, 1),
		entity.Bus.ModifyM2:Subscribe(function(_ctx: CombatTypes.ActionContext)
			snapPlayerFacingXZ(entity.Id, nil)
		end, 1),
		entity.Bus.ModifyScrollCast:Subscribe(function(ctx: CombatTypes.ScrollCastContext)
			local fallbackDir: Vector3? = nil
			local playerBinding = _playerBindingsByEntityId[entity.Id]
			if ctx.TargetPosition ~= nil and playerBinding ~= nil and playerBinding.RootPart ~= nil and playerBinding.RootPart.Parent ~= nil then
				fallbackDir = tryFlattenXZ(ctx.TargetPosition - playerBinding.RootPart.Position)
			end
			snapPlayerFacingXZ(entity.Id, fallbackDir)
		end, 1),
		entity.Bus.ModifyDash:Subscribe(function(ctx: CombatTypes.DashContext)
			-- Record intended dash direction without writing hrp.CFrame on the server (avoids stalling client momentum).
			local dashDir = tryFlattenXZ(ctx.Direction)
			if dashDir ~= nil then
				_lastDashDirByEntityId[entity.Id] = dashDir
			end
		end, 1),
	}

	local binding: PlayerRigBinding = {
		Player = player,
		EntityId = entity.Id,
		Character = nil,
		Humanoid = nil,
		RootPart = nil,
		RightHand = nil,
		WeaponGripR = nil,
		WeaponMotor = nil,
		WeaponModel = nil,
		LeftHand = nil,
		WeaponGripL = nil,
		WeaponMotorL = nil,
		WeaponModelL = nil,
		WieldMode = "Single",
		WeaponId = nil,
		LastWalkSpeed = -1,
		LastHudSentAt = 0,
		LastHudVitalsHash = "",
		CharacterAddedConn = nil,
		DiedConn = nil,
		BusHandles = busHandles,
	}

	_playerBindingsByUserId[player.UserId] = binding
	_playerBindingsByEntityId[entity.Id] = binding

	binding.CharacterAddedConn = player.CharacterAdded:Connect(function(newCharacter: Model)
		task.spawn(bindPlayerCharacter, binding, newCharacter)
	end)

	if player.Character ~= nil then
		task.spawn(bindPlayerCharacter, binding, player.Character)
	end

	pushHudForBinding(binding, os.clock())
end

function WorldBridge:DetachPlayer(player: Player): ()
	local binding = _playerBindingsByUserId[player.UserId]
	if binding == nil then
		return
	end

	_playerBindingsByUserId[player.UserId] = nil
	_playerBindingsByEntityId[binding.EntityId] = nil
	_intendedFacingByEntityId[binding.EntityId] = nil
	_lastDashDirByEntityId[binding.EntityId] = nil
	_swingByEntityId[binding.EntityId] = nil
	_chargePoseByEntityId[binding.EntityId] = nil
	clearDashMotion(binding.EntityId, binding.RootPart)
	clearLiveLiftForEntity(binding.EntityId, binding.RootPart)
	_hudDirtyByEntityId[binding.EntityId] = nil

	for _, handle in ipairs(binding.BusHandles) do
		handle:Disconnect()
	end
	table.clear(binding.BusHandles)

	if binding.CharacterAddedConn ~= nil then
		binding.CharacterAddedConn:Disconnect()
		binding.CharacterAddedConn = nil
	end
	if binding.DiedConn ~= nil then
		binding.DiedConn:Disconnect()
		binding.DiedConn = nil
	end

	clearEquippedWeaponVisual(binding)
	LiveHitboxAdapter:UnbindEntity(binding.EntityId)
end

function WorldBridge:PushHudForPlayer(player: Player): ()
	local binding = _playerBindingsByUserId[player.UserId]
	if binding ~= nil then
		pushHudForBinding(binding, os.clock())
	end
end

function WorldBridge:Tick(dt: number): ()
	if not _initialized then
		return
	end

	local now = os.clock()

	-- 1. Step active server projectiles via LiveHitboxAdapter.
	LiveHitboxAdapter:Step(dt)

	-- 2. Sync live players: Transform, MoveSpeed/Swing Commitment, Procedural Swing Arc, Dash impulse, HUD sync.
	for _, binding in pairs(_playerBindingsByUserId) do
		local entity = EntityManager:GetEntity(binding.EntityId)
		if entity == nil then
			continue
		end

		local hrp = binding.RootPart
		local humanoid = binding.Humanoid
		if hrp ~= nil and hrp.Parent ~= nil then
			-- Step eased, wall-and-arena-clamped Dash/Lunge LinearVelocity with clean momentum stop.
			local dashImpulse = _dashImpulseByEntityId[entity.Id]
			if dashImpulse ~= nil then
				if now < dashImpulse.EndsAt and dashImpulse.Constraint ~= nil and dashImpulse.Constraint.Parent ~= nil then
					local speed = computeEasedMotionSpeed(dashImpulse, now)
					local lookAhead = math.max(dashImpulse.WallInset + 0.75, speed * math.max(dt, 0.02))
					local rayParams = buildWallRaycastParams(binding.Character)
					local wallHit = Workspace:Raycast(hrp.Position, dashImpulse.DirectionXZ * lookAhead, rayParams)
					local nextPos = hrp.Position + dashImpulse.DirectionXZ * math.max(dt, 0.016) * speed
					local clampedPos = clampPositionToActiveArena(nextPos)
					local hitArenaEdge = (Vector3.new(clampedPos.X - nextPos.X, 0, clampedPos.Z - nextPos.Z)).Magnitude > 0.25

					if wallHit ~= nil or hitArenaEdge or speed <= 0.1 then
						clearDashMotion(entity.Id, hrp, true)
					elseif dashImpulse.Constraint.VelocityConstraintMode == Enum.VelocityConstraintMode.Plane then
						dashImpulse.Constraint.PlaneVelocity = Vector2.new(
							dashImpulse.DirectionXZ.X * speed,
							dashImpulse.DirectionXZ.Z * speed
						)
					end
				else
					clearDashMotion(entity.Id, hrp, true)
				end
			end

			-- Authoritative player CFrame sync from live character HRP -> entity.CFrame.
			entity.CFrame = hrp.CFrame
		end

		-- MoveSpeed -> Humanoid.WalkSpeed with smooth Swing Commitment dip (NEVER Anchored!).
		if humanoid ~= nil and humanoid.Parent ~= nil then
			local baseMoveSpeed = math.max(0, entity.Stats:Get("MoveSpeed", now))
			local targetSpeed = baseMoveSpeed

			if entity.CombatState == "Dead" or entity.CombatState == "Staggered" then
				targetSpeed = 0
			else
				local swing = _swingByEntityId[entity.Id]
				local chargePose = _chargePoseByEntityId[entity.Id]
				local leftRestC0 = if binding.WeaponGripL ~= nil then binding.WeaponGripL.CFrame * CFrame.Angles(0, math.pi, 0) else nil

				if swing ~= nil then
					local elapsed = now - swing.StartTime
					local activeEnd = swing.WindupSeconds + swing.ActiveSeconds
					local total = activeEnd + swing.RecoverySeconds
					if elapsed >= total then
						_swingByEntityId[entity.Id] = nil
						if binding.WeaponMotor ~= nil and binding.WeaponGripR ~= nil then
							binding.WeaponMotor.C0 = binding.WeaponGripR.CFrame
						end
						if binding.WeaponMotorL ~= nil and leftRestC0 ~= nil then
							binding.WeaponMotorL.C0 = leftRestC0
						end
					else
						if elapsed < activeEnd then
							targetSpeed = baseMoveSpeed * SWING_COMMITMENT_SPEED_MULT
						else
							local recAlpha = math.clamp((elapsed - activeEnd) / math.max(0.01, swing.RecoverySeconds), 0, 1)
							local mult = SWING_COMMITMENT_SPEED_MULT + (1 - SWING_COMMITMENT_SPEED_MULT) * recAlpha
							targetSpeed = baseMoveSpeed * mult
						end

						if _proceduralWeaponSwingEnabled then
							local activeHand = swing.ActiveHand
							if binding.WeaponMotor ~= nil and binding.WeaponGripR ~= nil then
								if activeHand == "Right" or activeHand == "Both" then
									binding.WeaponMotor.C0 = binding.WeaponGripR.CFrame * computeProceduralSwingOffset(swing, elapsed, "Right")
								else
									binding.WeaponMotor.C0 = binding.WeaponGripR.CFrame
								end
							end
							if binding.WeaponMotorL ~= nil and leftRestC0 ~= nil then
								if activeHand == "Left" or activeHand == "Both" then
									binding.WeaponMotorL.C0 = leftRestC0 * computeProceduralSwingOffset(swing, elapsed, "Left")
								else
									binding.WeaponMotorL.C0 = leftRestC0
								end
							end
						end
					end
				elseif entity.CombatState == "Charging" or chargePose ~= nil then
					targetSpeed = baseMoveSpeed * WeaponComboEngine:GetChargeMoveSpeedMultiplier(entity, now)
					if _proceduralWeaponSwingEnabled and chargePose ~= nil then
						local chargeElapsed = now - chargePose.StartTime
						if binding.WeaponMotor ~= nil and binding.WeaponGripR ~= nil then
							binding.WeaponMotor.C0 = binding.WeaponGripR.CFrame
								* computeProceduralChargeOffset(chargeElapsed, chargePose.MaxChargeSeconds, now, "Right")
						end
						if binding.WeaponMotorL ~= nil and leftRestC0 ~= nil then
							binding.WeaponMotorL.C0 = leftRestC0
								* computeProceduralChargeOffset(chargeElapsed, chargePose.MaxChargeSeconds, now, "Left")
						end
					end
				elseif entity.CombatState == "Parrying" then
					targetSpeed = baseMoveSpeed * PARRY_STANCE_SPEED_MULT
				else
					if binding.WeaponMotor ~= nil and binding.WeaponGripR ~= nil and binding.WeaponMotor.C0 ~= binding.WeaponGripR.CFrame then
						binding.WeaponMotor.C0 = binding.WeaponGripR.CFrame
					end
					if binding.WeaponMotorL ~= nil and leftRestC0 ~= nil and binding.WeaponMotorL.C0 ~= leftRestC0 then
						binding.WeaponMotorL.C0 = leftRestC0
					end
				end
			end

			targetSpeed *= StatusEffectService:GetMoveSpeedMultiplier(entity, now)

			if math.abs(binding.LastWalkSpeed - targetSpeed) > 0.05 then
				humanoid.WalkSpeed = targetSpeed
				binding.LastWalkSpeed = targetSpeed
			end
		end

		-- Throttled ~10Hz HUD sync (and immediate push whenever vitals/equip changed).
		local currentHash = computeVitalsHash(entity)
		local isDirty = _hudDirtyByEntityId[entity.Id] == true or currentHash ~= binding.LastHudVitalsHash
		if isDirty or (now - binding.LastHudSentAt) >= HUD_SYNC_INTERVAL then
			pushHudForBinding(binding, now)
		end
	end

	-- 3. Mirror non-player EntityManager entities into Workspace/ActiveEncounter & spring back recoil.
	local activeMonsterIds: { [string]: boolean } = {}
	for _, entity in ipairs(EntityManager:GetAllEntities()) do
		if entity.Kind == "Monster" then
			activeMonsterIds[entity.Id] = true
			local visual = ensureMonsterMirrored(entity)
			if visual ~= nil then
				local visualMoved = false

				-- Step anchored monster kinematic impulse clamped cleanly inside playable arena bounds.
				local monsterImpulse = _monsterImpulseByEntityId[entity.Id]
				if monsterImpulse ~= nil then
					if now < monsterImpulse.EndsAt and visual.PrimaryPart.Anchored then
						local nextRawPos = visual.BaseCFrame.Position + monsterImpulse.Velocity * dt
						local clampedPos = clampPositionToActiveArena(nextRawPos)
						local offsetY = computeModelBottomOffset(visual.Model, visual.PrimaryPart)
						local floorY = resolveSafeFloorHeight(clampedPos, visual.BaseCFrame.Position.Y - offsetY)
						local finalY = if _liveLiftByEntityId[entity.Id] ~= nil
							then visual.BaseCFrame.Position.Y
							else (floorY + offsetY)
						visual.BaseCFrame = CFrame.new(clampedPos.X, finalY, clampedPos.Z) * visual.BaseCFrame.Rotation
						visualMoved = true
					else
						_monsterImpulseByEntityId[entity.Id] = nil
					end
				end

				-- Step smooth anchored monster vertical lift toward floorY + heightOffset.
				local activeLift = _liveLiftByEntityId[entity.Id]
				if activeLift ~= nil and not activeLift.IsPlayer and visual.PrimaryPart.Anchored then
					local curPos = visual.BaseCFrame.Position
					local alpha = 1 - math.exp(-MONSTER_LIFT_SMOOTH_RATE * dt)
					local nextY = curPos.Y + (activeLift.TargetY - curPos.Y) * alpha
					if math.abs(nextY - curPos.Y) > 0.005 then
						visual.BaseCFrame = CFrame.new(curPos.X, nextY, curPos.Z) * visual.BaseCFrame.Rotation
						visualMoved = true
					end
				end

				if visual.RecoilOffset.Magnitude > 0.02 then
					local decay = math.exp(-10 * dt)
					visual.RecoilOffset *= decay
					if visual.RecoilOffset.Magnitude <= 0.02 then
						visual.RecoilOffset = Vector3.zero
					end
					visualMoved = true
				end

				if visualMoved then
					local finalCF = visual.BaseCFrame + visual.RecoilOffset
					visual.Model:PivotTo(finalCF)
					entity.CFrame = finalCF
				end

				if entity.CombatState == "Dead" or entity.HP <= 0 then
					if visual.DeathMarkedAt == nil then
						visual.DeathMarkedAt = now
					elseif (now - (visual.DeathMarkedAt :: number)) >= MONSTER_DEATH_LINGER_SECONDS then
						destroyMonsterVisual(entity.Id)
					end
				end
			end
		end
	end

	-- Remove visuals for any monsters deleted from EntityManager.
	for entityId in pairs(_monsterVisualsById) do
		if not activeMonsterIds[entityId] then
			destroyMonsterVisual(entityId)
		end
	end
end

function WorldBridge:Reset(): ()
	if _combatIntentConn ~= nil then
		_combatIntentConn:Disconnect()
		_combatIntentConn = nil
	end
	if _presentationHandle ~= nil then
		_presentationHandle:Disconnect()
		_presentationHandle = nil
	end
	for _, binding in pairs(table.clone(_playerBindingsByUserId)) do
		WorldBridge:DetachPlayer(binding.Player)
	end
	for entityId in pairs(table.clone(_monsterVisualsById)) do
		destroyMonsterVisual(entityId)
	end
	for entityId in pairs(table.clone(_dashImpulseByEntityId)) do
		clearDashMotion(entityId, nil)
	end
	for entityId in pairs(table.clone(_liveLiftByEntityId)) do
		clearLiveLiftForEntity(entityId, nil)
	end
	table.clear(_intendedFacingByEntityId)
	table.clear(_lastDashDirByEntityId)
	table.clear(_swingByEntityId)
	table.clear(_chargePoseByEntityId)
	table.clear(_dashImpulseByEntityId)
	table.clear(_monsterImpulseByEntityId)
	table.clear(_liveLiftByEntityId)
	table.clear(_hudDirtyByEntityId)
	table.clear(_dummySpecsByEntityId)
	table.clear(_assignedMonsterSlotByEntityId)
	MotionService:SetLiveAdapter(nil)
	LiveHitboxAdapter:Reset()
	_studioDummiesSpawned = false
	_startClearingActive = false
	_dummyGeneration += 1
	_enemySpawnSlotCounter = 0
	_enemySpawnProvider = nil
	_playerSpawnProvider = nil
	_initialized = false
end

return WorldBridge
