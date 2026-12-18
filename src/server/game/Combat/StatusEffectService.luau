--!strict

-- Virtual-clock timed status effect service.
-- Supports: Stun, Root, Silence, Suspend, Slow, Burn, Poison, HyperArmor, Invulnerable.
-- Centralizes tag-based CC immunity ("Boss", "Unliftable", "CCImmune"), periodic DoT ticks
-- routed through DamagePipeline, refresh/stack semantics, and active hitbox cancellation on hard CC.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local HitboxService = require(script.Parent.HitboxService)

export type DamageHandler = (packet: CombatTypes.DamagePacket, now: number?) -> CombatTypes.DamageResult

export type ActiveStatusInfo = {
	StatusId: CombatTypes.StatusEffectId,
	EntityId: string,
	AppliedAt: number,
	ExpiresAt: number,
	Remaining: number,
	Stacks: number,
	MaxStacks: number,
	SpeedMult: number,
	TickInterval: number?,
	TickDamage: number?,
	Element: CombatTypes.DamageType,
	SourceEntityId: string?,
	SourceId: string?,
}

type StatusEntry = {
	StatusId: CombatTypes.StatusEffectId,
	EntityId: string,
	AppliedAt: number,
	ExpiresAt: number,
	Remaining: number,
	Duration: number,
	Stacks: number,
	MaxStacks: number,
	SpeedMult: number,
	TickInterval: number?,
	TickDamage: number?,
	NextTickAt: number?,
	NextTickIn: number?,
	Element: CombatTypes.DamageType,
	SourceEntityId: string?,
	SourceId: string?,
	Presentation: CombatTypes.PresentationKeys?,
	Tags: { [string]: boolean },
}

local EPSILON = 1e-6
local DEFAULT_SLOW_SPEED_MULT = 0.60

local VALID_STATUSES: { [string]: boolean } = {
	Stun = true,
	Root = true,
	Silence = true,
	Suspend = true,
	Slow = true,
	Burn = true,
	Poison = true,
	HyperArmor = true,
	Invulnerable = true,
}
table.freeze(VALID_STATUSES)

local HARD_CC_STATUSES: { [string]: boolean } = {
	Stun = true,
	Root = true,
	Suspend = true,
}
table.freeze(HARD_CC_STATUSES)

local _statusesByEntityId: { [string]: { [string]: StatusEntry } } = {}
local _clockOverride: (() -> number)? = nil
local _defaultDamageHandler: DamageHandler? = nil
local _damageHandlerOverride: DamageHandler? = nil

local function getNow(now: number?): number
	if now ~= nil then
		return now
	end
	if _clockOverride ~= nil then
		return _clockOverride()
	end
	return os.clock()
end

local function isClockDriven(now: number?): boolean
	return now ~= nil or _clockOverride ~= nil
end

local function resolveEntityId(entityOrId: CombatTypes.Entity | string): string
	if typeof(entityOrId) == "string" then
		return entityOrId
	end
	return entityOrId.Id
end

local function isLiving(entity: CombatTypes.Entity): boolean
	return entity.CombatState ~= "Dead" and entity.HP > 0
end

local function isEntryActive(entry: StatusEntry, now: number?): boolean
	if isClockDriven(now) then
		return getNow(now) < entry.ExpiresAt - EPSILON
	end
	return entry.Remaining > EPSILON
end

local function resolveDefaultElement(statusId: CombatTypes.StatusEffectId): CombatTypes.DamageType
	if statusId == "Burn" then
		return "Fire"
	elseif statusId == "Poison" then
		return "Spirit"
	end
	return "True"
end

local function resolveSlowSpeedMult(opts: CombatTypes.StatusEffectOpts?): number
	if opts == nil then
		return DEFAULT_SLOW_SPEED_MULT
	end
	if opts.SpeedMult ~= nil then
		return math.clamp(opts.SpeedMult, 0, 1)
	end
	if opts.SlowPercent ~= nil then
		return math.clamp(1.0 - opts.SlowPercent, 0, 1)
	end
	return DEFAULT_SLOW_SPEED_MULT
end

local function cloneTags(tags: { [string]: boolean }?): { [string]: boolean }
	local out: { [string]: boolean } = {}
	if tags ~= nil then
		for k, v in pairs(tags) do
			out[k] = v
		end
	end
	return out
