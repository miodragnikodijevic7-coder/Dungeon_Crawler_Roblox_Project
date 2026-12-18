--!strict

-- Unified AbilityContext facade wrapping CombatAPI, StatusEffectService, CombatScheduler,
-- MotionService, EntityManager, HitboxService, and PresentationBus.
-- Provides high-level ergonomic helpers for Scrolls, Weapons, Runes, and Monster abilities
-- in both Live 3D and Headless test modes without colliding with CombatTypes.ActionContext.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

local CombatScheduler = require(script.Parent.CombatScheduler)
local HitboxService = require(script.Parent.HitboxService)
local MotionService = require(script.Parent.MotionService)
local StatusEffectService = require(script.Parent.StatusEffectService)

local EPSILON = 1e-5
local DEFAULT_CORRIDOR_HALF_WIDTH = 6.0
local DEFAULT_SOFT_CONE_DEGREES = 56.0 -- 28° half-angle matching LiveHitboxAdapter
local DEFAULT_TARGET_HIT_RADIUS = 1.5

type EntityCandidate = {
	Entity: CombatTypes.Entity,
	Distance: number,
	HpRatio: number,
}

local function isLiving(entity: CombatTypes.Entity): boolean
	return entity.CombatState ~= "Dead" and entity.HP > 0
end

local function flattenXZ(vec: Vector3): Vector3
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return Vector3.new(0, 0, -1)
end

local function matchesTags(
	entity: CombatTypes.Entity,
	requiredTags: { string }?,
	excludedTags: { string }?
): boolean
	if requiredTags ~= nil then
		for _, tag in ipairs(requiredTags) do
			if entity.Tags[tag] ~= true then
				return false
			end
		end
	end
	if excludedTags ~= nil then
		for _, tag in ipairs(excludedTags) do
			if entity.Tags[tag] == true then
				return false
			end
		end
	end
	return true
end

local function cloneTags(sourceTags: { [string]: boolean }?): { [string]: boolean }
	local out: { [string]: boolean } = {}
	if sourceTags ~= nil then
		for k, v in pairs(sourceTags) do
			out[k] = v
		end
	end
	return out
end

local AbilityContext = {}

