--!strict

-- ClassService: applies Class BaseStats, tracks each entity's NativeScrollPool,
-- binds EventBus macro rule-breakers (zero weapon locks, zero hardcoded defenses),
-- and disconnects all handles cleanly on class swap or entity cleanup.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

type ClassBinding = {
	ClassId: string,
	Handles: { CombatTypes.DisconnectHandle },
	PreviousBases: { [string]: number },
	NativeScrollPool: { string },
}

local _bindingsByEntity: { [string]: ClassBinding } = {}

local function getClassDef(classId: string): ContentTypes.ClassDef?
	if ContentRegistry:GetCategory(classId) ~= "Classes" then
		return nil
	end
	return ContentRegistry:GetById(classId) :: ContentTypes.ClassDef?
end

local function disconnectList(handles: { CombatTypes.DisconnectHandle }): ()
	for _, handle in ipairs(handles) do
		handle:Disconnect()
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

local function buildNativeScrollPool(classDef: ContentTypes.ClassDef): { string }
	local pool: { string } = { classDef.Id }
	if classDef.ScrollPoolTags ~= nil then
		for _, tag in ipairs(classDef.ScrollPoolTags) do
			if not containsString(pool, tag) then
				table.insert(pool, tag)
			end
		end
	end
	return pool
end

local function getClassModSource(classId: string): string
	return "Class:" .. classId
end

local ClassService = {}

function ClassService:GetClassId(entity: CombatTypes.Entity): string?
	return entity.Equipped.ClassId
end

function ClassService:GetNativeScrollPool(entity: CombatTypes.Entity): { string }
	local binding = _bindingsByEntity[entity.Id]
	if binding ~= nil then
		return table.clone(binding.NativeScrollPool)
	end
	if entity.Equipped.ClassId ~= nil then
		return { entity.Equipped.ClassId }
	end
	return {}
end

function ClassService:IsScrollNative(entity: CombatTypes.Entity, scrollId: string): boolean
	if ContentRegistry:GetCategory(scrollId) ~= "Scrolls" then
		return false
	end
	local scrollDef = ContentRegistry:GetById(scrollId) :: ContentTypes.ScrollDef?
	if scrollDef == nil then
		return false
	end
	if #scrollDef.ClassPool == 0 then
		return true
	end

	local nativePool = ClassService:GetNativeScrollPool(entity)
	for _, classPoolId in ipairs(scrollDef.ClassPool) do
		if containsString(nativePool, classPoolId) then
			return true
		end
	end
	return false
end

function ClassService:RemoveClass(entity: CombatTypes.Entity): boolean
	local binding = _bindingsByEntity[entity.Id]
	if binding == nil then
		if entity.Equipped.ClassId == nil then
			return false
		end
		entity.Equipped.ClassId = nil
		return true
	end

	disconnectList(binding.Handles)
	entity.Stats:RemoveBySource(getClassModSource(binding.ClassId))

	for statName, previousBase in pairs(binding.PreviousBases) do
		entity.Stats:SetBase(statName, previousBase)
	end

	_bindingsByEntity[entity.Id] = nil
	entity.Equipped.ClassId = nil

	EntityManager:SyncDerivedStats(entity)

	PresentationBus:Emit("ClassRemoved", {
		EntityId = entity.Id,
		ClassId = binding.ClassId,
	})

	return true
end

function ClassService:ApplyClass(entity: CombatTypes.Entity, classId: string): (boolean, string?)
	local classDef = getClassDef(classId)
	if classDef == nil then
		return false, "UnknownClass"
	end

	if _bindingsByEntity[entity.Id] ~= nil then
		ClassService:RemoveClass(entity)
	end

	local wasFullHP = entity.HP >= entity.MaxHP
	local wasFullMana = entity.Mana >= entity.MaxMana
	local wasFullPoise = entity.Poise >= entity.MaxPoise

	local previousBases: { [string]: number } = {}
	for statName, baseValue in pairs(classDef.BaseStats) do
		previousBases[statName] = entity.Stats:GetBase(statName)
		entity.Stats:SetBase(statName, baseValue)
	end

	EntityManager:SyncDerivedStats(entity)

	if wasFullHP then
		entity.HP = entity.MaxHP
	end
	if wasFullMana then
		entity.Mana = entity.MaxMana
	end
	if wasFullPoise then
		entity.Poise = entity.MaxPoise
	end

	entity.Equipped.ClassId = classId

	local handles: { CombatTypes.DisconnectHandle } = {}
	if classDef.Bind ~= nil then
		local api = Services:GetCombatAPI()
		handles = classDef.Bind(entity, api)
	end

	_bindingsByEntity[entity.Id] = {
		ClassId = classId,
		Handles = handles,
		PreviousBases = previousBases,
		NativeScrollPool = buildNativeScrollPool(classDef),
	}

	EntityManager:SyncDerivedStats(entity)

	PresentationBus:Emit("ClassApplied", {
		EntityId = entity.Id,
		ClassId = classId,
		VfxKey = if classDef.Presentation ~= nil then classDef.Presentation.VfxKey else nil,
		SfxKey = if classDef.Presentation ~= nil then classDef.Presentation.SfxKey else nil,
	})

	return true, nil
end

function ClassService:ClearEntity(entity: CombatTypes.Entity): ()
	ClassService:RemoveClass(entity)
end

function ClassService:Reset(): ()
	for _, binding in pairs(_bindingsByEntity) do
		disconnectList(binding.Handles)
	end
	table.clear(_bindingsByEntity)
end

return ClassService
