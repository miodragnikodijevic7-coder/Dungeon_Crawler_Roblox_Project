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
	Hitbox: VendorHitbox?,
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
	CurrentPos: Vector3,
	PendingExpire: boolean,
	Finished: boolean,
}

local PROJECTILES_FOLDER_NAME = "CombatProjectiles"
local VFX_FOLDER_NAME = "CombatVfx"
local HITBOX_RESOLUTION = 240
local DEFAULT_TARGET_HIT_RADIUS = 1.5
local MELEE_RANGE_TOLERANCE_STUDS = 5.0

-- Tunable 2.5D character-facing ranged forgiveness constants.
local MIN_CORRIDOR_HALF_WIDTH = 6.0 -- 2.5D Z-depth / lateral forgiveness (studs)
local MIN_PROJECTILE_SWEEP_RADIUS = 2.25 -- minimum Spherecast radius for ranged projectiles (studs)

local _entityModelsById: { [string]: Model } = {}
local _weaponModelsById: { [string]: Model } = {}
local _cachedHitboxesByEntityId: { [string]: CachedHitboxEntry } = {}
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

local function destroyCachedHitbox(entityId: string): ()
	local entry = _cachedHitboxesByEntityId[entityId]
	if entry == nil then
		return
	end
	_cachedHitboxesByEntityId[entityId] = nil
	if entry.Hitbox.Active then
		entry.Hitbox:HitStop()
	end
	pcall(function()
		entry.Hitbox:Destroy()
	end)
end

local function ensureCachedHitboxForModel(entityId: string, model: Model, isWeapon: boolean): VendorHitbox
	local existing = _cachedHitboxesByEntityId[entityId]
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

	destroyCachedHitbox(entityId)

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

	_cachedHitboxesByEntityId[entityId] = {
		Model = model,
		Hitbox = hitbox,
	}
	return hitbox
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
			return primary.Position, radius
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

-- Originate ranged scans and projectile casts directly from HumanoidRootPart.Position
-- along the flattened XZ HumanoidRootPart.CFrame.LookVector (falling back to origin / source.CFrame).
local function getRangedOriginAndFacing(source: CombatTypes.Entity, origin: CFrame?): (Vector3, Vector3)
	local entityModel = _entityModelsById[source.Id]
	if entityModel == nil and source.Player ~= nil then
		entityModel = source.Player.Character
	end

	if entityModel ~= nil and entityModel.Parent ~= nil then
		local hrp = entityModel:FindFirstChild("HumanoidRootPart")
		if hrp ~= nil and hrp:IsA("BasePart") then
			return hrp.Position, flattenXZ(hrp.CFrame.LookVector)
		end
		if entityModel.PrimaryPart ~= nil then
			return entityModel.PrimaryPart.Position, flattenXZ(entityModel.PrimaryPart.CFrame.LookVector)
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
	return source.CombatState == "Dead" or source.HP <= 0 or source.CombatState == "Staggered"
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

function LiveHitboxAdapter:BindWeaponModel(entityId: string, weaponModel: Model?): ()
	LiveHitboxAdapter:CancelEntityHitboxes(entityId)

	if weaponModel == nil then
		_weaponModelsById[entityId] = nil
		destroyCachedHitbox(entityId)
		return
	end

	_weaponModelsById[entityId] = weaponModel
	ensureCachedHitboxForModel(entityId, weaponModel, true)
end

function LiveHitboxAdapter:UnbindEntity(entityId: string): ()
	LiveHitboxAdapter:CancelEntityHitboxes(entityId)
	destroyCachedHitbox(entityId)
	_entityModelsById[entityId] = nil
	_weaponModelsById[entityId] = nil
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

	-- Cancel any active melee swing immediately via hitbox:HitStop().
	local activeSwing = _activeMeleeByEntityId[entityId]
	if activeSwing ~= nil then
		activeSwing.Cancelled = true
		local hitbox = activeSwing.Hitbox
		if hitbox ~= nil and hitbox.Active then
			hitbox:HitStop()
		end
		finishMeleeSwingOnce(activeSwing, true)
	end
end

