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
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

local HitboxService = require(script.Parent.Parent.Combat.HitboxService)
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
}

type DashImpulseState = {
	Velocity: Vector3,
	EndsAt: number,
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
	WeaponId: string?,
	LastWalkSpeed: number,
	LastHudSentAt: number,
	LastHudVitalsHash: string,
	CharacterAddedConn: RBXScriptConnection?,
	DiedConn: RBXScriptConnection?,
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
local WEAPON_MOTOR_NAME = "WeaponMotor_R"
local HUD_SYNC_INTERVAL = 0.10 -- ~10Hz
local SWING_COMMITMENT_SPEED_MULT = 0.45
local PARRY_STANCE_SPEED_MULT = 0.35
local DUMMY_RESPAWN_SECONDS = 2.5
local MONSTER_DEATH_LINGER_SECONDS = 0.45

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

local _playerBindingsByUserId: { [number]: PlayerRigBinding } = {}
local _playerBindingsByEntityId: { [string]: PlayerRigBinding } = {}
local _swingByEntityId: { [string]: SwingState } = {}
local _dashImpulseByEntityId: { [string]: DashImpulseState } = {}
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

local function flattenXZ(vec: Vector3): Vector3
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return Vector3.new(0, 0, -1)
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
	binding.WeaponId = nil
end

local function equipWeaponOnBinding(binding: PlayerRigBinding, weaponId: string?): ()
	local character = binding.Character
	local rightHand = binding.RightHand
	local weaponGripR = binding.WeaponGripR
	if character == nil or character.Parent == nil or rightHand == nil or rightHand.Parent == nil or weaponGripR == nil then
		return
	end

	-- Remove any stale weapon or motor on this character.
	clearEquippedWeaponVisual(binding)
	local existingWeapon = character:FindFirstChild(EQUIPPED_WEAPON_NAME)
	if existingWeapon ~= nil then
		existingWeapon:Destroy()
	end
	local existingMotor = rightHand:FindFirstChild(WEAPON_MOTOR_NAME)
	if existingMotor ~= nil then
		existingMotor:Destroy()
	end

	if weaponId == nil or weaponId == "" then
		LiveHitboxAdapter:BindWeaponModel(binding.EntityId, nil)
		return
	end

	local weaponModel = AssetRegistry:GetWeaponModel(weaponId)
	weaponModel.Name = EQUIPPED_WEAPON_NAME
	weaponModel:SetAttribute("WeaponId", weaponId)
	weaponModel:SetAttribute("OwnerEntityId", binding.EntityId)

	local primary = weaponModel.PrimaryPart
	if primary == nil then
		weaponModel:Destroy()
		LiveHitboxAdapter:BindWeaponModel(binding.EntityId, nil)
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

	LiveHitboxAdapter:BindWeaponModel(binding.EntityId, weaponModel)
end

-- Computes procedural Motor6D C0 offset during a melee/cast swing so graybox weapons visually swing
-- AND sweep their ShapecastHitbox DmgPoints cleanly across the front arc even with placeholder AnimKeys.
local function computeProceduralSwingOffset(swing: SwingState, elapsed: number): CFrame
	local windup = math.max(0.03, swing.WindupSeconds)
	local active = math.max(0.05, swing.ActiveSeconds)
	local recovery = math.max(0.05, swing.RecoverySeconds)

	local isEvenStep = (swing.ComboStep % 2) == 0
	local isM2 = swing.ActionKind == "M2"
	local isCrit = swing.IsCritical

	local startYaw = if isM2 then math.rad(12) elseif isEvenStep then math.rad(72) else math.rad(-68)
	local endYaw = if isM2 then math.rad(-18) elseif isEvenStep then math.rad(-78) else math.rad(78)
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
			* CFrame.Angles(pitch, yaw, math.rad(if isEvenStep then 18 else -18))
	else
		local t = math.clamp((elapsed - windup - active) / recovery, 0, 1)
		local inv = 1 - t
		return CFrame.new(0, 0.1 * inv, reachZ * 0.25 * inv)
			* CFrame.Angles(activePitch * inv, endYaw * inv, 0)
	end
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

	_dashImpulseByEntityId[binding.EntityId] = nil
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
	if leftHand ~= nil then
		local gripOffsetL = if isLeftR15 then CFrame.new(0, -0.15, 0) else CFrame.new(0, -1.0, 0)
		ensureAttachment(leftHand, "WeaponGrip_L", gripOffsetL)
	end

	character:SetAttribute("EntityId", entity.Id)
	entity.CFrame = hrp.CFrame

	binding.Character = character
	binding.Humanoid = humanoid
	binding.RootPart = hrp
	binding.RightHand = rightHand
	binding.WeaponGripR = weaponGripR
	binding.LastWalkSpeed = -1

	LiveHitboxAdapter:BindEntityModel(entity.Id, character)
	equipWeaponOnBinding(binding, entity.Equipped.WeaponId)

	binding.DiedConn = humanoid.Died:Connect(function()
		HitboxService:CancelEntityHitboxes(entity.Id)
		_swingByEntityId[entity.Id] = nil
		_dashImpulseByEntityId[entity.Id] = nil
		LiveHitboxAdapter:BindWeaponModel(entity.Id, nil)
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
	local distance = if typeof(rawDistance) == "number" then math.max(0, rawDistance) else 14
	local rawIFrames = payload["IFrameSeconds"]
	local iframeSeconds = if typeof(rawIFrames) == "number" then math.max(0.10, rawIFrames) else 0.22

	-- DefenseService:TryDash displaced entity.CFrame along dash direction; extract horizontal travel dir.
	local delta = entity.CFrame.Position - hrp.Position
	local dashDir = if delta.Magnitude > 0.25 then flattenXZ(delta) else flattenXZ(hrp.CFrame.LookVector)

	if isBlink then
		-- Instant safe raycasted blink displacement (no BodyVelocity, never clips into solid walls).
		local rayParams = RaycastParams.new()
		rayParams.FilterType = Enum.RaycastFilterType.Exclude
		local exclude: { Instance } = { binding.Character }
		local projFolder = Workspace:FindFirstChild("CombatProjectiles")
		if projFolder ~= nil then
			table.insert(exclude, projFolder)
		end
		rayParams.FilterDescendantsInstances = exclude
		rayParams.RespectCanCollide = true

		local targetPos = hrp.Position + dashDir * distance
		local wallHit = Workspace:Raycast(hrp.Position, dashDir * distance, rayParams)
		if wallHit ~= nil then
			local safeDist = math.max(0, (wallHit.Position - hrp.Position).Magnitude - 1.75)
			targetPos = hrp.Position + dashDir * safeDist
		end

		local targetCF = CFrame.new(targetPos) * hrp.CFrame.Rotation
		binding.Character:PivotTo(targetCF)
		hrp.AssemblyLinearVelocity = Vector3.new(0, math.min(hrp.AssemblyLinearVelocity.Y, 0), 0)
		entity.CFrame = hrp.CFrame
	else
		-- Crisp AssemblyLinearVelocity impulse (NO BodyVelocity!).
		local dashSpeed = math.clamp(distance / math.max(0.15, iframeSeconds), 48, 92)
		local impulseVel = Vector3.new(dashDir.X * dashSpeed, math.max(hrp.AssemblyLinearVelocity.Y, 2.5), dashDir.Z * dashSpeed)
		hrp.AssemblyLinearVelocity = impulseVel
		_dashImpulseByEntityId[entityId] = {
			Velocity = Vector3.new(dashDir.X * dashSpeed, 0, dashDir.Z * dashSpeed),
			EndsAt = os.clock() + math.min(0.14, iframeSeconds * 0.65),
		}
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
	local speed = math.clamp(displacement.Magnitude * 6.5, 36, 72)
	hrp.AssemblyLinearVelocity = Vector3.new(dir.X * speed, math.max(hrp.AssemblyLinearVelocity.Y, 2), dir.Z * speed)
	_dashImpulseByEntityId[entityId] = {
		Velocity = Vector3.new(dir.X * speed, 0, dir.Z * speed),
		EndsAt = os.clock() + 0.12,
	}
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
	elseif eventType == "WeaponM1" or eventType == "WeaponCritical" or eventType == "WeaponM2" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			local windup = if typeof(payload["WindupSeconds"]) == "number" then payload["WindupSeconds"] :: number else 0.14
			local active = if typeof(payload["ActiveSeconds"]) == "number" then payload["ActiveSeconds"] :: number else 0.12
			local recovery = if typeof(payload["RecoverySeconds"]) == "number" then payload["RecoverySeconds"] :: number else 0.18
			local comboStep = if typeof(payload["ComboStep"]) == "number" then payload["ComboStep"] :: number else 1
			local isCritical = payload["IsCritical"] == true or eventType == "WeaponCritical"

			_swingByEntityId[entityId] = {
				StartTime = os.clock(),
				WindupSeconds = windup,
				ActiveSeconds = active,
				RecoverySeconds = recovery,
				ActionKind = if eventType == "WeaponM2" then "M2" elseif isCritical then "Critical" else "M1",
				ComboStep = comboStep,
				IsCritical = isCritical,
			}

			local lunge = payload["LungeDisplacement"]
			if typeof(lunge) == "Vector3" and (lunge :: Vector3).Magnitude > 0.1 then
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
			applyDashPhysics(entityId, payload)
			markEntityHudDirty(entityId)
		end
	elseif eventType == "ParryStart" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			HitboxService:CancelEntityHitboxes(entityId)
			_swingByEntityId[entityId] = nil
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
			_dashImpulseByEntityId[victimId] = nil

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
	elseif
		eventType == "ShieldGranted"
		or eventType == "ShieldBreak"
		or eventType == "EntityHealed"
		or eventType == "ScrollCast"
		or eventType == "ScrollLearned"
		or eventType == "ScrollBurned"
		or eventType == "RuneEquipped"
		or eventType == "ParrySuccess"
		or eventType == "ParryFail"
		or eventType == "DashEnd"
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

function WorldBridge:Init(): ()
	if _initialized then
		return
	end
	_initialized = true

	getOrCreateEncounterFolder()
	LiveHitboxAdapter:Init()
	_runStateSyncRemote = Remotes.GetGameRemotes().RunStateSync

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
		WeaponId = nil,
		LastWalkSpeed = -1,
		LastHudSentAt = 0,
		LastHudVitalsHash = "",
		CharacterAddedConn = nil,
		DiedConn = nil,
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
	_swingByEntityId[binding.EntityId] = nil
	_dashImpulseByEntityId[binding.EntityId] = nil
	_hudDirtyByEntityId[binding.EntityId] = nil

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
			-- Maintain brief crisp AssemblyLinearVelocity impulse during standard Dash / Knife lunge.
			local dashImpulse = _dashImpulseByEntityId[entity.Id]
			if dashImpulse ~= nil then
				if now < dashImpulse.EndsAt then
					hrp.AssemblyLinearVelocity = Vector3.new(
						dashImpulse.Velocity.X,
						hrp.AssemblyLinearVelocity.Y,
						dashImpulse.Velocity.Z
					)
				else
					_dashImpulseByEntityId[entity.Id] = nil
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
				if swing ~= nil then
					local elapsed = now - swing.StartTime
					local activeEnd = swing.WindupSeconds + swing.ActiveSeconds
					local total = activeEnd + swing.RecoverySeconds
					if elapsed >= total then
						_swingByEntityId[entity.Id] = nil
						if binding.WeaponMotor ~= nil and binding.WeaponGripR ~= nil then
							binding.WeaponMotor.C0 = binding.WeaponGripR.CFrame
						end
					else
						if elapsed < activeEnd then
							targetSpeed = baseMoveSpeed * SWING_COMMITMENT_SPEED_MULT
						else
							local recAlpha = math.clamp((elapsed - activeEnd) / math.max(0.01, swing.RecoverySeconds), 0, 1)
							local mult = SWING_COMMITMENT_SPEED_MULT + (1 - SWING_COMMITMENT_SPEED_MULT) * recAlpha
							targetSpeed = baseMoveSpeed * mult
						end

						if _proceduralWeaponSwingEnabled and binding.WeaponMotor ~= nil and binding.WeaponGripR ~= nil then
							binding.WeaponMotor.C0 = binding.WeaponGripR.CFrame * computeProceduralSwingOffset(swing, elapsed)
						end
					end
				elseif entity.CombatState == "Parrying" then
					targetSpeed = baseMoveSpeed * PARRY_STANCE_SPEED_MULT
				else
					if binding.WeaponMotor ~= nil and binding.WeaponGripR ~= nil and binding.WeaponMotor.C0 ~= binding.WeaponGripR.CFrame then
						binding.WeaponMotor.C0 = binding.WeaponGripR.CFrame
					end
				end
			end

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
				if visual.RecoilOffset.Magnitude > 0.02 then
					local decay = math.exp(-10 * dt)
					visual.RecoilOffset *= decay
					if visual.RecoilOffset.Magnitude <= 0.02 then
						visual.RecoilOffset = Vector3.zero
					end
					visual.Model:PivotTo(visual.BaseCFrame + visual.RecoilOffset)
					entity.CFrame = visual.BaseCFrame + visual.RecoilOffset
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
	table.clear(_swingByEntityId)
	table.clear(_dashImpulseByEntityId)
	table.clear(_hudDirtyByEntityId)
	table.clear(_dummySpecsByEntityId)
	table.clear(_assignedMonsterSlotByEntityId)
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
