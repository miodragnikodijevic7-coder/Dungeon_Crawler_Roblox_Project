--!strict

-- RaceService: applies RaceDef.StatBonuses and binds biological passive tradeoffs via EventBus only
-- (never adds active buttons), bridging RunBus encounter lifecycle events cleanly to entity buses,
-- and disconnecting all handles/stat modifiers cleanly on swap or clear.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

type RaceBinding = {
	RaceId: string,
	Entity: CombatTypes.Entity,
	Handles: { CombatTypes.DisconnectHandle },
}

local _bindingsByEntity: { [string]: RaceBinding } = {}
local _attachedRunBus: CombatTypes.EventBus? = nil
local _runBusHandles: { CombatTypes.DisconnectHandle } = {}

local function getRaceDef(raceId: string): ContentTypes.RaceDef?
	if ContentRegistry:GetCategory(raceId) ~= "Races" then
		return nil
	end
	return ContentRegistry:GetById(raceId) :: ContentTypes.RaceDef?
end

local function disconnectList(handles: { CombatTypes.DisconnectHandle }): ()
	for _, handle in ipairs(handles) do
		handle:Disconnect()
	end
end

local function getRaceModSource(raceId: string): string
	return "Race:" .. raceId
end

local function isParticipant(entity: CombatTypes.Entity, participantUserIds: { number }): boolean
	if #participantUserIds == 0 or entity.UserId == nil then
		return true
	end
	for _, userId in ipairs(participantUserIds) do
		if userId == entity.UserId then
			return true
		end
	end
	return false
end

local function collectBoundEntitiesSnapshot(): { CombatTypes.Entity }
	local snapshot: { CombatTypes.Entity } = {}
	for _, binding in pairs(_bindingsByEntity) do
		table.insert(snapshot, binding.Entity)
	end
	return snapshot
end

local function ensureRunBusBridge(): ()
	local currentRunBus = Services.RunBus
	if currentRunBus == _attachedRunBus then
		return
	end

	disconnectList(_runBusHandles)
	table.clear(_runBusHandles)
	_attachedRunBus = currentRunBus

	if currentRunBus == nil then
		return
	end

	local startBridge = currentRunBus.OnEncounterStart:Subscribe(function(event: CombatTypes.EncounterEvent)
		for _, entity in ipairs(collectBoundEntitiesSnapshot()) do
			if
				_bindingsByEntity[entity.Id] ~= nil
				and entity.CombatState ~= "Dead"
				and entity.HP > 0
				and isParticipant(entity, event.ParticipantUserIds)
			then
				entity.Bus.OnEncounterStart:Emit(event)
			end
		end
	end, 100)

	local clearBridge = currentRunBus.OnEncounterClear:Subscribe(function(event: CombatTypes.EncounterEvent)
		for _, entity in ipairs(collectBoundEntitiesSnapshot()) do
			if
				_bindingsByEntity[entity.Id] ~= nil
				and entity.CombatState ~= "Dead"
				and entity.HP > 0
				and isParticipant(entity, event.ParticipantUserIds)
			then
				entity.Bus.OnEncounterClear:Emit(event)
			end
		end
	end, 100)

	table.insert(_runBusHandles, startBridge)
	table.insert(_runBusHandles, clearBridge)
end

local RaceService = {}

function RaceService:GetRaceId(entity: CombatTypes.Entity): string?
	return entity.Equipped.RaceId
end

function RaceService:SyncRunBus(): ()
	ensureRunBusBridge()
end

function RaceService:RemoveRace(entity: CombatTypes.Entity): boolean
	local binding = _bindingsByEntity[entity.Id]
	if binding == nil then
		if entity.Equipped.RaceId == nil then
			return false
		end
		entity.Equipped.RaceId = nil
		return true
	end

	disconnectList(binding.Handles)
	entity.Stats:RemoveBySource(getRaceModSource(binding.RaceId))
	_bindingsByEntity[entity.Id] = nil
	entity.Equipped.RaceId = nil

	EntityManager:SyncDerivedStats(entity)

	PresentationBus:Emit("RaceRemoved", {
		EntityId = entity.Id,
		RaceId = binding.RaceId,
	})

	return true
end

function RaceService:ApplyRace(entity: CombatTypes.Entity, raceId: string): (boolean, string?)
	local raceDef = getRaceDef(raceId)
	if raceDef == nil then
		return false, "UnknownRace"
	end

	if _bindingsByEntity[entity.Id] ~= nil then
		RaceService:RemoveRace(entity)
	end

	ensureRunBusBridge()

	local sourceTag = getRaceModSource(raceId)
	for statName, bonusValue in pairs(raceDef.StatBonuses) do
		entity.Stats:AddModifier({
			Id = string.format("Race_%s_%s", raceId, statName),
			Stat = statName,
			Layer = "Flat",
			Value = bonusValue,
			Source = sourceTag,
		})
	end

	EntityManager:SyncDerivedStats(entity)

	entity.Equipped.RaceId = raceId

	local handles: { CombatTypes.DisconnectHandle } = {}
	if raceDef.Bind ~= nil then
		local api = Services:GetCombatAPI()
		handles = raceDef.Bind(entity, api)
	end

	_bindingsByEntity[entity.Id] = {
		RaceId = raceId,
		Entity = entity,
		Handles = handles,
	}

	-- Re-sync derived stats so any modifiers added inside RaceDef.Bind (e.g. MaxHP conversion) take effect immediately.
	EntityManager:SyncDerivedStats(entity)

	PresentationBus:Emit("RaceApplied", {
		EntityId = entity.Id,
		RaceId = raceId,
		VfxKey = if raceDef.Presentation ~= nil then raceDef.Presentation.VfxKey else nil,
		SfxKey = if raceDef.Presentation ~= nil then raceDef.Presentation.SfxKey else nil,
	})

	return true, nil
end

function RaceService:ClearEntity(entity: CombatTypes.Entity): ()
	RaceService:RemoveRace(entity)
end

function RaceService:Reset(): ()
	for _, binding in pairs(_bindingsByEntity) do
		disconnectList(binding.Handles)
	end
	table.clear(_bindingsByEntity)

	disconnectList(_runBusHandles)
	table.clear(_runBusHandles)
	_attachedRunBus = nil
end

return RaceService