-- HITBOX_SPEC.md Section 4.1:
-- 2.5D character-facing XZ corridor (originating from HumanoidRootPart, Y-ignored, 6-stud lateral forgiveness)
-- -> exact 3D elevation-locked launchDir with ZERO velocity prediction (never mouse position).
function LiveHitboxAdapter:ResolveRangedLaunch(
	source: CombatTypes.Entity,
	spec: CombatTypes.HitboxSpec,
	origin: CFrame?,
	_targetPosition: Vector3?
): (Vector3, Vector3, string?)
	-- 1. Extract HumanoidRootPart origin & flattened XZ character facing vector (never mouse aim).
	local spawnPos, aimXZ = getRangedOriginAndFacing(source, origin)
	local range = math.max(1, spec.Range or 30.0)

	-- 2. Vertical-column horizontal corridor scan (ignores Y completely, zero velocity prediction).
	local baseCorridorHalfWidth = math.max(spec.Radius or 2.5, MIN_CORRIDOR_HALF_WIDTH)
	local hasConeAngle = spec.AngleDegrees ~= nil and spec.AngleDegrees > 0
	local tanHalfCone = if hasConeAngle
		then math.tan(math.rad(math.clamp(spec.AngleDegrees :: number, 1, 170) * 0.5))
		else 0
	local includeAllies = spec.IncludeAllies == true

	local bestTargetPos: Vector3? = nil
	local bestTargetId: string? = nil
	local bestForward = math.huge
	local bestLateral = math.huge

	for _, candidate in ipairs(EntityManager:GetAllEntities()) do
		if candidate.Id ~= source.Id and isLiving(candidate) then
			if includeAllies or candidate.Team ~= source.Team then
				local targetPos, targetHitRadius = getTargetCenterAndHitRadius(candidate)
				local toTargetXZ = Vector3.new(targetPos.X - spawnPos.X, 0, targetPos.Z - spawnPos.Z)
				local forwardDist = toTargetXZ:Dot(aimXZ)

				if forwardDist > 0 and forwardDist <= range then
					local lateralDist = (toTargetXZ - aimXZ * forwardDist).Magnitude
					local corridorHalfWidth = if hasConeAngle
						then math.max(baseCorridorHalfWidth, forwardDist * tanHalfCone)
						else baseCorridorHalfWidth

					if lateralDist <= corridorHalfWidth + targetHitRadius then
						local isBetter = false
						if forwardDist < bestForward - 1e-4 then
							isBetter = true
						elseif math.abs(forwardDist - bestForward) <= 1e-4 then
							if lateralDist < bestLateral - 1e-4 then
								isBetter = true
							elseif math.abs(lateralDist - bestLateral) <= 1e-4 and (bestTargetId == nil or candidate.Id < bestTargetId) then
								isBetter = true
							end
						end

						if isBetter then
							bestForward = forwardDist
							bestLateral = lateralDist
							bestTargetPos = targetPos
							bestTargetId = candidate.Id
						end
					end
				end
			end
		end
	end

	-- 3. Lock straight 3D launchDir to target's instantaneous center (or flat aimXZ if corridor is empty).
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

-- HITBOX_SPEC.md Section 3: Melee sweep using cached ShapecastHitbox.
function LiveHitboxAdapter.ExecuteMeleeWindow(
	_self: HitboxService.LiveAdapter,
	request: HitboxService.MeleeWindowRequest
): boolean
	local source = request.Source
	local entityId = source.Id

	-- Cancel any stale swing on this entity before starting a new one.
	LiveHitboxAdapter:CancelEntityHitboxes(entityId)

	_swingSeq += 1
	local swingToken = _swingSeq
	local cachedEntry = _cachedHitboxesByEntityId[entityId]
	local weaponModel = _weaponModelsById[entityId]
	local entityModel = _entityModelsById[entityId]
	local cachedHitbox: VendorHitbox? = if cachedEntry ~= nil then cachedEntry.Hitbox else nil

	if cachedHitbox == nil then
		if weaponModel ~= nil and weaponModel.Parent ~= nil then
			cachedHitbox = ensureCachedHitboxForModel(entityId, weaponModel, true)
		elseif entityModel ~= nil and entityModel.Parent ~= nil then
			cachedHitbox = ensureCachedHitboxForModel(entityId, entityModel, false)
		end
	end

	local swing: ActiveMeleeSwing = {
		EntityId = entityId,
		Token = swingToken,
		Cancelled = false,
		Completed = false,
		Hitbox = cachedHitbox,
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

		-- Refresh cached hitbox reference in case model bound during windup.
		local hitbox = swing.Hitbox
		if hitbox == nil then
			local latest = _cachedHitboxesByEntityId[entityId]
			if latest ~= nil then
				hitbox = latest.Hitbox
				swing.Hitbox = hitbox
			end
		end

		-- Graceful fallback if entity has no 3D weapon/rig model in Workspace yet.
		if hitbox == nil then
			for _ = 1, totalPasses do
				local found = HitboxService:Query(source, request.Spec, request.Origin)
				for _, target in ipairs(found) do
					request.OnTargetHit(target, target.CFrame.Position)
				end
			end
			finishMeleeSwingOnce(swing, false)
			return
		end

		local liveHitbox = hitbox :: VendorHitbox
		if liveHitbox.Active then
			liveHitbox:HitStop()
		end

		local swingParams = buildRaycastParams(source, includeAllies, nil)
		local overlapParams = buildOverlapParams(source, includeAllies, nil)

		local hitEntityIds: { [string]: boolean } = {}
		local hitsCount = 0
		local swingActive = true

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
				if liveHitbox.Active then
					liveHitbox:HitStop()
				end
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
				if liveHitbox.Active then
					liveHitbox:HitStop()
				end
			end
		end

		-- 3. Stationary point-blank overlap safety check at initial blade pose.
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

		if swingActive then
			local boundModel = _weaponModelsById[entityId] or _entityModelsById[entityId]
			if boundModel ~= nil and boundModel.PrimaryPart ~= nil then
				local primary = boundModel.PrimaryPart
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

		-- If MaxTargets already filled during stationary check, complete cleanly without opening sweep.
		if not swingActive then
			finishMeleeSwingOnce(swing, swing.Cancelled)
			return
		end

		-- 4. Start ShapecastHitbox sweep with mandatory cleanCallbacks() inside OnStopped.
		liveHitbox
			:OnHit(function(raycastResult: RaycastResult, _segmentHit: VendorSegment)
				if not swingActive or swing.Cancelled then
					return
				end
				if isMeleeCancelledByState(source) then
					swing.Cancelled = true
					swingActive = false
					liveHitbox:HitStop()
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
				swingActive = false
				finishMeleeSwingOnce(swing, swing.Cancelled)
			end)
			:HitStart(activeSeconds, swingParams)
	end)

	return true