function AbilityContext.new(
	source: CombatTypes.Entity,
	api: CombatTypes.CombatAPI,
	meta: CombatTypes.AbilityContextMeta?
): CombatTypes.AbilityContext
	local encounterId = if meta ~= nil then meta.EncounterId else nil
	local scope = CombatScheduler:CreateScope(source.Id, encounterId)
	local basePresentation = if meta ~= nil then meta.Presentation else nil
	local baseTags = cloneTags(if meta ~= nil then meta.Tags else nil)

	local ctx: CombatTypes.AbilityContext
	ctx = {
		Source = source,
		API = api,
		SourceId = if meta ~= nil then meta.SourceId else nil,
		ActionKind = if meta ~= nil then meta.ActionKind else nil,
		Element = if meta ~= nil then meta.Element else nil,
		PowerMult = if meta ~= nil and meta.PowerMult ~= nil then meta.PowerMult else 1.0,
		TargetPosition = if meta ~= nil then meta.TargetPosition else nil,
		EncounterId = encounterId,

		GetEntities = function(
			_self: CombatTypes.AbilityContext,
			filter: CombatTypes.EntityQueryFilter?
		): { CombatTypes.Entity }
			local f = filter or ({} :: CombatTypes.EntityQueryFilter)
			local teamMode = f.Team or "Enemies"
			local includeSelf = f.IncludeSelf == true
			local includeDead = f.IncludeDead == true

			local sourceCF = MotionService:GetCFrame(source)
			local origin = if f.Origin ~= nil
				then f.Origin
				elseif f.ConeOrigin ~= nil then f.ConeOrigin.Position
				else sourceCF.Position

			local coneCosHalf: number? = nil
			local coneDir: Vector3 = sourceCF.LookVector
			if f.ConeAngleDeg ~= nil then
				coneCosHalf = math.cos(math.rad(math.clamp(f.ConeAngleDeg, 0, 360) * 0.5))
				if f.Direction ~= nil and f.Direction.Magnitude > 1e-4 then
					coneDir = f.Direction.Unit
				elseif f.ConeOrigin ~= nil then
					coneDir = f.ConeOrigin.LookVector
				elseif sourceCF.LookVector.Magnitude > 1e-4 then
					coneDir = sourceCF.LookVector.Unit
				else
					coneDir = Vector3.new(0, 0, -1)
				end
			end

			local candidates: { EntityCandidate } = {}
			for _, candidate in ipairs(EntityManager:GetAllEntities()) do
				if (not includeSelf and candidate.Id == source.Id) or (not includeDead and not isLiving(candidate)) then
					continue
				end

				if teamMode == "Enemies" and candidate.Team == source.Team then
					continue
				elseif teamMode == "Allies" and candidate.Team ~= source.Team then
					continue
				end

				if not matchesTags(candidate, f.RequiredTags, f.ExcludedTags) then
					continue
				end

				local pos = MotionService:GetCFrame(candidate).Position
				local delta = pos - origin
				local dist = delta.Magnitude

				if f.Radius ~= nil and dist > math.max(0, f.Radius) + EPSILON then
					continue
				end

				if coneCosHalf ~= nil and dist > EPSILON then
					if coneDir:Dot(delta.Unit) < coneCosHalf - EPSILON then
						continue
					end
				end

				table.insert(candidates, {
					Entity = candidate,
					Distance = dist,
					HpRatio = candidate.HP / math.max(1, candidate.MaxHP),
				})
			end

			local sortBy = f.SortBy or "Closest"
			table.sort(candidates, function(a: EntityCandidate, b: EntityCandidate): boolean
				if sortBy == "Furthest" then
					if math.abs(a.Distance - b.Distance) > EPSILON then
						return a.Distance > b.Distance
					end
				elseif sortBy == "LowestHpRatio" then
					if math.abs(a.HpRatio - b.HpRatio) > EPSILON then
						return a.HpRatio < b.HpRatio
					end
					if math.abs(a.Distance - b.Distance) > EPSILON then
						return a.Distance < b.Distance
					end
				else
					if math.abs(a.Distance - b.Distance) > EPSILON then
						return a.Distance < b.Distance
					end
				end
				return a.Entity.Id < b.Entity.Id
			end)

			local limit = if f.MaxCount ~= nil
				then math.min(math.max(0, math.floor(f.MaxCount)), #candidates)
				else #candidates
			local results: { CombatTypes.Entity } = {}
			for i = 1, limit do
				results[i] = candidates[i].Entity
			end
			return results
		end,

		ResolveForwardTargetPosition = function(
			self: CombatTypes.AbilityContext,
			range: number,
			opts: CombatTypes.ForwardTargetOpts?
		): (Vector3, CombatTypes.Entity?)
			local safeRange = math.max(1.0, range)
			local originCF = if opts ~= nil and opts.Origin ~= nil
				then opts.Origin
				else MotionService:GetCFrame(source)
			local spawnPos = originCF.Position
			local fallbackPos = if opts ~= nil and opts.FallbackPosition ~= nil
				then opts.FallbackPosition
				else self.TargetPosition

			local aimXZ: Vector3
			if
				opts ~= nil
				and opts.Direction ~= nil
				and Vector3.new(opts.Direction.X, 0, opts.Direction.Z).Magnitude > 1e-4
			then
				aimXZ = flattenXZ(opts.Direction)
			elseif fallbackPos ~= nil then
				local toFallbackXZ = Vector3.new(fallbackPos.X - spawnPos.X, 0, fallbackPos.Z - spawnPos.Z)
				if toFallbackXZ.Magnitude > 0.25 then
					aimXZ = toFallbackXZ.Unit
				else
					aimXZ = flattenXZ(originCF.LookVector)
				end
			else
				aimXZ = flattenXZ(originCF.LookVector)
			end

			local perpXZ = Vector3.new(-aimXZ.Z, 0, aimXZ.X)
			local corridorHalfWidth = math.max(
				1.0,
				if opts ~= nil and opts.CorridorHalfWidth ~= nil
					then opts.CorridorHalfWidth
					else DEFAULT_CORRIDOR_HALF_WIDTH
			)
			local coneDeg = if opts ~= nil and opts.ConeAngleDeg ~= nil
				then opts.ConeAngleDeg
				else DEFAULT_SOFT_CONE_DEGREES
			local softConeHalfDeg = math.clamp(coneDeg * 0.5, 1, 85)
			local softConeHalfRad = math.rad(softConeHalfDeg)
			local tanHalfCone = math.tan(softConeHalfRad)
			local includeAllies = opts ~= nil and opts.IncludeAllies == true

			local bestTarget: CombatTypes.Entity? = nil
			local bestTargetPos: Vector3? = nil
			local bestScore = math.huge
			local bestLateral = math.huge
			local bestForward = math.huge

			for _, candidate in ipairs(EntityManager:GetAllEntities()) do
				if candidate.Id == source.Id or not isLiving(candidate) then
					continue
				end
				if not includeAllies and candidate.Team == source.Team then
					continue
				end
				if opts ~= nil and not matchesTags(candidate, opts.RequiredTags, opts.ExcludedTags) then
					continue
				end

				-- Full 360° XZ corridor/cone scan ignoring Y completely (supports ground and elevated enemies).
				local targetPos = MotionService:GetCFrame(candidate).Position
				local deltaXZ = Vector3.new(targetPos.X - spawnPos.X, 0, targetPos.Z - spawnPos.Z)
				local forwardDist = deltaXZ:Dot(aimXZ)
				local distXZ = deltaXZ.Magnitude
				local targetHitRadius = DEFAULT_TARGET_HIT_RADIUS

				local isAhead = forwardDist > 0 or (distXZ <= targetHitRadius and forwardDist >= -0.75)
				if isAhead and forwardDist <= safeRange + targetHitRadius and distXZ <= safeRange + targetHitRadius then
					local lateralOffset = math.abs(deltaXZ:Dot(perpXZ))
					local clampedForward = math.max(0.01, forwardDist)
					local inCorridor = lateralOffset <= (corridorHalfWidth + targetHitRadius)
					local inSoftCone = lateralOffset <= (clampedForward * tanHalfCone + targetHitRadius)

					if inCorridor or inSoftCone then
						local angleRad = math.atan2(lateralOffset, clampedForward)
						local normAngle = angleRad / math.max(1e-4, softConeHalfRad)
						local normForward = clampedForward / safeRange
						local score = normAngle * 1.6 + normForward

						local isBetter = false
						if score < bestScore - 1e-4 then
							isBetter = true
						elseif math.abs(score - bestScore) <= 1e-4 then
							if lateralOffset < bestLateral - 1e-4 then
								isBetter = true
							elseif math.abs(lateralOffset - bestLateral) <= 1e-4 then
								if clampedForward < bestForward - 1e-4 then
									isBetter = true
								elseif
									math.abs(clampedForward - bestForward) <= 1e-4
									and (bestTarget == nil or candidate.Id < bestTarget.Id)
								then
									isBetter = true
								end
							end
						end

						if isBetter then
							bestScore = score
							bestLateral = lateralOffset
							bestForward = clampedForward
							bestTarget = candidate
							bestTargetPos = targetPos
						end
					end
				end
			end

			if bestTargetPos ~= nil then
				return bestTargetPos, bestTarget
			end
			if fallbackPos ~= nil then
				return fallbackPos, nil
			end
			return spawnPos + aimXZ * safeRange, nil
		end,

		DealDamage = function(
			self: CombatTypes.AbilityContext,
			target: CombatTypes.Entity,
			opts: CombatTypes.AbilityDamageOpts
		): CombatTypes.DamageResult
			local powerMult = if opts.PowerMult ~= nil then opts.PowerMult else self.PowerMult
			local amount: number
			if opts.Amount ~= nil then
				amount = opts.Amount
			else
				local baseDamage = opts.BaseDamage or 0
				local apScale = opts.AttackPowerScale or 0
				local attackPower = if apScale ~= 0 then source.Stats:Get("AttackPower") else 0
				amount = (baseDamage + attackPower * apScale) * powerMult
			end

			local damageType: CombatTypes.DamageType = opts.DamageType
				or opts.Element
				or self.Element
				or "Physical"

			local mergedTags = cloneTags(baseTags)
			if opts.Tags ~= nil then
				for k, v in pairs(opts.Tags) do
					mergedTags[k] = v
				end
			end

			local pres: CombatTypes.PresentationKeys = {
				AnimKey = if opts.Presentation ~= nil and opts.Presentation.AnimKey ~= nil
					then opts.Presentation.AnimKey
					elseif basePresentation ~= nil then basePresentation.AnimKey
					else nil,
				VfxKey = if opts.Presentation ~= nil and opts.Presentation.VfxKey ~= nil
					then opts.Presentation.VfxKey
					elseif basePresentation ~= nil then basePresentation.VfxKey
					else nil,
				SfxKey = if opts.Presentation ~= nil and opts.Presentation.SfxKey ~= nil
					then opts.Presentation.SfxKey
					elseif basePresentation ~= nil then basePresentation.SfxKey
					else nil,
			}

			local packet: CombatTypes.DamagePacket = {
				Source = source,
				Target = target,
				Amount = math.max(0, amount),
				DamageType = damageType,
				PoiseDamage = math.max(0, opts.PoiseDamage or 0),
				IsCritical = opts.IsCritical == true,
				CanParry = if opts.CanParry ~= nil then opts.CanParry else false,
				IgnoreShield = opts.IgnoreShield == true,
				Cancelled = false,
				ActionKind = opts.ActionKind or self.ActionKind or "Ability",
				SourceId = opts.SourceId or self.SourceId,
				Presentation = pres,
				Tags = mergedTags,
			}

			return api:ApplyDamage(packet)
		end,

		QueryHitbox = function(
			_self: CombatTypes.AbilityContext,
			spec: CombatTypes.HitboxSpec,
			origin: CFrame?
		): { CombatTypes.Entity }
			return api:QueryHitbox(source, spec, origin)
		end,

		LaunchProjectile = function(
			_self: CombatTypes.AbilityContext,
			request: CombatTypes.ProjectileLaunchRequest
		): boolean
			local launchFn = api.LaunchProjectile
			if launchFn ~= nil then
				return launchFn(api, request)
			end
			return HitboxService:LaunchProjectile(request)
		end,

		ApplyStatus = function(
			self: CombatTypes.AbilityContext,
			target: CombatTypes.Entity,
			statusId: CombatTypes.StatusEffectId,
			duration: number,
			opts: CombatTypes.StatusEffectOpts?
		): (boolean, string?)
			local mergedOpts: CombatTypes.StatusEffectOpts = if opts ~= nil
				then table.clone(opts)
				else ({} :: CombatTypes.StatusEffectOpts)
			if mergedOpts.Source == nil then
				mergedOpts.Source = source
			end
			if mergedOpts.SourceEntityId == nil then
				mergedOpts.SourceEntityId = source.Id
			end
			if mergedOpts.SourceId == nil then
				mergedOpts.SourceId = self.SourceId
			end
			return StatusEffectService:ApplyStatus(target, statusId, duration, mergedOpts)
		end,

		GetCFrame = function(_self: CombatTypes.AbilityContext, entity: CombatTypes.Entity?): CFrame
			return MotionService:GetCFrame(entity or source)
		end,

		SafeMove = function(
			_self: CombatTypes.AbilityContext,
			entity: CombatTypes.Entity,
			targetCFrame: CFrame,
			opts: CombatTypes.SafeMoveOpts?
		): (boolean, CFrame)
			return MotionService:SafeMove(entity, targetCFrame, opts)
		end,

		Swap = function(
			_self: CombatTypes.AbilityContext,
			entityA: CombatTypes.Entity,
			entityB: CombatTypes.Entity,
			cueOpts: CombatTypes.SwapCueOpts?
		): boolean
			return MotionService:Swap(entityA, entityB, cueOpts)
		end,

		ApplyImpulse = function(
			_self: CombatTypes.AbilityContext,
			entity: CombatTypes.Entity,
			velocityVector: Vector3,
			durationSeconds: number?
		): boolean
			return MotionService:ApplyImpulse(entity, velocityVector, durationSeconds)
		end,

		Lift = function(
			_self: CombatTypes.AbilityContext,
			entity: CombatTypes.Entity,
			heightOffset: number,
			durationSeconds: number
		): (boolean, string?)
			return MotionService:Lift(entity, heightOffset, durationSeconds)
		end,

		ReleaseLift = function(
			_self: CombatTypes.AbilityContext,
			entity: CombatTypes.Entity,
			slamFloor: boolean?
		): boolean
			return MotionService:ReleaseLift(entity, slamFloor)
		end,

		StepLunge = function(
			_self: CombatTypes.AbilityContext,
			entity: CombatTypes.Entity,
			directionXZ: Vector3?,
			speed: number?,
			durationSeconds: number?
		): boolean
			return MotionService:StepLunge(entity, directionXZ, speed, durationSeconds)
		end,

		Delay = function(_self: CombatTypes.AbilityContext, seconds: number, fn: () -> ()): CombatTypes.TimerHandle
			return scope:Delay(seconds, fn)
		end,

		Every = function(
			_self: CombatTypes.AbilityContext,
			interval: number,
			duration: number,
			fn: () -> ()
		): CombatTypes.TimerHandle
			return scope:Every(interval, duration, fn)
		end,

		PlayAnim = function(
			_self: CombatTypes.AbilityContext,
			targetEntity: CombatTypes.Entity,
			animKey: string,
			opts: CombatTypes.PlayAnimOpts?
		): ()
			local duration = if opts ~= nil then (opts.TotalSeconds or opts.Duration) else nil
			local speed = if opts ~= nil then (opts.AttackSpeed or opts.Speed) else nil
			PresentationBus:Emit("PlayAnim", {
				EntityId = targetEntity.Id,
				TargetId = targetEntity.Id,
				SourceId = source.Id,
				AnimKey = animKey,
				Duration = duration,
				TotalSeconds = duration,
				AttackSpeed = speed,
				Looped = if opts ~= nil then opts.Looped else nil,
				FallbackWobble = if opts ~= nil then opts.FallbackWobble else nil,
			})
		end,

		EmitCue = function(
			self: CombatTypes.AbilityContext,
			cueType: CombatTypes.VfxCueType,
			payload: CombatTypes.VfxCuePayload
		): ()
			local out: PresentationBus.PresentationPayload = {}
			for k, v in pairs(payload :: { [string]: any }) do
				out[k] = v
			end
			out.CueType = cueType
			if out.SourceId == nil then
				out.SourceId = source.Id
			end
			if out.Element == nil and self.Element ~= nil then
				out.Element = self.Element
			end
			PresentationBus:Emit("VfxCue", out)
		end,

		PlaySfx = function(
			_self: CombatTypes.AbilityContext,
			sfxKey: string,
			position: Vector3?,
			entityId: string?
		): ()
			PresentationBus:Emit("PlaySfx", {
				SfxKey = sfxKey,
				Position = position,
				EntityId = entityId or source.Id,
				SourceId = source.Id,
			})
		end,

		CancelTimers = function(_self: CombatTypes.AbilityContext): ()
			scope:Cancel()
		end,
	}

	return ctx
end

function AbilityContext:Create(
	source: CombatTypes.Entity,
	api: CombatTypes.CombatAPI,
	meta: CombatTypes.AbilityContextMeta?
): CombatTypes.AbilityContext
	return AbilityContext.new(source, api, meta)
end

return AbilityContext
