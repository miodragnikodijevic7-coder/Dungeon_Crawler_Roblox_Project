--!strict

-- Read-only perception + clean action-verb context builder for live monster and Boss AI.
-- Normal archetype mobs NEVER read IsDashing / IsParrying (reserved strictly for optional Boss/Elite scripts).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local Services = require(ServerScriptService.Shared.Services)

local CombatController = require(script.Parent.Parent.Combat.CombatController)

export type AiContext = ContentTypes.AiContext

export type AiActionHooks = {
	MoveTo: (pos: Vector3, speedMult: number?) -> (),
	Strafe: (targetPos: Vector3, clockwise: boolean, speedMult: number?) -> (),
	Face: (pos: Vector3) -> (),
	TelegraphAttack: (attackDef: ContentTypes.MonsterAttackDef, aimDirOrPos: Vector3?) -> boolean,
	IsCooldownReady: (moveId: string) -> boolean,
	SetCooldown: (moveId: string, sec: number) -> (),
	GetAbilityContext: (() -> CombatTypes.AbilityContext?)?,
}

export type BuildParams = {
	Self: CombatTypes.Entity,
	Target: CombatTypes.Entity?,
	FlankSlot: Vector3?,
	PlayableBounds: ContentTypes.PlayableBounds?,
	NearbyAllies: { CombatTypes.Entity }?,
	NearbyAllyRadius: number?,
	Hooks: AiActionHooks,
	Now: number?,
}

local DEFAULT_NEARBY_ALLY_RADIUS = 18.0
local DEFAULT_FLANK_RADIUS = 6.5

local function flattenXZ(vec: Vector3, fallback: Vector3?): Vector3
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return fallback or Vector3.new(0, 0, -1)
end

local function isLiving(entity: CombatTypes.Entity): boolean
	return entity.CombatState ~= "Dead" and entity.HP > 0
end

local function readTargetKinematics(target: CombatTypes.Entity): (Vector3, Vector3, Vector3)
	local facingDir = flattenXZ(target.CFrame.LookVector, Vector3.new(1, 0, 0))
	local moveDir = Vector3.zero
	local velocity = Vector3.zero

	local player = target.Player
	local character = if player ~= nil then player.Character else nil
	if character ~= nil and character.Parent ~= nil then
		local hrp = character:FindFirstChild("HumanoidRootPart")
		if hrp ~= nil and hrp:IsA("BasePart") then
			velocity = hrp.AssemblyLinearVelocity
			facingDir = flattenXZ(hrp.CFrame.LookVector, facingDir)
		end
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if humanoid ~= nil and humanoid.MoveDirection.Magnitude > 1e-4 then
			moveDir = flattenXZ(humanoid.MoveDirection, Vector3.zero)
		elseif Vector3.new(velocity.X, 0, velocity.Z).Magnitude > 0.5 then
			moveDir = flattenXZ(velocity, Vector3.zero)
		end
	end

	return moveDir, velocity, facingDir
end

local AiContextModule = {}

function AiContextModule.ComputeWallProximity(pos: Vector3, bounds: ContentTypes.PlayableBounds?): number
	if bounds == nil then
		return math.huge
	end
	local dxMin = pos.X - bounds.MinX
	local dxMax = bounds.MaxX - pos.X
	local dzMin = pos.Z - bounds.MinZ
	local dzMax = bounds.MaxZ - pos.Z
	return math.min(dxMin, dxMax, dzMin, dzMax)
end

function AiContextModule.ClampToBounds(
	pos: Vector3,
	bounds: ContentTypes.PlayableBounds?
): Vector3
	if bounds == nil then
		return pos
	end
	return Vector3.new(
		math.clamp(pos.X, bounds.MinX, bounds.MaxX),
		pos.Y,
		math.clamp(pos.Z, bounds.MinZ, bounds.MaxZ)
	)
end

-- Computes evenly distributed 360° radial flank slots around targetPos so packs surround instead of stacking.
function AiContextModule.ComputeFlankSlots(
	targetPos: Vector3,
	allyIds: { string },
	radius: number?,
	bounds: ContentTypes.PlayableBounds?
): { [string]: Vector3 }
	local slots: { [string]: Vector3 } = {}
	local count = #allyIds
	if count == 0 then
		return slots
	end

	local sortedIds = table.clone(allyIds)
	table.sort(sortedIds)
	local slotRadius = math.max(2.0, radius or DEFAULT_FLANK_RADIUS)

	for i, allyId in ipairs(sortedIds) do
		local angle = ((i - 1) / count) * (math.pi * 2)
		local rawPos = Vector3.new(
			targetPos.X + math.cos(angle) * slotRadius,
			targetPos.Y,
			targetPos.Z + math.sin(angle) * slotRadius
		)
		slots[allyId] = AiContextModule.ClampToBounds(rawPos, bounds)
	end
	return slots
end

function AiContextModule.FindNearestLivingPlayer(selfEntity: CombatTypes.Entity): CombatTypes.Entity?
	local selfPos = selfEntity.CFrame.Position
	local best: CombatTypes.Entity? = nil
	local bestDistSq = math.huge

	for _, candidate in ipairs(EntityManager:GetLivingEntitiesByTeam("Players")) do
		local pos = candidate.CFrame.Position
		local dx = pos.X - selfPos.X
		local dz = pos.Z - selfPos.Z
		local distSq = dx * dx + dz * dz
		if distSq < bestDistSq - 1e-4 or (math.abs(distSq - bestDistSq) <= 1e-4 and (best == nil or candidate.Id < best.Id)) then
			bestDistSq = distSq
			best = candidate
		end
	end
	return best