end

-- HITBOX_SPEC.md Section 4: Y-ignored auto-pitch ranged projectile swept by ShapecastHitbox.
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

		local spawnPos, launchDir, lockedTargetId =
			LiveHitboxAdapter:ResolveRangedLaunch(source, spec, request.Origin, nil)

		local range = math.max(1, spec.Range or 30.0)
		local speed = math.max(1, spec.ProjectileSpeed or 60.0)
		local radius = math.max(spec.Radius or 1.5, MIN_PROJECTILE_SWEEP_RADIUS)
		local maxLifetime = range / speed
		local includeAllies = spec.IncludeAllies == true
		local maxTargets = spec.MaxTargets

		_projectileSeq += 1
		local assetId = request.ProjectileId or "DefaultProjectile"
		local runtimeId = string.format("%s_%d", assetId, _projectileSeq)

		local carrierSpec: CombatTypes.HitboxSpec = {
			Shape = spec.Shape,
			Size = spec.Size,
			Radius = radius,
			Range = range,
			AngleDegrees = spec.AngleDegrees,
			ProjectileSpeed = speed,
			Offset = spec.Offset,
			MaxTargets = maxTargets,
			IncludeAllies = includeAllies,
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

		-- Enforce minimum Spherecast sweep radius on all carrier DmgPoints (including custom models).
		for _, desc in ipairs(carrier:GetDescendants()) do
			if (desc:IsA("Attachment") or desc:IsA("Bone")) and (desc:HasTag("DmgPoint") or desc.Name == "DmgPoint") then
				desc:SetAttribute("CastType", "Spherecast")
				local existingRad = desc:GetAttribute("CastRadius")
				local enforcedRad = if typeof(existingRad) == "number"
					then math.max(existingRad, radius)
					else radius
				desc:SetAttribute("CastRadius", enforcedRad)
			end
		end

		local startCFrame = CFrame.lookAt(spawnPos, spawnPos + launchDir)
		primary.CFrame = startCFrame
		carrier.Parent = getOrCreateProjectilesFolder()

		local projParams = buildRaycastParams(source, includeAllies, carrier)
		local overlapParams = buildOverlapParams(source, includeAllies, carrier)

		local hitbox = ShapecastHitbox.new(carrier, projParams)
		hitbox:SetResolution(HITBOX_RESOLUTION)
		hitbox:SetCastData({
			CastType = "Spherecast",
			Radius = radius,
			Size = Vector3.new(radius * 2, radius * 2, radius * 2),
			CFrame = CFrame.identity,
		})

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
			Range = range,
			Traveled = 0,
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
			Range = range,
			Radius = radius,
			MaxLifetime = maxLifetime,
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

			if maxTargets ~= nil and hitsCount >= maxTargets then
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

		-- Point-blank safety check right at spawnPos for targets touching the caster/staff tip.
		local startParts = Workspace:GetPartBoundsInRadius(spawnPos, radius, overlapParams)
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
				elseif hitPart.CanCollide then
					-- Environment / solid wall hit despawns projectile cleanly.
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
					-- Ignore non-collidable non-entity helper parts (markers, triggers) and keep flying.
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

		local remaining = math.max(0, proj.Range - proj.Traveled)
		local stepDist = math.min(proj.Speed * dt, remaining)
		if stepDist > 0 then
			proj.CurrentPos += proj.Direction * stepDist
			proj.Traveled += stepDist
			if proj.PrimaryPart.Parent ~= nil then
				proj.PrimaryPart.CFrame = CFrame.lookAt(proj.CurrentPos, proj.CurrentPos + proj.Direction)
			end
		end

		-- Allow one final PostSimulation tick so ShapecastHitbox sweeps to the exact Range tip.
		if proj.Traveled >= proj.Range - 1e-3 then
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
		destroyCachedHitbox(entityId)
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
	table.clear(_extraIgnoredInstances)
end

return LiveHitboxAdapter