end

local function dispatchDotDamage(entry: StatusEntry, target: CombatTypes.Entity, currentTime: number?): ()
	local tickDamage = entry.TickDamage
	if tickDamage == nil or tickDamage <= 0 then
		return
	end
	if not isLiving(target) then
		return
	end

	local sourceEntity: CombatTypes.Entity? = if entry.SourceEntityId ~= nil
		then EntityManager:GetEntity(entry.SourceEntityId)
		else nil

	local tags = cloneTags(entry.Tags)
	tags["StatusDoT"] = true
	tags["NoManaGain"] = true
	tags[entry.StatusId] = true

	local presentation: CombatTypes.PresentationKeys = {
		AnimKey = if entry.Presentation ~= nil then entry.Presentation.AnimKey else nil,
		VfxKey = if entry.Presentation ~= nil and entry.Presentation.VfxKey ~= nil
			then entry.Presentation.VfxKey
			else ("Status_" .. entry.StatusId .. "_Tick"),
		SfxKey = if entry.Presentation ~= nil then entry.Presentation.SfxKey else nil,
	}

	local packet: CombatTypes.DamagePacket = {
		Source = sourceEntity,
		Target = target,
		Amount = tickDamage * math.max(1, entry.Stacks),
		DamageType = entry.Element,
		PoiseDamage = 0,
		IsCritical = false,
		CanParry = false,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "StatusDoT",
		SourceId = entry.SourceId or entry.StatusId,
		Presentation = presentation,
		Tags = tags,
	}

	local handler = _damageHandlerOverride or _defaultDamageHandler
	if handler ~= nil then
		handler(packet, currentTime)
	elseif Services.CombatAPI ~= nil then
		Services.CombatAPI:ApplyDamage(packet)
	end
end

local function removeEntryInternal(entityId: string, statusId: string, expired: boolean): boolean
	local bucket = _statusesByEntityId[entityId]
	if bucket == nil then
		return false
	end
	local existing = bucket[statusId]
	if existing == nil then
		return false
	end
	bucket[statusId] = nil
	if next(bucket) == nil then
		_statusesByEntityId[entityId] = nil
	end

	PresentationBus:Emit("StatusRemoved", {
		EntityId = entityId,
		StatusId = statusId,
		Expired = expired,
	})
	return true
end

local StatusEffectService = {}

function StatusEffectService:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

-- Registered once by DamagePipeline at module load so DoTs route through DamagePipeline even after Reset().
function StatusEffectService:SetDefaultDamageHandler(handler: DamageHandler?): ()
	_defaultDamageHandler = handler
end

function StatusEffectService:SetDamageHandler(handler: DamageHandler?): ()
	_damageHandlerOverride = handler
end

function StatusEffectService:IsImmune(entity: CombatTypes.Entity, statusId: CombatTypes.StatusEffectId): boolean
	local tags = entity.Tags
	if tags["Immune_" .. statusId] == true then
		return true
	end
	if HARD_CC_STATUSES[statusId] == true then
		if tags["CCImmune"] == true or tags["Boss"] == true then
			return true
		end
		if statusId == "Suspend" and tags["Unliftable"] == true then
			return true
		end
	end
	return false
end

