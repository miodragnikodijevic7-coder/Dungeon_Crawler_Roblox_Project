--!strict

-- Headless spatial hitbox query service against EntityManager entities.
-- Supports Sphere, Box, Cone, Capsule, and Projectile shapes with deterministic distance ordering.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local EntityManager = require(ServerScriptService.Shared.EntityManager)

local EPSILON = 1e-5
local DISTANCE_TIE_EPSILON = 1e-6

type CandidateHit = {
	Entity: CombatTypes.Entity,
	Distance: number,
}

export type MeleeWindowRequest = {
	Source: CombatTypes.Entity,
	Spec: CombatTypes.HitboxSpec,
	Origin: CFrame?,
	WindupSeconds: number,
	ActiveSeconds: number,
	RecoverySeconds: number,
	ActionKind: string,
	WeaponId: string?,
	ActiveHand: CombatTypes.ActiveHand?,
	Presentation: CombatTypes.PresentationKeys?,
	TotalPasses: number?,
	OnActiveStart: (() -> ())?,
	OnTargetHit: (target: CombatTypes.Entity, hitPosition: Vector3) -> (),
	OnComplete: ((cancelled: boolean) -> ())?,
}

export type ProjectileLaunchRequest = CombatTypes.ProjectileLaunchRequest

export type LiveAdapter = {
	ExecuteMeleeWindow: (self: LiveAdapter, request: MeleeWindowRequest) -> boolean,
	LaunchProjectile: (self: LiveAdapter, request: ProjectileLaunchRequest) -> boolean,
	CancelEntityHitboxes: (self: LiveAdapter, entityId: string) -> (),
}

local _liveAdapter: LiveAdapter? = nil

local function isLiving(entity: CombatTypes.Entity): boolean
	return entity.CombatState ~= "Dead" and entity.HP > 0
end

local function isPointInSphere(queryCFrame: CFrame, spec: CombatTypes.HitboxSpec, worldPos: Vector3): boolean
	local radius = spec.Radius
		or spec.Range
		or (if spec.Size ~= nil then spec.Size.Magnitude * 0.5 else 5.0)
	local dist = (worldPos - queryCFrame.Position).Magnitude
	return dist <= math.max(0, radius) + EPSILON
end

local function isPointInBox(queryCFrame: CFrame, spec: CombatTypes.HitboxSpec, worldPos: Vector3): boolean
	local fallbackDiameter = if spec.Radius ~= nil then spec.Radius * 2 else 6.0
	local size = spec.Size or Vector3.new(fallbackDiameter, fallbackDiameter, spec.Range or fallbackDiameter)
	local localPos = queryCFrame:PointToObjectSpace(worldPos)
	local hx = math.max(0, size.X) * 0.5
	local hy = math.max(0, size.Y) * 0.5
	local hz = math.max(0, size.Z) * 0.5

	return math.abs(localPos.X) <= hx + EPSILON
		and math.abs(localPos.Y) <= hy + EPSILON
		and math.abs(localPos.Z) <= hz + EPSILON
end

local function isPointInCone(queryCFrame: CFrame, spec: CombatTypes.HitboxSpec, worldPos: Vector3): boolean
	local range = math.max(0, spec.Range or spec.Radius or 8.0)
	local angleDegrees = math.clamp(spec.AngleDegrees or 90.0, 0, 360)
	local delta = worldPos - queryCFrame.Position
	local dist = delta.Magnitude

	if dist > range + EPSILON then
		return false
	end
	if dist <= EPSILON then
		return true
	end

	local cosHalfAngle = math.cos(math.rad(angleDegrees * 0.5))
	local dot = queryCFrame.LookVector:Dot(delta.Unit)
	return dot >= cosHalfAngle - EPSILON
end

local function isPointInForwardCapsule(
	queryCFrame: CFrame,
	range: number,
	radius: number,
	worldPos: Vector3
): boolean
	local safeRange = math.max(0, range)
	local safeRadius = math.max(0, radius)
	local localPos = queryCFrame:PointToObjectSpace(worldPos)

	-- In Roblox CFrame space, LookVector points along -Z.
	local forward = -localPos.Z
	local clampedForward = math.clamp(forward, 0, safeRange)
	local dx = localPos.X
	local dy = localPos.Y
	local dz = localPos.Z + clampedForward
	local distSq = dx * dx + dy * dy + dz * dz

	local limit = safeRadius + EPSILON
	return distSq <= limit * limit
end

local function isPointInCapsule(queryCFrame: CFrame, spec: CombatTypes.HitboxSpec, worldPos: Vector3): boolean
	local range = spec.Range or (if spec.Size ~= nil then spec.Size.Z else 8.0)
	local radius = spec.Radius or (if spec.Size ~= nil then math.max(spec.Size.X, spec.Size.Y) * 0.5 else 2.0)
	return isPointInForwardCapsule(queryCFrame, range, radius, worldPos)
end

