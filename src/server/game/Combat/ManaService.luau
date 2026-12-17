--!strict

-- Universal Mana management for all classes (zero class/race/rune hardcoding).
-- Refills in combat via OnHit & OnParrySuccess, and regenerates rapidly out of combat
-- after OocRegenDelaySeconds or immediately upon OnEncounterClear.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

local EventBus = require(ServerScriptService.Shared.EventBus)
local Services = require(ServerScriptService.Shared.Services)

type EntitySubscription = {
	Entity: CombatTypes.Entity,
	Handles: { CombatTypes.DisconnectHandle },
}

local _trackedById: { [string]: EntitySubscription } = {}
local _oocClearedAtCombatTime: { [string]: number } = {}
local _runBusHandles: { CombatTypes.DisconnectHandle } = {}
local _clockOverride: (() -> number)? = nil

local function getNow(now: number?): number
	if now ~= nil then
		return now
	end
	if _clockOverride ~= nil then
		return _clockOverride()
	end
	return os.clock()
end

local function disconnectHandles(handles: { CombatTypes.DisconnectHandle }): ()
	for _, handle in ipairs(handles) do
		handle:Disconnect()
	end
end

local ManaService = {}

function ManaService:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

function ManaService:SpendMana(entity: CombatTypes.Entity, amount: number): boolean
	if amount <= 0 then
		return true
	end
	if entity.Mana < amount then
		return false
	end
	entity.Mana = math.max(0, entity.Mana - amount)
	return true
end

function ManaService:AddMana(entity: CombatTypes.Entity, amount: number): number
	if amount <= 0 then
		return 0
	end
	local maxMana = math.max(0, entity.MaxMana)
	local before = entity.Mana
	local after = math.clamp(before + amount, 0, maxMana)
	entity.Mana = after
	return math.max(0, after - before)
end

function ManaService:MarkInCombat(entity: CombatTypes.Entity, now: number?): ()
	entity.LastCombatTime = getNow(now)
	_oocClearedAtCombatTime[entity.Id] = nil
end

function ManaService:TriggerImmediateOoc(entity: CombatTypes.Entity): ()
	_oocClearedAtCombatTime[entity.Id] = entity.LastCombatTime
end

function ManaService:IsOutOfCombat(entity: CombatTypes.Entity, now: number?): boolean
	if entity.CombatState == "Dead" or entity.HP <= 0 then
		return false
	end

	local clearedAt = _oocClearedAtCombatTime[entity.Id]
	if clearedAt ~= nil then
		if entity.LastCombatTime <= clearedAt then
			return true
		end
		_oocClearedAtCombatTime[entity.Id] = nil
	end

	local currentTime = getNow(now)
	return (currentTime - entity.LastCombatTime) >= CombatConstants.Mana.OocRegenDelaySeconds
end

function ManaService:RegenEntity(entity: CombatTypes.Entity, dt: number, now: number?): number
	if dt <= 0 then
		return 0
	end
	if not ManaService:IsOutOfCombat(entity, now) then
		return 0
	end
	return ManaService:AddMana(entity, CombatConstants.Mana.OocRegenPerSecond * dt)
end

function ManaService:Tick(dt: number, now: number?): ()
	if dt <= 0 then
		return
	end
	local currentTime = getNow(now)
	for _, entry in pairs(_trackedById) do
		ManaService:RegenEntity(entry.Entity, dt, currentTime)
	end
end