end

function AiContextModule.FindNearbyAllies(
	selfEntity: CombatTypes.Entity,
	radius: number?
): { CombatTypes.Entity }
	local maxDist = math.max(0, radius or DEFAULT_NEARBY_ALLY_RADIUS)
	local maxDistSq = maxDist * maxDist
	local selfPos = selfEntity.CFrame.Position

	type AllyEntry = { Entity: CombatTypes.Entity, DistSq: number }
	local found: { AllyEntry } = {}
	for _, ally in ipairs(EntityManager:GetLivingEntitiesByTeam(selfEntity.Team)) do
		if ally.Id ~= selfEntity.Id then
			local pos = ally.CFrame.Position
			local dx = pos.X - selfPos.X
			local dz = pos.Z - selfPos.Z
			local distSq = dx * dx + dz * dz
			if distSq <= maxDistSq then
				table.insert(found, { Entity = ally, DistSq = distSq })
			end
		end
	end

	table.sort(found, function(a: AllyEntry, b: AllyEntry): boolean
		if math.abs(a.DistSq - b.DistSq) > 1e-4 then
			return a.DistSq < b.DistSq
		end
		return a.Entity.Id < b.Entity.Id
	end)

	local out: { CombatTypes.Entity } = {}
	for i, item in ipairs(found) do
		out[i] = item.Entity
	end
	return out
end

function AiContextModule.Build(params: BuildParams): AiContext
	local selfEntity = params.Self
	local selfPos = selfEntity.CFrame.Position
	local target = params.Target
	if target == nil then
		target = AiContextModule.FindNearestLivingPlayer(selfEntity)
	end

	local targetPos: Vector3? = nil
	local distance = math.huge
	local deltaY = 0
	local moveDir = Vector3.zero
	local velocity = Vector3.zero
	local facingDir = Vector3.new(1, 0, 0)
	local healthRatio = 0
	local isDead = true
	local isChargingM2 = false
	local isDashing = false
	local isParrying = false

	if target ~= nil then
		targetPos = target.CFrame.Position
		local dx = targetPos.X - selfPos.X
		local dz = targetPos.Z - selfPos.Z
		distance = math.sqrt(dx * dx + dz * dz)
		deltaY = targetPos.Y - selfPos.Y
		moveDir, velocity, facingDir = readTargetKinematics(target)
		healthRatio = math.clamp(target.HP / math.max(1, target.MaxHP), 0, 1)
		isDead = not isLiving(target)
		isChargingM2 = CombatController:IsChargingM2(target, params.Now)
		isDashing = target.CombatState == "Dashing"
		isParrying = target.CombatState == "Parrying"
	end

	local nearbyAllies = params.NearbyAllies or AiContextModule.FindNearbyAllies(selfEntity, params.NearbyAllyRadius)
	local wallProximity = AiContextModule.ComputeWallProximity(selfPos, params.PlayableBounds)
	local hooks = params.Hooks
	local cachedAbilityCtx: CombatTypes.AbilityContext? = nil

	local ctx: AiContext = {
		Self = selfEntity,
		Position = selfPos,
		Target = target,
		TargetPosition = targetPos,
		Distance = distance,
		DeltaY = deltaY,
		MoveDirection = moveDir,
		Velocity = velocity,
		FacingDir = facingDir,
		HealthRatio = healthRatio,
		IsDead = isDead,
		IsChargingM2 = isChargingM2,
		IsDashing = isDashing,
		IsParrying = isParrying,
		FlankSlot = params.FlankSlot,
		PlayableBounds = params.PlayableBounds,
		WallProximity = wallProximity,
		NearbyAllies = nearbyAllies,

		MoveTo = function(_self: AiContext, pos: Vector3, speedMult: number?): ()
			hooks.MoveTo(pos, speedMult)
		end,

		Strafe = function(_self: AiContext, centerPos: Vector3, clockwise: boolean, speedMult: number?): ()
			hooks.Strafe(centerPos, clockwise, speedMult)
		end,

		Face = function(_self: AiContext, pos: Vector3): ()
			hooks.Face(pos)
		end,

		TelegraphAttack = function(
			_self: AiContext,
			attackDef: ContentTypes.MonsterAttackDef,
			aimDirOrPos: Vector3?
		): boolean
			return hooks.TelegraphAttack(attackDef, aimDirOrPos)
		end,

		IsCooldownReady = function(_self: AiContext, moveId: string): boolean
			return hooks.IsCooldownReady(moveId)
		end,

		SetCooldown = function(_self: AiContext, moveId: string, sec: number): ()
			hooks.SetCooldown(moveId, sec)
		end,

		GetAbilityContext = function(_self: AiContext): CombatTypes.AbilityContext?
			if cachedAbilityCtx ~= nil then
				return cachedAbilityCtx
			end
			if hooks.GetAbilityContext ~= nil then
				cachedAbilityCtx = hooks.GetAbilityContext()
				return cachedAbilityCtx
			end
			local api = Services.CombatAPI
			if api ~= nil and api.CreateContext ~= nil then
				cachedAbilityCtx = api:CreateContext(selfEntity, {
					SourceId = selfEntity.ContentId or selfEntity.Id,
					ActionKind = "MonsterAbility",
				})
			end
			return cachedAbilityCtx
		end,
	}

	return ctx
end

return AiContextModule
