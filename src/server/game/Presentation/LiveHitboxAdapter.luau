--!strict

-- Live 3D Hitbox Adapter implementing HITBOX_SPEC.md.
-- ONLY module in the project permitted to `require(ReplicatedStorage.Shared.Vendor.ShapecastHitbox)`.
-- Owns:
--   1. Per-weapon / per-monster cached ShapecastHitbox lifecycle & mandatory cleanCallbacks() cleanup.
--   2. Stationary point-blank overlap safety check (GetPartBoundsInRadius / GetPartBoundsInBox).
--   3. Y-ignored horizontal-corridor auto-pitch ranged solver (ZERO velocity prediction).
--   4. Heartbeat-stepped ShapecastHitbox ProjectileRunner with MaxTargets pierce cap & wall despawn.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local Workspace = game:GetService("Workspace")

local AssetRegistry = require(ReplicatedStorage.Shared.Assets.AssetRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ShapecastHitbox = require(ReplicatedStorage.Shared.Vendor.ShapecastHitbox)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

local HitboxService = require(script.Parent.Parent.Combat.HitboxService)
local StatusEffectService = require(script.Parent.Parent.Combat.StatusEffectService)

type VendorHitbox = ShapecastHitbox.Hitbox
type VendorSegment = ShapecastHitbox.Segment

type CachedHitboxEntry = {
	Model: Model,
	Hitbox: VendorHitbox,
}

type ActiveMeleeSwing = {
	EntityId: string,
	Token: number,
	Cancelled: boolean,
	Completed: boolean,
	Hitboxes: { VendorHitbox },
	OnComplete: ((cancelled: boolean) -> ())?,
}

type PendingWindup = {
	Token: number,
	Cancelled: boolean,
	OnCancel: (() -> ())?,
}

type ActiveProjectile = {
	RuntimeId: string,
	Carrier: Model,
	PrimaryPart: BasePart,
	Hitbox: VendorHitbox,
	Direction: Vector3,
	Speed: number,
	Range: number,
	Traveled: number,
	Elapsed: number,
	MaxLifetime: number,
	UseLifetime: boolean,
	CurrentPos: Vector3,
	PendingExpire: boolean,
	Finished: boolean,
}

local PROJECTILES_FOLDER_NAME = "CombatProjectiles"
local VFX_FOLDER_NAME = "CombatVfx"
local ACTIVE_ARENA_NAME = "ActiveArena"
local ACTIVE_ENCOUNTER_NAME = "ActiveEncounter"
local HITBOX_RESOLUTION = 240
local DEFAULT_TARGET_HIT_RADIUS = 1.5
local MELEE_RANGE_TOLERANCE_STUDS = 5.0
local PROJECTILE_LAUNCH_Y_OFFSET = 0.65 -- torso/chest launch clearance above HumanoidRootPart center (studs)
local FLOOR_NORMAL_Y_THRESHOLD = 0.55 -- upward walkable floor/top surface normal threshold

-- Tunable full-360° XZ character-facing ranged targeting constants.
local MIN_CORRIDOR_HALF_WIDTH = 6.0 -- lateral corridor forgiveness in arbitrary 360° XZ space (studs)
local SOFT_AIM_CONE_DEGREES = 28 -- forward soft-aim half-angle cone in XZ (degrees)
local MIN_PROJECTILE_SWEEP_RADIUS = 2.25 -- minimum Spherecast radius for ranged projectiles (studs)

local _entityModelsById: { [string]: Model } = {}
local _weaponModelsById: { [string]: Model } = {}
local _weaponModelsLeftById: { [string]: Model } = {}
local _cachedHitboxesByEntityId: { [string]: CachedHitboxEntry } = {}
local _cachedHitboxesLeftByEntityId: { [string]: CachedHitboxEntry } = {}
local _activeMeleeByEntityId: { [string]: ActiveMeleeSwing } = {}
local _pendingWindupsByEntityId: { [string]: { PendingWindup } } = {}
local _activeProjectiles: { ActiveProjectile } = {}
local _extraIgnoredInstances: { Instance } = {}

local _swingSeq = 0
local _windupSeq = 0
local _projectileSeq = 0
local _projectilesFolder: Folder? = nil

local function getOrCreateProjectilesFolder(): Folder
	if _projectilesFolder ~= nil and _projectilesFolder.Parent ~= nil then
		return _projectilesFolder
	end
	local existing = Workspace:FindFirstChild(PROJECTILES_FOLDER_NAME)
	if existing ~= nil and existing:IsA("Folder") then
		_projectilesFolder = existing
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = PROJECTILES_FOLDER_NAME
	folder.Parent = Workspace
	_projectilesFolder = folder
	return folder
end

local function isLiving(entity: CombatTypes.Entity): boolean
	return entity.CombatState ~= "Dead" and entity.HP > 0
end

local function countSegments(hitbox: VendorHitbox): number
	local count = 0
	for _ in pairs(hitbox:GetAllSegments()) do
		count += 1
	end
	return count
end

local function destroyCachedHitboxInMap(
	cacheMap: { [string]: CachedHitboxEntry },
	entityId: string
): ()
	local entry = cacheMap[entityId]
	if entry == nil then
		return
	end
	cacheMap[entityId] = nil
	if entry.Hitbox.Active then
		entry.Hitbox:HitStop()
	end
	pcall(function()
		entry.Hitbox:Destroy()
	end)
end

local function destroyCachedHitbox(entityId: string): ()
	destroyCachedHitboxInMap(_cachedHitboxesByEntityId, entityId)
	destroyCachedHitboxInMap(_cachedHitboxesLeftByEntityId, entityId)
end

local function ensureCachedHitboxInMap(
	cacheMap: { [string]: CachedHitboxEntry },
	entityId: string,
	model: Model,
	isWeapon: boolean
): VendorHitbox
	local existing = cacheMap[entityId]
	if existing ~= nil and existing.Model == model then
		if countSegments(existing.Hitbox) == 0 then
			if isWeapon then
				AssetRegistry:EnsureWeaponAttachments(model)
			else
				AssetRegistry:EnsureMonsterAttachments(model)
			end
			existing.Hitbox:Reconcile()
		end
		return existing.Hitbox
	end

	destroyCachedHitboxInMap(cacheMap, entityId)

	local baseParams = RaycastParams.new()
	baseParams.FilterType = Enum.RaycastFilterType.Exclude
	baseParams.RespectCanCollide = false

	local hitbox = ShapecastHitbox.new(model, baseParams)
	hitbox:SetResolution(HITBOX_RESOLUTION)

	if countSegments(hitbox) == 0 then
		if isWeapon then
			AssetRegistry:EnsureWeaponAttachments(model)
		else
			AssetRegistry:EnsureMonsterAttachments(model)
		end
		hitbox:Reconcile()
	end

	cacheMap[entityId] = {
		Model = model,
		Hitbox = hitbox,
	}
	return hitbox
end

local function ensureCachedHitboxForModel(entityId: string, model: Model, isWeapon: boolean): VendorHitbox
	return ensureCachedHitboxInMap(_cachedHitboxesByEntityId, entityId, model, isWeapon)
end

local function resolveEntityFromInstance(hitInstance: Instance?): (CombatTypes.Entity?, Model?)
	local cursor: Instance? = hitInstance
	while cursor ~= nil and cursor ~= Workspace do
		local rawId = cursor:GetAttribute("EntityId")
		if typeof(rawId) == "string" and rawId ~= "" then
			local entity = EntityManager:GetEntity(rawId)
			local model = if cursor:IsA("Model") then cursor else cursor:FindFirstAncestorOfClass("Model")
			return entity, model
		end

		if cursor:IsA("Model") then
			local player = Players:GetPlayerFromCharacter(cursor)
			if player ~= nil then
				local entity = EntityManager:GetEntityByPlayer(player)
				if entity ~= nil then
					return entity, cursor
				end
			end
		end

		cursor = cursor.Parent
	end
	return nil, nil
end

local function collectExcludeList(
	source: CombatTypes.Entity,
	includeAllies: boolean,
	extraExclude: Instance?
): { Instance }
	local exclude: { Instance } = {}
	local seen: { [Instance]: boolean } = {}

	local function addExclude(inst: Instance?): ()
		if inst ~= nil and inst.Parent ~= nil and not seen[inst] then
			seen[inst] = true
			table.insert(exclude, inst)
		end
	end

	addExclude(_entityModelsById[source.Id])
	addExclude(_weaponModelsById[source.Id])
	addExclude(_weaponModelsLeftById[source.Id])
	if source.Player ~= nil then
		addExclude(source.Player.Character)
	end

	addExclude(getOrCreateProjectilesFolder())
	addExclude(Workspace:FindFirstChild(VFX_FOLDER_NAME))
	addExclude(extraExclude)

	for _, inst in ipairs(_extraIgnoredInstances) do
		addExclude(inst)
	end

	if not includeAllies then
		for _, candidate in ipairs(EntityManager:GetAllEntities()) do
			if candidate.Id ~= source.Id and candidate.Team == source.Team then
				addExclude(_entityModelsById[candidate.Id])
				addExclude(_weaponModelsById[candidate.Id])
				addExclude(_weaponModelsLeftById[candidate.Id])
				if candidate.Player ~= nil then
					addExclude(candidate.Player.Character)
				end
			end
		end
	end

	return exclude
end

local function buildRaycastParams(
	source: CombatTypes.Entity,
	includeAllies: boolean,
	extraExclude: Instance?
): RaycastParams
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.RespectCanCollide = false
	params.FilterDescendantsInstances = collectExcludeList(source, includeAllies, extraExclude)
	return params
end

local function buildOverlapParams(
	source: CombatTypes.Entity,
	includeAllies: boolean,
	extraExclude: Instance?
): OverlapParams
	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.RespectCanCollide = false
	params.FilterDescendantsInstances = collectExcludeList(source, includeAllies, extraExclude)
	return params
end

local function appendFilterExclude(params: RaycastParams, instanceToExclude: Instance?): ()
	if instanceToExclude == nil then
		return
	end
	local list = params.FilterDescendantsInstances
	if table.find(list, instanceToExclude) == nil then
		table.insert(list, instanceToExclude)
		params.FilterDescendantsInstances = list
	end
end

local function appendUniqueExclude(list: { Instance }, seen: { [Instance]: boolean }, inst: Instance?): ()
	if inst ~= nil and inst.Parent ~= nil and not seen[inst] then
		seen[inst] = true
		table.insert(list, inst)
	end
end

-- Excludes non-blocking walkable floor surfaces (and raised ledge/platform geometry when auto-targeting
-- a hostile in the forward corridor/cone) so wide entity-forgiveness Spherecasts never detonate on
-- ArenaFloor or clip ledge lips short of ground or elevated enemies. Perimeter ClipWalls still block.
local function buildProjectileRaycastParams(
	source: CombatTypes.Entity,
	includeAllies: boolean,
	carrier: Instance?,
	hasLockedTarget: boolean
): RaycastParams
	local exclude = collectExcludeList(source, includeAllies, carrier)
	local seen: { [Instance]: boolean } = {}
	for _, inst in ipairs(exclude) do
		seen[inst] = true
	end

	appendUniqueExclude(exclude, seen, Workspace:FindFirstChild("Baseplate"))

	local activeArena = Workspace:FindFirstChild(ACTIVE_ARENA_NAME)
	if activeArena ~= nil then
		appendUniqueExclude(exclude, seen, activeArena:FindFirstChild("Backdrop"))
		appendUniqueExclude(exclude, seen, activeArena:FindFirstChild("Markers"))

		local geometry = activeArena:FindFirstChild("Geometry")
		if geometry ~= nil then
			if hasLockedTarget then
				-- Keep perimeter ClipWalls collidable while allowing auto-pitched shots to clear floor & ledge lips.
				appendUniqueExclude(exclude, seen, geometry)
			else
				for _, child in ipairs(geometry:GetChildren()) do
					local lowerName = string.lower(child.Name)
					if
						string.find(lowerName, "floor", 1, true) ~= nil
						or string.find(lowerName, "ground", 1, true) ~= nil
						or string.find(lowerName, "trail", 1, true) ~= nil
						or string.find(lowerName, "curb", 1, true) ~= nil
					then
						appendUniqueExclude(exclude, seen, child)
					end
				end
			end
		end
	end

	if hasLockedTarget then
		local activeEncounter = Workspace:FindFirstChild(ACTIVE_ENCOUNTER_NAME)
		if activeEncounter ~= nil then
			for _, child in ipairs(activeEncounter:GetChildren()) do
				-- Exclude non-Model fallback platform Parts (e.g., TrainingPlatform_Elevated) without excluding enemy Models.
				if child:IsA("BasePart") then
					appendUniqueExclude(exclude, seen, child)
				end
			end
		end
	end

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.RespectCanCollide = false
	params.FilterDescendantsInstances = exclude
	return params
end

local function isNonBlockingFloorOrLedgeHit(
	hitPart: BasePart,
	hitNormal: Vector3,
	hasLockedTarget: boolean
): boolean
	-- Never prematurely detonate on upward-facing walkable floors/slopes/ledge tops grazed by wide Spherecasts.
	if hitNormal.Y >= FLOOR_NORMAL_Y_THRESHOLD then
		return true
	end

	local lowerName = string.lower(hitPart.Name)
	if lowerName == "arenafloor" or lowerName == "baseplate" then
		return true
	end

	if hasLockedTarget then
		if
			string.find(lowerName, "ledge", 1, true) ~= nil
			or string.find(lowerName, "platform", 1, true) ~= nil
			or string.find(lowerName, "step", 1, true) ~= nil
		then
			return true
		end
		local activeArena = Workspace:FindFirstChild(ACTIVE_ARENA_NAME)
		if activeArena ~= nil then
			local geometry = activeArena:FindFirstChild("Geometry")
			if geometry ~= nil and hitPart:IsDescendantOf(geometry) then
				return true
			end
		end
	end

	return false
end

local function getTargetCenterAndHitRadius(entity: CombatTypes.Entity): (Vector3, number)
	local model = _entityModelsById[entity.Id]
	if model == nil and entity.Player ~= nil then
		model = entity.Player.Character
	end

	if model ~= nil and model.Parent ~= nil then
		local primary = model.PrimaryPart or model:FindFirstChild("HumanoidRootPart")
		if primary ~= nil and primary:IsA("BasePart") then
			local size = primary.Size
			local radius = math.clamp(math.max(size.X, size.Z) * 0.5 + 0.35, 1.0, 6.0)
			-- Aim at upper-torso height so projectiles stay well clear of floor contact and ledge lips.
			local torsoLiftY = math.min(0.65, size.Y * 0.18)
			return primary.Position + Vector3.new(0, torsoLiftY, 0), radius
		end
	end

	return entity.CFrame.Position, DEFAULT_TARGET_HIT_RADIUS
end

local function flattenXZ(vec: Vector3): Vector3
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude >= 1e-4 then
		return flat.Unit
	end
	return Vector3.new(0, 0, -1)
end

-- Originate ranged scans and projectile casts directly from HumanoidRootPart (with safe torso/chest Y
-- clearance above floor contact) along the flattened XZ HumanoidRootPart.CFrame.LookVector.
-- When preferHitOrigin is true (enemy non-soft-aim shots), prefer the rig's HitOrigin attachment per WORLD_CONTRACT.md.
local function getRangedOriginAndFacing(
	source: CombatTypes.Entity,
	origin: CFrame?,
	preferHitOrigin: boolean?
): (Vector3, Vector3)
	local entityModel = _entityModelsById[source.Id]
	if entityModel == nil and source.Player ~= nil then
		entityModel = source.Player.Character
	end

	if entityModel ~= nil and entityModel.Parent ~= nil then
		local primary = entityModel:FindFirstChild("HumanoidRootPart") or entityModel.PrimaryPart
		local facingXZ = if primary ~= nil and primary:IsA("BasePart")
			then flattenXZ(primary.CFrame.LookVector)
			else flattenXZ((origin or source.CFrame).LookVector)

		if preferHitOrigin == true then
			local hitOrigin = entityModel:FindFirstChild("HitOrigin", true)
			if hitOrigin ~= nil and hitOrigin:IsA("Attachment") then
				return hitOrigin.WorldPosition, facingXZ
			end
		end

		if primary ~= nil and primary:IsA("BasePart") then
			return primary.Position + Vector3.new(0, PROJECTILE_LAUNCH_Y_OFFSET, 0), facingXZ
		end
	end

	local fallbackCFrame = origin or source.CFrame
	return fallbackCFrame.Position, flattenXZ(fallbackCFrame.LookVector)
end

local function registerPendingWindup(entityId: string, onCancel: (() -> ())?): PendingWindup
	_windupSeq += 1
	local record: PendingWindup = {
		Token = _windupSeq,
		Cancelled = false,
		OnCancel = onCancel,
	}
	local list = _pendingWindupsByEntityId[entityId]
	if list == nil then
		list = {}
		_pendingWindupsByEntityId[entityId] = list
	end
	table.insert(list, record)
	return record
end

local function unregisterPendingWindup(entityId: string, record: PendingWindup): ()
	local list = _pendingWindupsByEntityId[entityId]
	if list == nil then
		return
	end
	for i = #list, 1, -1 do
		if list[i] == record then
			table.remove(list, i)
			break
		end
	end
	if #list == 0 then
		_pendingWindupsByEntityId[entityId] = nil
	end
end

local function isMeleeCancelledByState(source: CombatTypes.Entity): boolean
	return source.CombatState == "Dead"
		or source.HP <= 0
		or source.CombatState == "Staggered"
		or StatusEffectService:IsControlLocked(source)
end

local function finishMeleeSwingOnce(swing: ActiveMeleeSwing, cancelled: boolean): ()
	if swing.Completed then
		return
	end
	swing.Completed = true
	if _activeMeleeByEntityId[swing.EntityId] == swing then
		_activeMeleeByEntityId[swing.EntityId] = nil
	end
	if cancelled then
		PresentationBus:Emit("MeleeSwingStopped", {
			EntityId = swing.EntityId,
			Cancelled = true,
		})
	end
	if swing.OnComplete ~= nil then
		swing.OnComplete(cancelled)
	end
end

local LiveHitboxAdapter = {}
LiveHitboxAdapter.MIN_CORRIDOR_HALF_WIDTH = MIN_CORRIDOR_HALF_WIDTH
LiveHitboxAdapter.SOFT_AIM_CONE_DEGREES = SOFT_AIM_CONE_DEGREES
LiveHitboxAdapter.MIN_PROJECTILE_SWEEP_RADIUS = MIN_PROJECTILE_SWEEP_RADIUS

function LiveHitboxAdapter:Init(): ()
	getOrCreateProjectilesFolder()
end

function LiveHitboxAdapter:AddIgnoredInstance(inst: Instance): ()
	if table.find(_extraIgnoredInstances, inst) == nil then
		table.insert(_extraIgnoredInstances, inst)
	end
end

function LiveHitboxAdapter:GetEntityModel(entityId: string): Model?
	return _entityModelsById[entityId]
end

function LiveHitboxAdapter:GetWeaponModel(entityId: string): Model?
	return _weaponModelsById[entityId]
end

function LiveHitboxAdapter:BindEntityModel(entityId: string, model: Model, weaponModel: Model?): ()
	_entityModelsById[entityId] = model
	if weaponModel ~= nil then
		LiveHitboxAdapter:BindWeaponModel(entityId, weaponModel)
	elseif _weaponModelsById[entityId] == nil then
		-- Monsters without a separate weapon model bind ShapecastHitbox directly to their rig.
		local entity = EntityManager:GetEntity(entityId)
		if entity ~= nil and entity.Kind == "Monster" then
			ensureCachedHitboxForModel(entityId, model, false)
		end
	end
end

function LiveHitboxAdapter:BindWeaponModel(entityId: string, weaponModel: Model?, leftWeaponModel: Model?): ()
	LiveHitboxAdapter:CancelEntityHitboxes(entityId)

	if weaponModel == nil then
		_weaponModelsById[entityId] = nil
		destroyCachedHitboxInMap(_cachedHitboxesByEntityId, entityId)
	else
		_weaponModelsById[entityId] = weaponModel
		ensureCachedHitboxInMap(_cachedHitboxesByEntityId, entityId, weaponModel, true)
	end

	if leftWeaponModel == nil then
		_weaponModelsLeftById[entityId] = nil
		destroyCachedHitboxInMap(_cachedHitboxesLeftByEntityId, entityId)
	else
		_weaponModelsLeftById[entityId] = leftWeaponModel
		ensureCachedHitboxInMap(_cachedHitboxesLeftByEntityId, entityId, leftWeaponModel, true)
	end
end

function LiveHitboxAdapter:UnbindEntity(entityId: string): ()
	LiveHitboxAdapter:CancelEntityHitboxes(entityId)
	destroyCachedHitbox(entityId)
	_entityModelsById[entityId] = nil
	_weaponModelsById[entityId] = nil
	_weaponModelsLeftById[entityId] = nil
end

function LiveHitboxAdapter.CancelEntityHitboxes(_self: HitboxService.LiveAdapter, entityId: string): ()
	-- Cancel any pending windups (both melee & ranged pre-launch).
	local pending = _pendingWindupsByEntityId[entityId]
	if pending ~= nil then
		_pendingWindupsByEntityId[entityId] = nil
		for _, record in ipairs(pending) do
			if not record.Cancelled then
				record.Cancelled = true
				if record.OnCancel ~= nil then
					record.OnCancel()
				end
			end
		end
	end

	-- Cancel any active melee swing immediately via hitbox:HitStop() across all active hands.
	local activeSwing = _activeMeleeByEntityId[entityId]
	if activeSwing ~= nil then
		activeSwing.Cancelled = true
		for _, hitbox in ipairs(activeSwing.Hitboxes) do
			if hitbox.Active then
				hitbox:HitStop()
			end
		end
		finishMeleeSwingOnce(activeSwing, true)
	end
end

-- HITBOX_SPEC.md Section 4.1:
-- Full 360° XZ character-facing directional targeting (originating from HumanoidRootPart, Y-ignored,
-- corridor half-width OR 28° half-angle soft-aim cone) -> exact 3D elevation-locked launchDir with ZERO velocity prediction.
-- When disableSoftAim == true (enemy telegraphed Line shots), bypasses soft-aim assist and fires strictly along explicitDirection / aimXZ.
function LiveHitboxAdapter:ResolveRangedLaunch(
	source: CombatTypes.Entity,
	spec: CombatTypes.HitboxSpec,
	origin: CFrame?,
	_targetPosition: Vector3?,
	disableSoftAim: boolean?,
	explicitDirection: Vector3?
): (Vector3, Vector3, string?)
	-- 1. Extract HumanoidRootPart / HitOrigin origin & flattened 360° XZ character facing vector (never mouse aim).
	local spawnPos, aimXZ = getRangedOriginAndFacing(source, origin, disableSoftAim)
	if explicitDirection ~= nil and explicitDirection.Magnitude > 1e-4 then
		aimXZ = flattenXZ(explicitDirection)
	end

	-- Strict directional mode for enemy telegraphed Line shots: zero corridor/cone soft-aim assist.
	if disableSoftAim == true then
		local strictDir = if explicitDirection ~= nil and explicitDirection.Magnitude > 1e-4
			then explicitDirection.Unit
			else aimXZ
		return spawnPos, strictDir, nil
	end

	local perpXZ = Vector3.new(-aimXZ.Z, 0, aimXZ.X) -- unit perpendicular axis in arbitrary XZ space
	local range = math.max(1, spec.Range or 30.0)

	-- 2. Full 360° XZ directional scan (ignores Y completely, zero velocity prediction).
	local corridorHalfWidth = math.max(spec.Radius or 2.5, MIN_CORRIDOR_HALF_WIDTH)
	local softConeHalfDeg = SOFT_AIM_CONE_DEGREES
	if spec.AngleDegrees ~= nil and spec.AngleDegrees > 0 then
		softConeHalfDeg = math.max(softConeHalfDeg, math.clamp(spec.AngleDegrees * 0.5, 1, 85))
	end
	local softConeHalfRad = math.rad(softConeHalfDeg)
	local tanHalfCone = math.tan(softConeHalfRad)
	local includeAllies = spec.IncludeAllies == true

	local bestTargetPos: Vector3? = nil
	local bestTargetId: string? = nil
	local bestScore = math.huge
	local bestLateral = math.huge
	local bestForward = math.huge

	for _, candidate in ipairs(EntityManager:GetAllEntities()) do
		if candidate.Id ~= source.Id and isLiving(candidate) then
			if includeAllies or candidate.Team ~= source.Team then
				local targetPos, targetHitRadius = getTargetCenterAndHitRadius(candidate)
				local deltaXZ = Vector3.new(targetPos.X - spawnPos.X, 0, targetPos.Z - spawnPos.Z)
				local forwardDist = deltaXZ:Dot(aimXZ)
				local distXZ = deltaXZ.Magnitude

				if forwardDist > 0 and forwardDist <= range and distXZ <= range + targetHitRadius then
					local lateralOffset = math.abs(deltaXZ:Dot(perpXZ))
					local inCorridor = lateralOffset <= (corridorHalfWidth + targetHitRadius)
					local inSoftCone = lateralOffset <= (forwardDist * tanHalfCone + targetHitRadius)

					if inCorridor or inSoftCone then
						local angleRad = math.atan2(lateralOffset, forwardDist)
						local normAngle = angleRad / math.max(1e-4, softConeHalfRad)
						local normForward = forwardDist / range
						-- Prioritize tightest angular alignment combined with nearest forward distance.
						local score = normAngle * 1.6 + normForward

						local isBetter = false
						if score < bestScore - 1e-4 then
							isBetter = true
						elseif math.abs(score - bestScore) <= 1e-4 then
							if lateralOffset < bestLateral - 1e-4 then
								isBetter = true
							elseif math.abs(lateralOffset - bestLateral) <= 1e-4 then
								if forwardDist < bestForward - 1e-4 then
									isBetter = true
								elseif math.abs(forwardDist - bestForward) <= 1e-4 and (bestTargetId == nil or candidate.Id < bestTargetId) then
									isBetter = true
								end
							end
						end

						if isBetter then
							bestScore = score
							bestLateral = lateralOffset
							bestForward = forwardDist
							bestTargetPos = targetPos
							bestTargetId = candidate.Id
						end
					end
				end
			end
		end
	end

	-- 3. Lock straight 3D launchDir to target's instantaneous center (zero velocity prediction; flat aimXZ if none).
	local launchDir: Vector3
	if bestTargetPos ~= nil then
		local toTarget3D = bestTargetPos - spawnPos
		if toTarget3D.Magnitude > 1e-4 then
			launchDir = toTarget3D.Unit
		else
			launchDir = aimXZ
		end
	else
		launchDir = aimXZ
	end

	return spawnPos, launchDir, bestTargetId
end

-- HITBOX_SPEC.md Section 3: Melee sweep using cached per-hand ShapecastHitbox(es).
function LiveHitboxAdapter.ExecuteMeleeWindow(
	_self: HitboxService.LiveAdapter,
	request: HitboxService.MeleeWindowRequest
): boolean
	local source = request.Source
	local entityId = source.Id
	local activeHand: CombatTypes.ActiveHand = request.ActiveHand or "Right"

	-- Cancel any stale swing on this entity before starting a new one.
	LiveHitboxAdapter:CancelEntityHitboxes(entityId)

	_swingSeq += 1
	local swingToken = _swingSeq

	local function resolveHandHitboxes(): ({ VendorHitbox }, { Model })
		local hitboxes: { VendorHitbox } = {}
		local boundModels: { Model } = {}
		local seenHb: { [VendorHitbox]: boolean } = {}

		local function push(hb: VendorHitbox?, model: Model?): ()
			if hb ~= nil and not seenHb[hb] then
				seenHb[hb] = true
				table.insert(hitboxes, hb)
			end
			if model ~= nil and table.find(boundModels, model) == nil then
				table.insert(boundModels, model)
			end
		end

		local rightEntry = _cachedHitboxesByEntityId[entityId]
		local rightWeapon = _weaponModelsById[entityId]
		local rightHb: VendorHitbox? = if rightEntry ~= nil then rightEntry.Hitbox else nil
		if rightHb == nil then
			if rightWeapon ~= nil and rightWeapon.Parent ~= nil then
				rightHb = ensureCachedHitboxInMap(_cachedHitboxesByEntityId, entityId, rightWeapon, true)
			end
		end

		local leftEntry = _cachedHitboxesLeftByEntityId[entityId]
		local leftWeapon = _weaponModelsLeftById[entityId]
		local leftHb: VendorHitbox? = if leftEntry ~= nil then leftEntry.Hitbox else nil
		if leftHb == nil and leftWeapon ~= nil and leftWeapon.Parent ~= nil then
			leftHb = ensureCachedHitboxInMap(_cachedHitboxesLeftByEntityId, entityId, leftWeapon, true)
		end

		if activeHand == "Left" then
			if leftHb ~= nil then
				push(leftHb, leftWeapon)
			elseif rightHb ~= nil then
				push(rightHb, rightWeapon)
			end
		elseif activeHand == "Both" then
			push(rightHb, rightWeapon)
			push(leftHb, leftWeapon)
		else
			push(rightHb, rightWeapon)
		end

		if #hitboxes == 0 then
			local entityModel = _entityModelsById[entityId]
			if entityModel ~= nil and entityModel.Parent ~= nil then
				local rigHb = ensureCachedHitboxInMap(_cachedHitboxesByEntityId, entityId, entityModel, false)
				push(rigHb, entityModel)
			end
		end

		return hitboxes, boundModels
	end

	local initialHitboxes, _ = resolveHandHitboxes()
	local swing: ActiveMeleeSwing = {
		EntityId = entityId,
		Token = swingToken,
		Cancelled = false,
		Completed = false,
		Hitboxes = initialHitboxes,
		OnComplete = request.OnComplete,
	}
	_activeMeleeByEntityId[entityId] = swing

	local windupSeconds = math.max(0, request.WindupSeconds)
	local activeSeconds = math.max(0.05, request.ActiveSeconds)
	local totalPasses = math.max(1, math.floor(request.TotalPasses or 1))
	local includeAllies = request.Spec.IncludeAllies == true
	local maxTargets = request.Spec.MaxTargets
	local maxReachCap = if request.Spec.Range ~= nil and request.Spec.Range > 0
		then request.Spec.Range + MELEE_RANGE_TOLERANCE_STUDS
		else nil

	task.spawn(function()
		if windupSeconds > 0 then
			task.wait(windupSeconds)
		end

		if swing.Cancelled or _activeMeleeByEntityId[entityId] ~= swing or isMeleeCancelledByState(source) then
			finishMeleeSwingOnce(swing, true)
			return
		end

		if request.OnActiveStart ~= nil then
			request.OnActiveStart()
		end

		-- Re-check state after OnActiveStart hooks.
		if swing.Cancelled or _activeMeleeByEntityId[entityId] ~= swing or isMeleeCancelledByState(source) then
			finishMeleeSwingOnce(swing, true)
			return
		end

		-- Refresh cached hitbox references in case weapon/rig model bound during windup.
		local liveHitboxes, boundModels = resolveHandHitboxes()
		swing.Hitboxes = liveHitboxes

		-- Graceful fallback if entity has no 3D weapon/rig model in Workspace yet.
		if #liveHitboxes == 0 then
			for _ = 1, totalPasses do
				local found = HitboxService:Query(source, request.Spec, request.Origin)
				for _, target in ipairs(found) do
					request.OnTargetHit(target, target.CFrame.Position)
				end
			end
			finishMeleeSwingOnce(swing, false)
			return
		end

		for _, hb in ipairs(liveHitboxes) do
			if hb.Active then
				hb:HitStop()
			end
		end

		local swingParams = buildRaycastParams(source, includeAllies, nil)
		local overlapParams = buildOverlapParams(source, includeAllies, nil)

		local hitEntityIds: { [string]: boolean } = {}
		local hitsCount = 0
		local swingActive = true

		local function stopAllSwingHitboxes(): ()
			for _, hb in ipairs(liveHitboxes) do
				if hb.Active then
					hb:HitStop()
				end
			end
		end

		local function tryRegisterHit(target: CombatTypes.Entity?, targetModel: Model?, hitPos: Vector3): ()
			if not swingActive or swing.Cancelled then
				return
			end
			if target == nil or target.Id == source.Id or not isLiving(target) then
				return
			end
			if not includeAllies and target.Team == source.Team then
				return
			end
			if hitEntityIds[target.Id] then
				return
			end
			if maxTargets ~= nil and hitsCount >= maxTargets then
				swingActive = false
				stopAllSwingHitboxes()
				return
			end
			if maxReachCap ~= nil then
				local distFromAttacker = (hitPos - source.CFrame.Position).Magnitude
				if distFromAttacker > maxReachCap then
					return
				end
			end

			hitEntityIds[target.Id] = true
			hitsCount += 1
			appendFilterExclude(swingParams, targetModel)

			for _ = 1, totalPasses do
				if not isLiving(target) then
					break
				end
				request.OnTargetHit(target, hitPos)
			end

			if maxTargets ~= nil and hitsCount >= maxTargets then
				swingActive = false
				stopAllSwingHitboxes()
			end
		end

		-- 3. Stationary point-blank overlap safety check at initial blade pose(s).
		for _, liveHitbox in ipairs(liveHitboxes) do
			if not swingActive then
				break
			end
			local segments = liveHitbox:GetAllSegments()
			for _, segment in pairs(segments) do
				if not swingActive then
					break
				end
				local segInst: unknown = segment.Instance
				if typeof(segInst) == "Instance" and (segInst :: Instance):IsA("Attachment") then
					local att = segInst :: Attachment
					local worldPos = att.WorldPosition
					local rawRadius = att:GetAttribute("CastRadius")
					local overlapRadius = if typeof(rawRadius) == "number" and rawRadius > 0
						then rawRadius
						else (request.Spec.Radius or 1.4)
					local overlapping = Workspace:GetPartBoundsInRadius(worldPos, overlapRadius, overlapParams)
					for _, part in ipairs(overlapping) do
						if not swingActive then
							break
						end
						local target, targetModel = resolveEntityFromInstance(part)
						if target ~= nil then
							tryRegisterHit(target, targetModel, part.Position)
						end
					end
				end
			end
		end

		if swingActive then
			for _, boundModel in ipairs(boundModels) do
				if not swingActive then
					break
				end
				local primary = boundModel.PrimaryPart
				if primary ~= nil then
					local boxSize = primary.Size + Vector3.new(1.5, 1.5, 1.5)
					local boxParts = Workspace:GetPartBoundsInBox(primary.CFrame, boxSize, overlapParams)
					for _, part in ipairs(boxParts) do
						if not swingActive then
							break
						end
						local target, targetModel = resolveEntityFromInstance(part)
						if target ~= nil then
							tryRegisterHit(target, targetModel, part.Position)
						end
					end
				end
			end
		end

		-- If MaxTargets already filled during stationary check, complete cleanly without opening sweep.
		if not swingActive then
			finishMeleeSwingOnce(swing, swing.Cancelled)
			return
		end

		-- 4. Start ShapecastHitbox sweep(s) with mandatory cleanCallbacks() inside OnStopped.
		local remainingToStop = #liveHitboxes
		for _, liveHitbox in ipairs(liveHitboxes) do
			liveHitbox
				:OnHit(function(raycastResult: RaycastResult, _segmentHit: VendorSegment)
					if not swingActive or swing.Cancelled then
						return
					end
					if isMeleeCancelledByState(source) then
						swing.Cancelled = true
						swingActive = false
						stopAllSwingHitboxes()
						return
					end
					local target, targetModel = resolveEntityFromInstance(raycastResult.Instance)
					if target ~= nil then
						tryRegisterHit(target, targetModel, raycastResult.Position)
					end
				end)
				:OnStopped(function(cleanCallbacks: unknown)
					-- MANDATORY per HITBOX_SPEC.md: always clear callbacks on stop to prevent stacking.
					if typeof(cleanCallbacks) == "function" then
						(cleanCallbacks :: () -> ())()
					end
					remainingToStop -= 1
					if remainingToStop <= 0 then
						swingActive = false
						finishMeleeSwingOnce(swing, swing.Cancelled)
					end
				end)
				:HitStart(activeSeconds, swingParams)
		end
	end)

	return true
end

-- HITBOX_SPEC.md Section 4: Y-ignored auto-pitch ranged projectile swept by ShapecastHitbox.
-- Supports PierceEnemies, PierceWalls, LifetimeSeconds, FadeStartSeconds, VisualStyle, and wide Blockcast Width.
function LiveHitboxAdapter.LaunchProjectile(
	_self: HitboxService.LiveAdapter,
	request: HitboxService.ProjectileLaunchRequest
): boolean
	local source = request.Source
	local entityId = source.Id
	local spec = request.Spec
	local windupSeconds = math.max(0, request.WindupSeconds or 0)

	local windupCompleted = false
	local windupRecord = registerPendingWindup(entityId, function()
		if not windupCompleted and request.OnComplete ~= nil then
			windupCompleted = true
			request.OnComplete(true)
		end
	end)

	task.spawn(function()
		if windupSeconds > 0 then
			task.wait(windupSeconds)
		end

		unregisterPendingWindup(entityId, windupRecord)
		if windupRecord.Cancelled or isMeleeCancelledByState(source) then
			if not windupCompleted and request.OnComplete ~= nil then
				windupCompleted = true
				request.OnComplete(true)
			end
			return
		end

		if request.OnLaunch ~= nil then
			request.OnLaunch()
		end

		local disableSoftAim = request.DisableSoftAim == true
		local spawnPos, launchDir, lockedTargetId = LiveHitboxAdapter:ResolveRangedLaunch(
			source,
			spec,
			request.Origin,
			nil,
			disableSoftAim,
			request.Direction
		)

		local pierceEnemies = if request.PierceEnemies ~= nil then request.PierceEnemies else (spec.PierceEnemies == true)
		local pierceWalls = if request.PierceWalls ~= nil then request.PierceWalls else (spec.PierceWalls == true)
		local explicitLifetime = if request.LifetimeSeconds ~= nil then request.LifetimeSeconds else spec.LifetimeSeconds
		local fadeStartSeconds = if request.FadeStartSeconds ~= nil then request.FadeStartSeconds else spec.FadeStartSeconds
		local visualStyle = if request.VisualStyle ~= nil then request.VisualStyle else spec.VisualStyle
		local width = if request.Width ~= nil then request.Width else spec.Width

		local range = math.max(1, spec.Range or 30.0)
		local speed = math.max(1, spec.ProjectileSpeed or 60.0)
		local radius = if disableSoftAim
			then math.max(spec.Radius or 1.5, 0.75)
			else math.max(spec.Radius or 1.5, MIN_PROJECTILE_SWEEP_RADIUS)
		local useLifetime = explicitLifetime ~= nil and explicitLifetime > 0
		local maxLifetime = if useLifetime then (explicitLifetime :: number) else (range / speed)
		local effectiveRange = if useLifetime then (speed * maxLifetime) else range
		local includeAllies = spec.IncludeAllies == true
		local maxTargets = spec.MaxTargets

		local useWideBlockcast = visualStyle == "AirSlash" or (width ~= nil and width > 0)
		local blockWidth = math.max(width or (radius * 2.4), radius * 2)
		local blockHeight = math.max(radius * 1.4, 2.2)
		local blockSize = Vector3.new(blockWidth, blockHeight, math.max(1.2, radius))

		_projectileSeq += 1
		local assetId = request.ProjectileId or "DefaultProjectile"
		local runtimeId = string.format("%s_%d", assetId, _projectileSeq)

		local carrierSpec: CombatTypes.HitboxSpec = {
			Shape = spec.Shape,
			Size = if useWideBlockcast then blockSize else spec.Size,
			Radius = radius,
			Range = effectiveRange,
			AngleDegrees = spec.AngleDegrees,
			ProjectileSpeed = speed,
			Offset = spec.Offset,
			MaxTargets = maxTargets,
			IncludeAllies = includeAllies,
			PierceEnemies = pierceEnemies,
			PierceWalls = pierceWalls,
			LifetimeSeconds = explicitLifetime,
			FadeStartSeconds = fadeStartSeconds,
			VisualStyle = visualStyle,
			Width = width,
		}
		local carrier = AssetRegistry:GetProjectileModel(assetId, carrierSpec)
		carrier.Name = runtimeId
		local primary = carrier.PrimaryPart
		if primary == nil then
			carrier:Destroy()
			if not windupCompleted and request.OnComplete ~= nil then
				windupCompleted = true
				request.OnComplete(true)
			end
			return
		end

		-- Configure carrier DmgPoints: wide Blockcast for AirSlash/Width, Spherecast minimum otherwise.
		for _, desc in ipairs(carrier:GetDescendants()) do
			if (desc:IsA("Attachment") or desc:IsA("Bone")) and (desc:HasTag("DmgPoint") or desc.Name == "DmgPoint") then
				if useWideBlockcast then
					desc:SetAttribute("CastType", "Blockcast")
					desc:SetAttribute("CastSize", blockSize)
				else
					desc:SetAttribute("CastType", "Spherecast")
					local existingRad = desc:GetAttribute("CastRadius")
					local enforcedRad = if typeof(existingRad) == "number"
						then math.max(existingRad, radius)
						else radius
					desc:SetAttribute("CastRadius", enforcedRad)
				end
			end
		end

		local startCFrame = CFrame.lookAt(spawnPos, spawnPos + launchDir)
		primary.CFrame = startCFrame
		carrier.Parent = getOrCreateProjectilesFolder()

		local hasLockedTarget = lockedTargetId ~= nil
		local projParams = buildProjectileRaycastParams(source, includeAllies, carrier, hasLockedTarget)
		local overlapParams = buildOverlapParams(source, includeAllies, carrier)

		local hitbox = ShapecastHitbox.new(carrier, projParams)
		hitbox:SetResolution(HITBOX_RESOLUTION)
		if useWideBlockcast then
			hitbox:SetCastData({
				CastType = "Blockcast",
				Radius = radius,
				Size = blockSize,
				CFrame = CFrame.identity,
			})
		else
			hitbox:SetCastData({
				CastType = "Spherecast",
				Radius = radius,
				Size = Vector3.new(radius * 2, radius * 2, radius * 2),
				CFrame = CFrame.identity,
			})
		end

		local hitEntityIds: { [string]: boolean } = {}
		local hitsCount = 0
		local impacted = false
		local stopped = false

		local activeProj: ActiveProjectile = {
			RuntimeId = runtimeId,
			Carrier = carrier,
			PrimaryPart = primary,
			Hitbox = hitbox,
			Direction = launchDir,
			Speed = speed,
			Range = effectiveRange,
			Traveled = 0,
			Elapsed = 0,
			MaxLifetime = maxLifetime,
			UseLifetime = useLifetime,
			CurrentPos = spawnPos,
			PendingExpire = false,
			Finished = false,
		}

		PresentationBus:Emit("ProjectileSpawned", {
			ProjectileId = runtimeId,
			AssetId = assetId,
			SourceId = source.Id,
			Origin = spawnPos,
			Direction = launchDir,
			Speed = speed,
			Range = effectiveRange,
			Radius = radius,
			MaxLifetime = maxLifetime,
			LifetimeSeconds = maxLifetime,
			FadeStartSeconds = fadeStartSeconds,
			VisualStyle = visualStyle,
			Width = if useWideBlockcast then blockWidth else width,
			PierceEnemies = pierceEnemies,
			PierceWalls = pierceWalls,
			AutoLockedTargetId = lockedTargetId,
			VfxKey = request.VfxKey,
			SfxKey = request.SfxKey,
		})

		local function handleEntityHit(target: CombatTypes.Entity, targetModel: Model?, hitPos: Vector3, normal: Vector3): ()
			if activeProj.Finished or stopped then
				return
			end
			if target.Id == source.Id or not isLiving(target) then
				return
			end
			if not includeAllies and target.Team == source.Team then
				return
			end
			if hitEntityIds[target.Id] then
				return
			end

			hitEntityIds[target.Id] = true
			hitsCount += 1
			appendFilterExclude(projParams, targetModel)

			request.OnTargetHit(target, hitPos)

			local shouldStopOnHit = (not pierceEnemies) and (maxTargets ~= nil and hitsCount >= maxTargets)
			if shouldStopOnHit then
				impacted = true
				activeProj.Finished = true
				PresentationBus:Emit("ProjectileImpact", {
					ProjectileId = runtimeId,
					SourceId = source.Id,
					Position = hitPos,
					Normal = normal,
					HitEntityId = target.Id,
					HitEnvironment = false,
					VfxKey = request.VfxKey,
					SfxKey = request.SfxKey,
				})
				if hitbox.Active then
					hitbox:HitStop()
				end
			else
				PresentationBus:Emit("ProjectilePierce", {
					ProjectileId = runtimeId,
					SourceId = source.Id,
					Position = hitPos,
					HitEntityId = target.Id,
					VfxKey = request.VfxKey,
					SfxKey = request.SfxKey,
				})
			end
		end

		local function cleanupProjectile(): ()
			if stopped then
				return
			end
			stopped = true
			activeProj.Finished = true

			for i = #_activeProjectiles, 1, -1 do
				if _activeProjectiles[i] == activeProj then
					table.remove(_activeProjectiles, i)
					break
				end
			end

			if not impacted then
				PresentationBus:Emit("ProjectileExpired", {
					ProjectileId = runtimeId,
					SourceId = source.Id,
					Position = activeProj.CurrentPos,
					VfxKey = request.VfxKey,
					SfxKey = request.SfxKey,
				})
			end

			-- Defer Destroy so ShapecastHitbox:HitStop() finishes its internal post-callback block cleanly.
			task.defer(function()
				pcall(function()
					hitbox:Destroy()
				end)
				if carrier.Parent ~= nil then
					carrier:Destroy()
				end
			end)

			if not windupCompleted and request.OnComplete ~= nil then
				windupCompleted = true
				request.OnComplete(false)
			end
		end

		-- Point-blank safety check right at spawnPos for targets touching the caster/weapon tip.
		local startParts: { BasePart } = if useWideBlockcast
			then Workspace:GetPartBoundsInBox(startCFrame, blockSize, overlapParams)
			else Workspace:GetPartBoundsInRadius(spawnPos, radius, overlapParams)
		for _, part in ipairs(startParts) do
			if activeProj.Finished then
				break
			end
			local target, targetModel = resolveEntityFromInstance(part)
			if target ~= nil then
				handleEntityHit(target, targetModel, part.Position, -launchDir)
			end
		end

		if activeProj.Finished then
			cleanupProjectile()
			return
		end

		table.insert(_activeProjectiles, activeProj)

		hitbox
			:OnHit(function(raycastResult: RaycastResult, _segmentHit: VendorSegment)
				if activeProj.Finished or stopped then
					return
				end
				local hitPart = raycastResult.Instance
				local target, targetModel = resolveEntityFromInstance(hitPart)

				if target ~= nil then
					handleEntityHit(target, targetModel, raycastResult.Position, raycastResult.Normal)
				elseif pierceWalls then
					-- Pierce cleanly through walls, trees, and props without detonating.
					appendFilterExclude(projParams, hitPart)
				elseif hitPart.CanCollide and not isNonBlockingFloorOrLedgeHit(hitPart, raycastResult.Normal, hasLockedTarget) then
					-- Solid wall / blocking obstacle hit despawns projectile cleanly.
					impacted = true
					activeProj.Finished = true
					PresentationBus:Emit("ProjectileImpact", {
						ProjectileId = runtimeId,
						SourceId = source.Id,
						Position = raycastResult.Position,
						Normal = raycastResult.Normal,
						HitEntityId = nil,
						HitEnvironment = true,
						VfxKey = request.VfxKey,
						SfxKey = request.SfxKey,
					})
					hitbox:HitStop()
				else
					-- Ignore non-collidable helpers and non-blocking floor/ledge grazes and keep flying.
					appendFilterExclude(projParams, hitPart)
				end
			end)
			:OnStopped(function(cleanCallbacks: unknown)
				-- MANDATORY per HITBOX_SPEC.md: clear callbacks before destroying projectile hitbox.
				if typeof(cleanCallbacks) == "function" then
					(cleanCallbacks :: () -> ())()
				end
				cleanupProjectile()
			end)
			:HitStart(maxLifetime + 0.15, projParams)
	end)

	return true
end

function LiveHitboxAdapter:Step(dt: number): ()
	if #_activeProjectiles == 0 or dt <= 0 then
		return
	end

	-- Snapshot array because HitStop -> OnStopped removes entries cleanly.
	local snapshot = table.clone(_activeProjectiles)
	for _, proj in ipairs(snapshot) do
		if proj.Finished then
			continue
		end

		if proj.PendingExpire then
			proj.Finished = true
			if proj.Hitbox.Active then
				proj.Hitbox:HitStop()
			end
			continue
		end

		proj.Elapsed += dt
		local stepDist: number
		if proj.UseLifetime then
			stepDist = proj.Speed * dt
		else
			local remaining = math.max(0, proj.Range - proj.Traveled)
			stepDist = math.min(proj.Speed * dt, remaining)
		end

		if stepDist > 0 then
			proj.CurrentPos += proj.Direction * stepDist
			proj.Traveled += stepDist
			if proj.PrimaryPart.Parent ~= nil then
				proj.PrimaryPart.CFrame = CFrame.lookAt(proj.CurrentPos, proj.CurrentPos + proj.Direction)
			end
		end

		-- Allow one final PostSimulation tick so ShapecastHitbox sweeps to the exact Range/Lifetime tip.
		if proj.UseLifetime then
			if proj.Elapsed >= proj.MaxLifetime - 1e-3 then
				proj.PendingExpire = true
			end
		elseif proj.Traveled >= proj.Range - 1e-3 then
			proj.PendingExpire = true
		end
	end
end

function LiveHitboxAdapter:Reset(): ()
	for entityId in pairs(_activeMeleeByEntityId) do
		LiveHitboxAdapter:CancelEntityHitboxes(entityId)
	end
	for entityId in pairs(_pendingWindupsByEntityId) do
		LiveHitboxAdapter:CancelEntityHitboxes(entityId)
	end
	for entityId in pairs(_cachedHitboxesByEntityId) do
		destroyCachedHitboxInMap(_cachedHitboxesByEntityId, entityId)
	end
	for entityId in pairs(_cachedHitboxesLeftByEntityId) do
		destroyCachedHitboxInMap(_cachedHitboxesLeftByEntityId, entityId)
	end

	local projSnapshot = table.clone(_activeProjectiles)
	for _, proj in ipairs(projSnapshot) do
		proj.Finished = true
		if proj.Hitbox.Active then
			proj.Hitbox:HitStop()
		end
		pcall(function()
			proj.Hitbox:Destroy()
		end)
		if proj.Carrier.Parent ~= nil then
			proj.Carrier:Destroy()
		end
	end

	table.clear(_activeProjectiles)
	table.clear(_entityModelsById)
	table.clear(_weaponModelsById)
	table.clear(_weaponModelsLeftById)
	table.clear(_extraIgnoredInstances)
end

return LiveHitboxAdapter