function StatusEffectService:ApplyStatus(
	entity: CombatTypes.Entity,
	statusId: CombatTypes.StatusEffectId,
	duration: number,
	opts: CombatTypes.StatusEffectOpts?,
	now: number?
): (boolean, string?)
	if not VALID_STATUSES[statusId] then
		return false, "InvalidStatus"
	end
	if not isLiving(entity) then
		return false, "Dead"
	end
	if duration <= 0 then
		return false, "InvalidDuration"
	end
	if StatusEffectService:IsImmune(entity, statusId) then
		return false, "Immune"
	end

	local currentTime = getNow(now)
	local bucket = _statusesByEntityId[entity.Id]
	if bucket == nil then
		bucket = {}
		_statusesByEntityId[entity.Id] = bucket
	end

	local existing: StatusEntry? = bucket[statusId]
	if existing ~= nil and not isEntryActive(existing, now) then
		removeEntryInternal(entity.Id, statusId, true)
		bucket = _statusesByEntityId[entity.Id]
		if bucket == nil then
			bucket = {}
			_statusesByEntityId[entity.Id] = bucket
		end
		existing = nil
	end

	local sourceEntityId: string? = nil
	if opts ~= nil then
		if opts.SourceEntityId ~= nil and opts.SourceEntityId ~= "" then
			sourceEntityId = opts.SourceEntityId
		elseif opts.Source ~= nil then
			sourceEntityId = opts.Source.Id
		end
	end

	local requestedStacks = math.max(1, math.floor(if opts ~= nil and opts.Stacks ~= nil then opts.Stacks else 1))
	local requestedMaxStacks = math.max(
		requestedStacks,
		math.floor(if opts ~= nil and opts.MaxStacks ~= nil then opts.MaxStacks else 1)
	)
	local speedMult = if statusId == "Slow" then resolveSlowSpeedMult(opts) else 1.0
	local tickInterval = if opts ~= nil and opts.TickInterval ~= nil and opts.TickInterval > 0
		then opts.TickInterval
		else nil
	local tickDamage = if opts ~= nil and opts.TickDamage ~= nil and opts.TickDamage > 0
		then opts.TickDamage
		else nil
	local element: CombatTypes.DamageType = if opts ~= nil and opts.Element ~= nil
		then opts.Element
		else resolveDefaultElement(statusId)

	if existing ~= nil then
		existing.MaxStacks = math.max(existing.MaxStacks, requestedMaxStacks)
		if existing.MaxStacks > 1 then
			existing.Stacks = math.min(existing.MaxStacks, existing.Stacks + requestedStacks)
		else
			existing.Stacks = 1
		end

		if opts == nil or opts.RefreshDuration ~= false then
			existing.ExpiresAt = math.max(existing.ExpiresAt, currentTime + duration)
			existing.Remaining = math.max(existing.Remaining, duration)
			existing.Duration = math.max(existing.Duration, duration)
		end

		if statusId == "Slow" then
			existing.SpeedMult = math.min(existing.SpeedMult, speedMult)
		end

		if tickDamage ~= nil then
			existing.TickDamage = math.max(existing.TickDamage or 0, tickDamage)
		end
		if tickInterval ~= nil then
			existing.TickInterval = tickInterval
			if existing.NextTickAt == nil then
				existing.NextTickAt = currentTime + tickInterval
				existing.NextTickIn = tickInterval
			end
		end
		if sourceEntityId ~= nil then
			existing.SourceEntityId = sourceEntityId
		end
		if opts ~= nil and opts.SourceId ~= nil then
			existing.SourceId = opts.SourceId
		end
		if opts ~= nil and opts.Element ~= nil then
			existing.Element = opts.Element
		end

		PresentationBus:Emit("StatusRefreshed", {
			EntityId = entity.Id,
			StatusId = statusId,
			Duration = duration,
			Stacks = existing.Stacks,
			SourceEntityId = existing.SourceEntityId,
			VfxKey = if existing.Presentation ~= nil then existing.Presentation.VfxKey else ("Status_" .. statusId),
			SfxKey = if existing.Presentation ~= nil then existing.Presentation.SfxKey else nil,
		})
		return true, nil
	end

	local entry: StatusEntry = {
		StatusId = statusId,
		EntityId = entity.Id,
		AppliedAt = currentTime,
		ExpiresAt = currentTime + duration,
		Remaining = duration,
		Duration = duration,
		Stacks = math.min(requestedMaxStacks, requestedStacks),
		MaxStacks = requestedMaxStacks,
		SpeedMult = speedMult,
		TickInterval = tickInterval,
		TickDamage = tickDamage,
		NextTickAt = if tickInterval ~= nil and tickDamage ~= nil then currentTime + tickInterval else nil,
		NextTickIn = if tickInterval ~= nil and tickDamage ~= nil then tickInterval else nil,
		Element = element,
		SourceEntityId = sourceEntityId,
		SourceId = if opts ~= nil then opts.SourceId else nil,
		Presentation = if opts ~= nil then opts.Presentation else nil,
		Tags = cloneTags(if opts ~= nil then opts.Tags else nil),
	}
	bucket[statusId] = entry

	if statusId == "Stun" or statusId == "Suspend" then
		HitboxService:CancelEntityHitboxes(entity.Id)
	end

	PresentationBus:Emit("StatusApplied", {
		EntityId = entity.Id,
		StatusId = statusId,
		Duration = duration,
		Stacks = entry.Stacks,
		SourceEntityId = entry.SourceEntityId,
		VfxKey = if entry.Presentation ~= nil and entry.Presentation.VfxKey ~= nil
			then entry.Presentation.VfxKey
			else ("Status_" .. statusId),
		SfxKey = if entry.Presentation ~= nil then entry.Presentation.SfxKey else nil,
	})

	return true, nil
