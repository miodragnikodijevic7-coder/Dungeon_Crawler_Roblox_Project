--!strict

-- RuneService: manages equipping, unequipping, tier-upgrading (Tiers 1-6 across 5 elements),
-- and deterministic EventBus/stat hook lifecycle cleanup for entity Runes.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local DEFAULT_MAX_TIER = 6

local VALID_RUNE_ELEMENTS: { [string]: boolean } = table.freeze({
	Earth = true,
	Water = true,
	Fire = true,
	Air = true,
	Spirit = true,
})

-- entityId -> runeId -> { DisconnectHandle }
local _handlesByEntity: { [string]: { [string]: { CombatTypes.DisconnectHandle } } } = {}

local function getRuneDef(runeId: string): ContentTypes.RuneDef?
	if ContentRegistry:GetCategory(runeId) ~= "Runes" then
		return nil
	end
	return ContentRegistry:GetById(runeId) :: ContentTypes.RuneDef?
end

local function resolveMaxTier(runeDef: ContentTypes.RuneDef): number
	if runeDef.MaxTier ~= nil then
		return math.clamp(math.floor(runeDef.MaxTier), 1, DEFAULT_MAX_TIER)
	end
	return DEFAULT_MAX_TIER
end

local function disconnectList(handles: { CombatTypes.DisconnectHandle }?): ()
	if handles == nil then
		return
	end
	for _, handle in ipairs(handles) do
		handle:Disconnect()
	end
end

local function removeRuneIdFromArray(list: { string }, runeId: string): ()
	for index = #list, 1, -1 do
		if list[index] == runeId then
			table.remove(list, index)
		end
	end
end

local function containsString(list: { string }, target: string): boolean
	for _, item in ipairs(list) do
		if item == target then
			return true
		end
	end
	return false
end

local function getRuneModSource(runeId: string): string
	return "Rune:" .. runeId
end

local RuneService = {}
RuneService.MaxTier = DEFAULT_MAX_TIER
RuneService.ValidElements = VALID_RUNE_ELEMENTS

function RuneService:GetMaxTier(runeId: string): number
	local runeDef = getRuneDef(runeId)
	if runeDef == nil then
		return DEFAULT_MAX_TIER
	end
	return resolveMaxTier(runeDef)
end

function RuneService:GetRuneTier(entity: CombatTypes.Entity, runeId: string): number
	return entity.Equipped.RuneTiers[runeId] or 0
end

function RuneService:HasRune(entity: CombatTypes.Entity, runeId: string): boolean
	return (entity.Equipped.RuneTiers[runeId] or 0) > 0
end

function RuneService:GetEquippedRunes(entity: CombatTypes.Entity): { string }
	return table.clone(entity.Equipped.RuneIds)
end

function RuneService:Equip(entity: CombatTypes.Entity, runeId: string, tier: number?): (boolean, string?)
	local runeDef = getRuneDef(runeId)
	if runeDef == nil then
		return false, "UnknownRune"
	end

	if not VALID_RUNE_ELEMENTS[runeDef.Element] then
		return false, "InvalidRuneElement"
	end

	local maxTier = resolveMaxTier(runeDef)
	local targetTier = if tier ~= nil then math.floor(tier) else 1
	if targetTier < 1 or targetTier > maxTier then
		return false, "InvalidTier"
	end

	-- Disconnect any prior hooks for this rune on this entity before binding.
	local entityHandles = _handlesByEntity[entity.Id]
	if entityHandles == nil then
		entityHandles = {}
		_handlesByEntity[entity.Id] = entityHandles
	end

	disconnectList(entityHandles[runeId])
	entityHandles[runeId] = nil
	entity.Stats:RemoveBySource(getRuneModSource(runeId))

	if not containsString(entity.Equipped.RuneIds, runeId) then
		table.insert(entity.Equipped.RuneIds, runeId)
	end
	entity.Equipped.RuneTiers[runeId] = targetTier

	if runeDef.Bind ~= nil then
		local api = Services:GetCombatAPI()
		local boundHandles = runeDef.Bind(entity, api, targetTier)
		entityHandles[runeId] = boundHandles
	else
		entityHandles[runeId] = {}
	end

	EntityManager:SyncDerivedStats(entity)

	PresentationBus:Emit("RuneEquipped", {
		EntityId = entity.Id,
		RuneId = runeId,
		Element = runeDef.Element,
		Tier = targetTier,
		VfxKey = if runeDef.Presentation ~= nil then runeDef.Presentation.VfxKey else nil,
		SfxKey = if runeDef.Presentation ~= nil then runeDef.Presentation.SfxKey else nil,
	})

	return true, nil
