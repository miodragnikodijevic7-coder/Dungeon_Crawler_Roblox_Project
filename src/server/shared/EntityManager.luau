--!strict

-- Unified server-side container for Player and Monster combat entities.
-- Every entity owns its own StatCalculator container and per-entity EventBus.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EventBus = require(script.Parent.EventBus)
local StatCalculator = require(script.Parent.StatCalculator)

export type CreateEntityParams = {
	Id: string?,
	Kind: CombatTypes.EntityKind,
	Team: CombatTypes.Team,
	UserId: number?,
	Player: Player?,
	ContentId: string?,
	MaxHP: number?,
	MaxMana: number?,
	MaxPoise: number?,
	MoveSpeed: number?,
	AttackPower: number?,
	Shield: number?,
	CFrame: CFrame?,
	Equipped: CombatTypes.EquippedRefs?,
	Tags: { [string]: boolean }?,
}

export type CreateMonsterOptions = {
	Id: string?,
	Team: CombatTypes.Team?,
	MaxHP: number?,
	MaxMana: number?,
	MaxPoise: number?,
	MoveSpeed: number?,
	AttackPower: number?,
	CFrame: CFrame?,
	Tags: { [string]: boolean }?,
}

local _entitiesById: { [string]: CombatTypes.Entity } = {}
local _entitiesByUserId: { [number]: CombatTypes.Entity } = {}
local _nextEntitySeq = 0

local function generateEntityId(kind: CombatTypes.EntityKind, userId: number?): string
	_nextEntitySeq += 1
	if kind == "Player" and userId ~= nil then
		return string.format("Player_%d_%d", userId, _nextEntitySeq)
	end
	return string.format("%s_%d", kind, _nextEntitySeq)
end

local function cloneStringArray(source: { string }?): { string }
	if source == nil then
		return {}
	end
	return table.clone(source)
end

local function cloneNumberMap(source: { [string]: number }?): { [string]: number }
	local copy: { [string]: number } = {}
	if source ~= nil then
		for key, value in pairs(source) do
			copy[key] = value
		end
	end
	return copy
end

local function cloneTagMap(source: { [string]: boolean }?): { [string]: boolean }
	local copy: { [string]: boolean } = {}
	if source ~= nil then
		for key, value in pairs(source) do
			copy[key] = value
		end
	end
	return copy
end

local EntityManager = {}

function EntityManager:CreateEntity(params: CreateEntityParams): CombatTypes.Entity
	if params.UserId ~= nil then
		local existingByUser = _entitiesByUserId[params.UserId]
		if existingByUser ~= nil then
			EntityManager:RemoveEntity(existingByUser.Id)
		end
	end

	local entityId = if params.Id ~= nil and params.Id ~= ""
		then params.Id
		else generateEntityId(params.Kind, params.UserId)

	assert(_entitiesById[entityId] == nil, string.format("Duplicate Entity Id '%s'", entityId))

	local maxHP = if params.MaxHP ~= nil then params.MaxHP else CombatConstants.Defaults.MaxHP
	local maxMana = if params.MaxMana ~= nil then params.MaxMana else CombatConstants.Defaults.MaxMana
	local maxPoise = if params.MaxPoise ~= nil then params.MaxPoise else CombatConstants.Defaults.MaxPoise
	local moveSpeed = if params.MoveSpeed ~= nil then params.MoveSpeed else CombatConstants.Defaults.MoveSpeed
	local attackPower = if params.AttackPower ~= nil then params.AttackPower else CombatConstants.Defaults.AttackPower

	local equipped: CombatTypes.EquippedRefs
	if params.Equipped ~= nil then
		equipped = {
			WeaponId = params.Equipped.WeaponId,
			ClassId = params.Equipped.ClassId,
			RaceId = params.Equipped.RaceId,
			RuneIds = cloneStringArray(params.Equipped.RuneIds),
			RuneTiers = cloneNumberMap(params.Equipped.RuneTiers),
			ScrollIds = cloneStringArray(params.Equipped.ScrollIds),
			ScrollTiers = cloneNumberMap(params.Equipped.ScrollTiers),
		}
	else
		equipped = {
			WeaponId = nil :: string?,
			ClassId = nil :: string?,
			RaceId = nil :: string?,
			RuneIds = {},
			RuneTiers = {},
			ScrollIds = {},
			ScrollTiers = {},
		}
	end

	local stats = StatCalculator.new({
		MaxHP = maxHP,
		MaxMana = maxMana,
		MaxPoise = maxPoise,
		MoveSpeed = moveSpeed,
		AttackPower = attackPower,
		CooldownReduction = 0,
	})

	local resolvedMaxHP = math.max(1, stats:Get("MaxHP"))
	local resolvedMaxMana = math.max(0, stats:Get("MaxMana"))
	local resolvedMaxPoise = math.max(0, stats:Get("MaxPoise"))

	local entity: CombatTypes.Entity = {
		Id = entityId,
		Kind = params.Kind,
		Team = params.Team,
		UserId = params.UserId,
		Player = params.Player,
		ContentId = params.ContentId,
		HP = resolvedMaxHP,
		MaxHP = resolvedMaxHP,
		Shield = if params.Shield ~= nil then params.Shield else 0,
		Mana = resolvedMaxMana,
		MaxMana = resolvedMaxMana,
		Poise = resolvedMaxPoise,
		MaxPoise = resolvedMaxPoise,
		CFrame = if params.CFrame ~= nil then params.CFrame else CFrame.identity,
		CombatState = "Idle",
		LastCombatTime = 0,
		ComboStep = 0,
		LastAttackTime = 0,
		CooldownReduction = 0,
		Cooldowns = {},
		Equipped = equipped,
		Stats = stats,
		Bus = EventBus.new(),
		Tags = cloneTagMap(params.Tags),
	}

	_entitiesById[entityId] = entity
	if params.UserId ~= nil then
		_entitiesByUserId[params.UserId] = entity
	end

	return entity