end

function StatusEffectService:RemoveStatus(
	entityOrId: CombatTypes.Entity | string,
	statusId: CombatTypes.StatusEffectId
): boolean
	local entityId = resolveEntityId(entityOrId)
	return removeEntryInternal(entityId, statusId, false)
end

function StatusEffectService:HasStatus(
	entityOrId: CombatTypes.Entity | string,
	statusId: CombatTypes.StatusEffectId,
	now: number?
): boolean
	local entityId = resolveEntityId(entityOrId)
	local bucket = _statusesByEntityId[entityId]
	if bucket == nil then
		return false
	end
	local entry = bucket[statusId]
	if entry == nil then
		return false
	end
	if not isEntryActive(entry, now) then
		removeEntryInternal(entityId, statusId, true)
		return false
	end
	return true
end

function StatusEffectService:GetStatus(
	entityOrId: CombatTypes.Entity | string,
	statusId: CombatTypes.StatusEffectId,
	now: number?
): ActiveStatusInfo?
	local entityId = resolveEntityId(entityOrId)
	local bucket = _statusesByEntityId[entityId]
	if bucket == nil then
		return nil
	end
	local entry = bucket[statusId]
	if entry == nil then
		return nil
	end
	if not isEntryActive(entry, now) then
		removeEntryInternal(entityId, statusId, true)
		return nil
	end
	local remaining = if isClockDriven(now)
		then math.max(0, entry.ExpiresAt - getNow(now))
		else math.max(0, entry.Remaining)
	return {
		StatusId = entry.StatusId,
		EntityId = entry.EntityId,
		AppliedAt = entry.AppliedAt,
		ExpiresAt = entry.ExpiresAt,
		Remaining = remaining,
		Stacks = entry.Stacks,
		MaxStacks = entry.MaxStacks,
		SpeedMult = entry.SpeedMult,
		TickInterval = entry.TickInterval,
		TickDamage = entry.TickDamage,
		Element = entry.Element,
		SourceEntityId = entry.SourceEntityId,
		SourceId = entry.SourceId,
	}
end

function StatusEffectService:GetActiveStatuses(
	entityOrId: CombatTypes.Entity | string,
	now: number?
): { CombatTypes.StatusEffectId }
	local entityId = resolveEntityId(entityOrId)
	local bucket = _statusesByEntityId[entityId]
	if bucket == nil then
		return {}
	end
	local active: { CombatTypes.StatusEffectId } = {}
	local expiredKeys: { string } = {}
	for statusId, entry in pairs(bucket) do
		if isEntryActive(entry, now) then
			table.insert(active, entry.StatusId)
		else
			table.insert(expiredKeys, statusId)
		end
	end
	for _, expiredKey in ipairs(expiredKeys) do
		removeEntryInternal(entityId, expiredKey, true)
	end
	table.sort(active)
	return active
end

function StatusEffectService:IsControlLocked(entityOrId: CombatTypes.Entity | string, now: number?): boolean
	return StatusEffectService:HasStatus(entityOrId, "Stun", now)
		or StatusEffectService:HasStatus(entityOrId, "Suspend", now)
end

function StatusEffectService:GetMoveSpeedMultiplier(entityOrId: CombatTypes.Entity | string, now: number?): number
	if
		StatusEffectService:HasStatus(entityOrId, "Root", now)
		or StatusEffectService:HasStatus(entityOrId, "Stun", now)
		or StatusEffectService:HasStatus(entityOrId, "Suspend", now)
	then
		return 0
	end
	if StatusEffectService:HasStatus(entityOrId, "Slow", now) then
		local entityId = resolveEntityId(entityOrId)
		local bucket = _statusesByEntityId[entityId]
		local slow = if bucket ~= nil then bucket["Slow"] else nil
		if slow ~= nil then
			return math.clamp(slow.SpeedMult, 0, 1)
		end
	end
	return 1.0