end

function RuneService:Unequip(entity: CombatTypes.Entity, runeId: string): (boolean, string?)
	local currentTier = entity.Equipped.RuneTiers[runeId]
	local entityHandles = _handlesByEntity[entity.Id]
	local hasHandles = entityHandles ~= nil and entityHandles[runeId] ~= nil

	if currentTier == nil and not hasHandles then
		return false, "RuneNotEquipped"
	end

	if entityHandles ~= nil then
		disconnectList(entityHandles[runeId])
		entityHandles[runeId] = nil
		if next(entityHandles) == nil then
			_handlesByEntity[entity.Id] = nil
		end
	end

	entity.Stats:RemoveBySource(getRuneModSource(runeId))
	removeRuneIdFromArray(entity.Equipped.RuneIds, runeId)
	entity.Equipped.RuneTiers[runeId] = nil

	EntityManager:SyncDerivedStats(entity)

	PresentationBus:Emit("RuneUnequipped", {
		EntityId = entity.Id,
		RuneId = runeId,
	})

	return true, nil
end

function RuneService:UpgradeRune(entity: CombatTypes.Entity, runeId: string): (boolean, number?, string?)
	local currentTier = entity.Equipped.RuneTiers[runeId]
	if currentTier == nil or currentTier < 1 then
		return false, nil, "RuneNotEquipped"
	end

	local runeDef = getRuneDef(runeId)
	if runeDef == nil then
		return false, nil, "UnknownRune"
	end

	local maxTier = resolveMaxTier(runeDef)
	if currentTier >= maxTier then
		return false, currentTier, "RuneAtMaxTier"
	end

	local nextTier = currentTier + 1

	local entityHandles = _handlesByEntity[entity.Id]
	if entityHandles == nil then
		entityHandles = {}
		_handlesByEntity[entity.Id] = entityHandles
	end

	-- Cleanly disconnect previous tier hooks and clear previous stat modifiers before re-binding.
	disconnectList(entityHandles[runeId])
	entityHandles[runeId] = nil
	entity.Stats:RemoveBySource(getRuneModSource(runeId))

	entity.Equipped.RuneTiers[runeId] = nextTier

	if runeDef.Bind ~= nil then
		local api = Services:GetCombatAPI()
		local boundHandles = runeDef.Bind(entity, api, nextTier)
		entityHandles[runeId] = boundHandles
	else
		entityHandles[runeId] = {}
	end

	EntityManager:SyncDerivedStats(entity)

	PresentationBus:Emit("RuneUpgraded", {
		EntityId = entity.Id,
		RuneId = runeId,
		Element = runeDef.Element,
		OldTier = currentTier,
		NewTier = nextTier,
		VfxKey = if runeDef.Presentation ~= nil then runeDef.Presentation.VfxKey else "Rune_Upgrade_Burst",
		SfxKey = if runeDef.Presentation ~= nil then runeDef.Presentation.SfxKey else "Rune_Upgrade_Chime",
	})

	return true, nextTier, nil
end

function RuneService:ClearEntity(entity: CombatTypes.Entity): ()
	local entityHandles = _handlesByEntity[entity.Id]
	if entityHandles ~= nil then
		for runeId, handles in pairs(entityHandles) do
			disconnectList(handles)
			entity.Stats:RemoveBySource(getRuneModSource(runeId))
		end
		_handlesByEntity[entity.Id] = nil
	end

	for _, runeId in ipairs(entity.Equipped.RuneIds) do
		entity.Stats:RemoveBySource(getRuneModSource(runeId))
	end

	table.clear(entity.Equipped.RuneIds)
	table.clear(entity.Equipped.RuneTiers)
	EntityManager:SyncDerivedStats(entity)
end

function RuneService:Reset(): ()
	for _, entityHandles in pairs(_handlesByEntity) do
		for _, handles in pairs(entityHandles) do
			disconnectList(handles)
		end
	end
	table.clear(_handlesByEntity)
end

return RuneService