end

function EntityManager:CreatePlayerEntity(
	playerRef: ProfileTypes.PlayerRef,
	loadout: RunTypes.PlayerLoadout,
	spawnCFrame: CFrame?
): CombatTypes.Entity
	local userId = playerRef.UserId
	local existing = _entitiesByUserId[userId]
	if existing ~= nil then
		EntityManager:RemoveEntity(existing.Id)
	end

	local realPlayer: Player? = if typeof(playerRef) == "Instance" and playerRef:IsA("Player")
		then playerRef
		else nil

	return EntityManager:CreateEntity({
		Kind = "Player",
		Team = "Players",
		UserId = userId,
		Player = realPlayer,
		CFrame = spawnCFrame,
		Equipped = {
			WeaponId = loadout.StarterWeaponId,
			ClassId = loadout.ClassId,
			RaceId = loadout.RaceId,
			RuneIds = {},
			RuneTiers = {},
			ScrollIds = {},
			ScrollTiers = {},
		},
	})
end

function EntityManager:SyncDerivedStats(entity: CombatTypes.Entity, now: number?): ()
	local newMaxHP = math.max(1, entity.Stats:Get("MaxHP", now))
	local newMaxMana = math.max(0, entity.Stats:Get("MaxMana", now))
	local newMaxPoise = math.max(0, entity.Stats:Get("MaxPoise", now))
	local newCDR = math.clamp(entity.Stats:Get("CooldownReduction", now), 0, 0.80)

	entity.MaxHP = newMaxHP
	entity.HP = math.min(entity.HP, newMaxHP)
	entity.MaxMana = newMaxMana
	entity.Mana = math.min(entity.Mana, newMaxMana)
	entity.MaxPoise = newMaxPoise
	entity.Poise = math.min(entity.Poise, newMaxPoise)
	entity.CooldownReduction = newCDR
end

function EntityManager:CreateMonsterEntity(monsterId: string, options: CreateMonsterOptions?): CombatTypes.Entity
	local opts = options or ({} :: CreateMonsterOptions)
	return EntityManager:CreateEntity({
		Id = opts.Id,
		Kind = "Monster",
		Team = if opts.Team ~= nil then opts.Team else "Enemies",
		ContentId = monsterId,
		MaxHP = opts.MaxHP,
		MaxMana = if opts.MaxMana ~= nil then opts.MaxMana else 0,
		MaxPoise = opts.MaxPoise,
		MoveSpeed = opts.MoveSpeed,
		AttackPower = opts.AttackPower,
		CFrame = opts.CFrame,
		Tags = opts.Tags,
	})
end

function EntityManager:GetEntity(entityId: string): CombatTypes.Entity?
	return _entitiesById[entityId]
end

function EntityManager:GetEntityByUserId(userId: number): CombatTypes.Entity?
	return _entitiesByUserId[userId]
end

function EntityManager:GetEntityByPlayer(playerRef: ProfileTypes.PlayerRef): CombatTypes.Entity?
	return _entitiesByUserId[playerRef.UserId]
end

function EntityManager:GetAllEntities(): { CombatTypes.Entity }
	local list: { CombatTypes.Entity } = {}
	for _, entity in pairs(_entitiesById) do
		table.insert(list, entity)
	end
	table.sort(list, function(a: CombatTypes.Entity, b: CombatTypes.Entity): boolean
		return a.Id < b.Id
	end)
	return list
end

function EntityManager:GetEntitiesByTeam(team: CombatTypes.Team): { CombatTypes.Entity }
	local list: { CombatTypes.Entity } = {}
	for _, entity in pairs(_entitiesById) do
		if entity.Team == team then
			table.insert(list, entity)
		end
	end
	table.sort(list, function(a: CombatTypes.Entity, b: CombatTypes.Entity): boolean
		return a.Id < b.Id
	end)
	return list
end

function EntityManager:GetLivingEntitiesByTeam(team: CombatTypes.Team): { CombatTypes.Entity }
	local list: { CombatTypes.Entity } = {}
	for _, entity in pairs(_entitiesById) do
		if entity.Team == team and entity.CombatState ~= "Dead" and entity.HP > 0 then
			table.insert(list, entity)
		end
	end
	table.sort(list, function(a: CombatTypes.Entity, b: CombatTypes.Entity): boolean
		return a.Id < b.Id
	end)
	return list
end

function EntityManager:RemoveEntity(entityId: string): boolean
	local entity = _entitiesById[entityId]
	if entity == nil then
		return false
	end

	entity.Bus:ClearAll()
	_entitiesById[entityId] = nil

	if entity.UserId ~= nil and _entitiesByUserId[entity.UserId] == entity then
		_entitiesByUserId[entity.UserId] = nil
	end

	return true
end

function EntityManager:ClearAll(): ()
	for _, entity in pairs(_entitiesById) do
		entity.Bus:ClearAll()
	end
	table.clear(_entitiesById)
	table.clear(_entitiesByUserId)
	_nextEntitySeq = 0
end

return EntityManager