local function isPointInProjectile(queryCFrame: CFrame, spec: CombatTypes.HitboxSpec, worldPos: Vector3): boolean
	local range = spec.Range or 30.0
	local radius = spec.Radius or 1.5
	if (spec.Width ~= nil and spec.Width > 0) or spec.VisualStyle == "AirSlash" then
		local safeRange = math.max(0, range)
		local halfWidth = math.max(radius, (spec.Width or (radius * 2.4)) * 0.5)
		local halfHeight = math.max(radius, 1.5)
		local localPos = queryCFrame:PointToObjectSpace(worldPos)
		local forward = -localPos.Z
		return forward >= -EPSILON
			and forward <= safeRange + EPSILON
			and math.abs(localPos.X) <= halfWidth + EPSILON
			and math.abs(localPos.Y) <= halfHeight + EPSILON
	end
	return isPointInForwardCapsule(queryCFrame, range, radius, worldPos)
end

local HitboxService = {}

function HitboxService:IsPointInside(
	queryCFrame: CFrame,
	spec: CombatTypes.HitboxSpec,
	worldPos: Vector3
): boolean
	local shape = spec.Shape
	if shape == "Sphere" then
		return isPointInSphere(queryCFrame, spec, worldPos)
	elseif shape == "Box" then
		return isPointInBox(queryCFrame, spec, worldPos)
	elseif shape == "Cone" then
		return isPointInCone(queryCFrame, spec, worldPos)
	elseif shape == "Capsule" then
		return isPointInCapsule(queryCFrame, spec, worldPos)
	elseif shape == "Projectile" then
		return isPointInProjectile(queryCFrame, spec, worldPos)
	end
	return false
end

function HitboxService:Query(
	source: CombatTypes.Entity,
	spec: CombatTypes.HitboxSpec,
	origin: CFrame?
): { CombatTypes.Entity }
	if spec.PierceEnemies ~= true and spec.MaxTargets ~= nil and spec.MaxTargets <= 0 then
		return {}
	end

	local baseCFrame = if origin ~= nil then origin else source.CFrame
	local queryCFrame = if spec.Offset ~= nil then baseCFrame * spec.Offset else baseCFrame
	local includeAllies = spec.IncludeAllies == true

	local candidates: { CandidateHit } = {}
	local allEntities = EntityManager:GetAllEntities()

	for _, candidate in ipairs(allEntities) do
		if candidate.Id ~= source.Id and isLiving(candidate) then
			if includeAllies or candidate.Team ~= source.Team then
				local targetPos = candidate.CFrame.Position
				if HitboxService:IsPointInside(queryCFrame, spec, targetPos) then
					table.insert(candidates, {
						Entity = candidate,
						Distance = (targetPos - baseCFrame.Position).Magnitude,
					})
				end
			end
		end
	end

	table.sort(candidates, function(a: CandidateHit, b: CandidateHit): boolean
		if math.abs(a.Distance - b.Distance) > DISTANCE_TIE_EPSILON then
			return a.Distance < b.Distance
		end
		return a.Entity.Id < b.Entity.Id
	end)

	local limit = if spec.PierceEnemies == true
		then #candidates
		elseif spec.MaxTargets ~= nil then math.min(spec.MaxTargets, #candidates)
		else #candidates
	local results: { CombatTypes.Entity } = {}
	for index = 1, limit do
		results[index] = candidates[index].Entity
	end

	return results
end

function HitboxService:SetLiveAdapter(adapter: LiveAdapter?): ()
	_liveAdapter = adapter
end

function HitboxService:GetLiveAdapter(): LiveAdapter?
	return _liveAdapter
end

function HitboxService:HasLiveAdapter(): boolean
	return _liveAdapter ~= nil
end

function HitboxService:ExecuteMeleeWindow(request: MeleeWindowRequest): boolean
	if _liveAdapter ~= nil then
		return _liveAdapter:ExecuteMeleeWindow(request)
	end

	-- Headless / Edit Mode synchronous fallback (100% pure-math).
	if request.OnActiveStart ~= nil then
		request.OnActiveStart()
	end
	local totalPasses = math.max(1, math.floor(request.TotalPasses or 1))
	for _ = 1, totalPasses do
		local found = HitboxService:Query(request.Source, request.Spec, request.Origin)
		for _, target in ipairs(found) do
			request.OnTargetHit(target, target.CFrame.Position)
		end
	end
	if request.OnComplete ~= nil then
		request.OnComplete(false)
	end
	return false
end

function HitboxService:LaunchProjectile(request: ProjectileLaunchRequest): boolean
	if _liveAdapter ~= nil then
		return _liveAdapter:LaunchProjectile(request)
	end

	-- No live adapter registered: caller falls through to synchronous pure-math Query.
	return false
end

function HitboxService:CancelEntityHitboxes(entityId: string): ()
	if _liveAdapter ~= nil then
		_liveAdapter:CancelEntityHitboxes(entityId)
	end
end

return HitboxService