function ManaService:SubscribeEntity(entity: CombatTypes.Entity): ()
	local existing = _trackedById[entity.Id]
	if existing ~= nil then
		if existing.Entity == entity then
			return
		end
		ManaService:UnsubscribeEntity(entity.Id)
	end

	local hitHandle = entity.Bus.OnHit:Subscribe(function(event: CombatTypes.HitEvent)
		_oocClearedAtCombatTime[entity.Id] = nil
		if not event.Packet.Tags["CombatTimeUpdated"] then
			entity.LastCombatTime = getNow(nil)
		end
		local actionKind = event.Packet.ActionKind
		local isSpender = actionKind == "M2" or actionKind == "Scroll"
		if
			event.Result.Applied
			and not isSpender
			and not event.Packet.Tags["NoManaGain"]
			and not event.Packet.Tags["ManaApplied"]
		then
			ManaService:AddMana(entity, CombatConstants.Mana.GainOnHit)
			event.Packet.Tags["ManaApplied"] = true
		end
	end, EventBus.Priority.Early)

	local parryHandle = entity.Bus.OnParrySuccess:Subscribe(function(ctx: CombatTypes.ParryContext)
		_oocClearedAtCombatTime[entity.Id] = nil
		if not ctx.Tags["CombatTimeUpdated"] then
			entity.LastCombatTime = getNow(nil)
		end
		if not ctx.Tags["ManaApplied"] then
			local manaGain = if ctx.ManaGain ~= nil then ctx.ManaGain else CombatConstants.Mana.GainOnParry
			ManaService:AddMana(entity, manaGain)
			ctx.Tags["ManaApplied"] = true
		end
	end, EventBus.Priority.Early)

	local takeDamageHandle = entity.Bus.OnTakeDamage:Subscribe(function(event: CombatTypes.TakeDamageEvent)
		_oocClearedAtCombatTime[entity.Id] = nil
		if not event.Packet.Tags["CombatTimeUpdated"] then
			entity.LastCombatTime = getNow(nil)
		end
	end, EventBus.Priority.Early)

	local encounterStartHandle = entity.Bus.OnEncounterStart:Subscribe(function(event: CombatTypes.EncounterEvent)
		if event.PlaceType == "Campfire" then
			return
		end
		_oocClearedAtCombatTime[entity.Id] = nil
	end, EventBus.Priority.Early)

	local encounterClearHandle = entity.Bus.OnEncounterClear:Subscribe(function(_event: CombatTypes.EncounterEvent)
		ManaService:TriggerImmediateOoc(entity)
	end, EventBus.Priority.Early)

	_trackedById[entity.Id] = {
		Entity = entity,
		Handles = {
			hitHandle,
			parryHandle,
			takeDamageHandle,
			encounterStartHandle,
			encounterClearHandle,
		},
	}
end

function ManaService:UnsubscribeEntity(entityOrId: CombatTypes.Entity | string): ()
	local entityId = if typeof(entityOrId) == "string" then entityOrId else entityOrId.Id
	local existing = _trackedById[entityId]
	if existing ~= nil then
		disconnectHandles(existing.Handles)
		_trackedById[entityId] = nil
	end
	_oocClearedAtCombatTime[entityId] = nil
end

function ManaService:IsSubscribed(entityOrId: CombatTypes.Entity | string): boolean
	local entityId = if typeof(entityOrId) == "string" then entityOrId else entityOrId.Id
	return _trackedById[entityId] ~= nil
end

function ManaService:UnbindRunBus(): ()
	disconnectHandles(_runBusHandles)
	table.clear(_runBusHandles)
end

function ManaService:BindRunBus(runBus: CombatTypes.EventBus?): ()
	ManaService:UnbindRunBus()
	local bus = runBus or Services.RunBus
	if bus == nil then
		return
	end

	local startHandle = bus.OnEncounterStart:Subscribe(function(event: CombatTypes.EncounterEvent)
		if event.PlaceType == "Campfire" then
			return
		end
		local hasParticipants = #event.ParticipantUserIds > 0
		local participantSet: { [number]: boolean } = {}
		for _, userId in ipairs(event.ParticipantUserIds) do
			participantSet[userId] = true
		end

		for _, entry in pairs(_trackedById) do
			local entity = entry.Entity
			if not hasParticipants or (entity.UserId ~= nil and participantSet[entity.UserId]) then
				_oocClearedAtCombatTime[entity.Id] = nil
			end
		end
	end, EventBus.Priority.Early)

	local clearHandle = bus.OnEncounterClear:Subscribe(function(event: CombatTypes.EncounterEvent)
		local hasParticipants = #event.ParticipantUserIds > 0
		local participantSet: { [number]: boolean } = {}
		for _, userId in ipairs(event.ParticipantUserIds) do
			participantSet[userId] = true
		end

		for _, entry in pairs(_trackedById) do
			local entity = entry.Entity
			if not hasParticipants or (entity.UserId ~= nil and participantSet[entity.UserId]) then
				ManaService:TriggerImmediateOoc(entity)
			end
		end
	end, EventBus.Priority.Early)

	table.insert(_runBusHandles, startHandle)
	table.insert(_runBusHandles, clearHandle)
end

function ManaService:Reset(): ()
	for entityId, entry in pairs(_trackedById) do
		disconnectHandles(entry.Handles)
		_trackedById[entityId] = nil
	end
	table.clear(_oocClearedAtCombatTime)
	ManaService:UnbindRunBus()
	_clockOverride = nil
end

return ManaService