end

function StatusEffectService:ClearEntity(entityOrId: CombatTypes.Entity | string): ()
	local entityId = resolveEntityId(entityOrId)
	local bucket = _statusesByEntityId[entityId]
	if bucket == nil then
		return
	end
	_statusesByEntityId[entityId] = nil
	for statusId in pairs(bucket) do
		PresentationBus:Emit("StatusRemoved", {
			EntityId = entityId,
			StatusId = statusId,
			Expired = false,
		})
	end
end

function StatusEffectService:Tick(dt: number, now: number?): ()
	local useClock = isClockDriven(now)
	local currentTime = getNow(now)
	local stepDt = math.max(0, dt)

	local entityIds: { string } = {}
	for entityId in pairs(_statusesByEntityId) do
		table.insert(entityIds, entityId)
	end
	table.sort(entityIds)

	for _, entityId in ipairs(entityIds) do
		local bucket = _statusesByEntityId[entityId]
		if bucket == nil then
			continue
		end

		local entity = EntityManager:GetEntity(entityId)
		if entity == nil or not isLiving(entity) then
			StatusEffectService:ClearEntity(entityId)
			continue
		end

		local statusKeys: { string } = {}
		for statusId in pairs(bucket) do
			table.insert(statusKeys, statusId)
		end
		table.sort(statusKeys)

		for _, statusId in ipairs(statusKeys) do
			local currentBucket = _statusesByEntityId[entityId]
			if currentBucket == nil then
				break
			end
			local entry = currentBucket[statusId]
			if entry == nil then
				continue
			end

			if useClock then
				local tickInterval = entry.TickInterval
				local tickDamage = entry.TickDamage
				if tickInterval ~= nil and tickInterval > 0 and tickDamage ~= nil and tickDamage > 0 then
					while
						_statusesByEntityId[entityId] ~= nil
						and _statusesByEntityId[entityId][statusId] == entry
						and isLiving(entity)
						and entry.NextTickAt ~= nil
						and entry.NextTickAt <= currentTime + EPSILON
						and entry.NextTickAt <= entry.ExpiresAt + EPSILON
					do
						local tickTime = entry.NextTickAt
						entry.NextTickAt = tickTime + tickInterval
						dispatchDotDamage(entry, entity, tickTime)
					end
				end

				if
					_statusesByEntityId[entityId] ~= nil
					and _statusesByEntityId[entityId][statusId] == entry
					and currentTime >= entry.ExpiresAt - EPSILON
				then
					removeEntryInternal(entityId, statusId, true)
				end
			else
				local budget = math.min(stepDt, math.max(0, entry.Remaining))
				local expired = stepDt >= entry.Remaining - EPSILON
				entry.Remaining = math.max(0, entry.Remaining - stepDt)

				local tickInterval = entry.TickInterval
				local tickDamage = entry.TickDamage
				if
					tickInterval ~= nil
					and tickInterval > 0
					and tickDamage ~= nil
					and tickDamage > 0
					and entry.NextTickIn ~= nil
				then
					local nextIn = entry.NextTickIn
					while
						_statusesByEntityId[entityId] ~= nil
						and _statusesByEntityId[entityId][statusId] == entry
						and isLiving(entity)
						and budget + EPSILON >= nextIn
					do
						budget -= nextIn
						nextIn = tickInterval
						entry.NextTickIn = nextIn
						dispatchDotDamage(entry, entity, nil)
					end
					if
						_statusesByEntityId[entityId] ~= nil
						and _statusesByEntityId[entityId][statusId] == entry
					then
						entry.NextTickIn = math.max(0, nextIn - budget)
					end
				end

				if
					expired
					and _statusesByEntityId[entityId] ~= nil
					and _statusesByEntityId[entityId][statusId] == entry
				then
					removeEntryInternal(entityId, statusId, true)
				end
			end
		end
	end
end

function StatusEffectService:Reset(): ()
	table.clear(_statusesByEntityId)
	_clockOverride = nil
	_damageHandlerOverride = nil
end

return StatusEffectService
