--!strict

-- Lobby PartyService:
-- Manages party creation, Host LobbyConfig (ActId, EnabledPackIds, Mix* toggles, MaxPlayers, Difficulty),
-- Host DLC ownership validation via PackService:ValidateHostPacks (guests may play Host-enabled DLC packs
-- without owning them), Join/Leave/Disband, ready states, and verified member PlayerLoadouts.

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local DataService = require(ServerScriptService.Shared.DataService)
local PackService = require(ServerScriptService.Shared.PackService)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

local LoadoutService = require(script.Parent.LoadoutService)

export type PlayerRef = ProfileTypes.PlayerRef
export type PlayerLoadout = RunTypes.PlayerLoadout
export type LobbyConfig = RunTypes.LobbyConfig

export type PartyMember = {
	Player: PlayerRef,
	UserId: number,
	Name: string,
	IsHost: boolean,
	IsReady: boolean,
	Loadout: PlayerLoadout,
	JoinedAt: number,
}

export type PartyState = {
	PartyId: string,
	HostUserId: number,
	Config: LobbyConfig,
	Members: { [number]: PartyMember },
	MemberOrder: { number },
	CreatedAt: number,
	IsLaunching: boolean,
}

export type LobbyConfigPatch = {
	ActId: string?,
	EnabledPackIds: { string }?,
	MixMonsters: boolean?,
	MixWeapons: boolean?,
	MixEncounters: boolean?,
	MaxPlayers: number?,
	Difficulty: number?,
}

local DEFAULT_MAX_PLAYERS = 4
local MIN_MAX_PLAYERS = 1
local HARD_MAX_PLAYERS = 8
local DEFAULT_DIFFICULTY = 1

local _parties: { [string]: PartyState } = {}
local _partyIdByUserId: { [number]: string } = {}
local _partySeq = 0

local function generatePartyId(): string
	_partySeq += 1
	local ok, guid = pcall(function()
		return HttpService:GenerateGUID(false)
	end)
	if ok and typeof(guid) == "string" and guid ~= "" then
		return "Party_" .. guid
	end
	return string.format("Party_%d_%d", os.time(), _partySeq)
end

local function resolvePlayerName(playerRef: PlayerRef): string
	local name = playerRef.Name
	if typeof(name) == "string" and name ~= "" then
		return name
	end
	return "User_" .. tostring(playerRef.UserId)
end

local function containsString(list: { string }, target: string): boolean
	for _, value in ipairs(list) do
		if value == target then
			return true
		end
	end
	return false
end

local function stringArraysEqual(a: { string }, b: { string }): boolean
	if #a ~= #b then
		return false
	end
	for i = 1, #a do
		if a[i] ~= b[i] then
			return false
		end
	end
	return true
end

local function cloneLoadout(loadout: PlayerLoadout): PlayerLoadout
	return {
		ClassId = loadout.ClassId,
		RaceId = loadout.RaceId,
		StarterWeaponId = loadout.StarterWeaponId,
	}
end

local function cloneLobbyConfig(config: LobbyConfig): LobbyConfig
	return {
		ActId = config.ActId,
		EnabledPackIds = table.clone(config.EnabledPackIds),
		MixMonsters = config.MixMonsters,
		MixWeapons = config.MixWeapons,
		MixEncounters = config.MixEncounters,
		MaxPlayers = config.MaxPlayers,
		Difficulty = config.Difficulty,
	}
end

local function buildDefaultConfig(): LobbyConfig
	return {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base },
		MixMonsters = false,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = DEFAULT_MAX_PLAYERS,
		Difficulty = DEFAULT_DIFFICULTY,
	}
end

local function mergeConfigPatch(base: LobbyConfig, patch: LobbyConfigPatch?): LobbyConfig
	local merged = cloneLobbyConfig(base)
	if patch == nil then
		return merged
	end

	if patch.ActId ~= nil then
		merged.ActId = patch.ActId
	end
	if patch.EnabledPackIds ~= nil then
		merged.EnabledPackIds = table.clone(patch.EnabledPackIds)
	end
	if patch.MixMonsters ~= nil then
		merged.MixMonsters = patch.MixMonsters
	end
	if patch.MixWeapons ~= nil then
		merged.MixWeapons = patch.MixWeapons
	end
	if patch.MixEncounters ~= nil then
		merged.MixEncounters = patch.MixEncounters
	end
	if patch.MaxPlayers ~= nil then
		merged.MaxPlayers = patch.MaxPlayers
	end
	if patch.Difficulty ~= nil then
		merged.Difficulty = patch.Difficulty
	end

	return merged
end

local function isFiniteIntInRange(value: unknown, minVal: number, maxVal: number): boolean
	if typeof(value) ~= "number" then
		return false
	end
	local num = value :: number
	return num == num
		and math.abs(num) ~= math.huge
		and num == math.floor(num)
		and num >= minVal
		and num <= maxVal
end

local function validateConfigForHost(
	host: PlayerRef,
	config: LobbyConfig,
	currentMemberCount: number
): (boolean, string?, { string }?)
	if typeof(config.MixMonsters) ~= "boolean" then
		return false, "InvalidMixMonsters", nil
	end
	if typeof(config.MixWeapons) ~= "boolean" then
		return false, "InvalidMixWeapons", nil
	end
	if typeof(config.MixEncounters) ~= "boolean" then
		return false, "InvalidMixEncounters", nil
	end
	if not isFiniteIntInRange(config.MaxPlayers, MIN_MAX_PLAYERS, HARD_MAX_PLAYERS) then
		return false, "InvalidMaxPlayers", nil
	end
	if config.MaxPlayers < currentMemberCount then
		return false, "MaxPlayersBelowMemberCount", nil
	end
	if config.Difficulty ~= nil then
		local diff = config.Difficulty
		if typeof(diff) ~= "number" or diff ~= diff or math.abs(diff) == math.huge or diff < 1 then
			return false, "InvalidDifficulty", nil
		end
	end

	if typeof(config.EnabledPackIds) ~= "table" then
		return false, "InvalidEnabledPackIds", nil
	end

	for _, rawPackId in ipairs(config.EnabledPackIds) do
		if typeof(rawPackId) ~= "string" or rawPackId == "" then
			return false, "InvalidPackId", nil
		end
	end

	-- Validate Host DLC ownership via PackService:ValidateHostPacks.
	local validatedPacks = PackService:ValidateHostPacks(host, config.EnabledPackIds)
	for _, requestedPackId in ipairs(config.EnabledPackIds) do
		if not containsString(validatedPacks, requestedPackId) then
			return false, "HostDoesNotOwnPack:" .. requestedPackId, validatedPacks
		end
	end

	if typeof(config.ActId) ~= "string" or config.ActId == "" then
		return false, "InvalidActId", validatedPacks
	end
	local rawActDef = ContentRegistry:GetById(config.ActId)
	local actCategory = ContentRegistry:GetCategory(config.ActId)
	if rawActDef == nil or actCategory ~= "Acts" then
		return false, "UnknownActId", validatedPacks
	end
	local actDef = rawActDef :: ContentTypes.ActDef

	local actPackId = ContentRegistry:GetPackId(actDef.Id) or ContentIds.Packs.Base
	if not containsString(validatedPacks, actPackId) then
		return false, "ActPackNotEnabled", validatedPacks
	end

	local unlockMethod = actDef.Unlock.Method
	if unlockMethod == "Shards" or unlockMethod == "Achievement" then
		local hostProfile = DataService:GetProfile(host)
		if hostProfile == nil or hostProfile.UnlockedIds[actDef.Id] ~= true then
			return false, "ActLocked", validatedPacks
		end
	end

	return true, nil, validatedPacks
end

local function gameplayConfigChanged(before: LobbyConfig, after: LobbyConfig): boolean
	if before.ActId ~= after.ActId then
		return true
	end
	if before.MixMonsters ~= after.MixMonsters then
		return true
	end
	if before.MixWeapons ~= after.MixWeapons then
		return true
	end
	if before.MixEncounters ~= after.MixEncounters then
		return true
	end
	if before.Difficulty ~= after.Difficulty then
		return true
	end
	if not stringArraysEqual(before.EnabledPackIds, after.EnabledPackIds) then
		return true
	end
	return false
end

local function removePartyInternal(party: PartyState): ()
	for _, userId in ipairs(party.MemberOrder) do
		if _partyIdByUserId[userId] == party.PartyId then
			_partyIdByUserId[userId] = nil
		end
	end
	_parties[party.PartyId] = nil
end

local PartyService = {}

function PartyService:CreateParty(
	host: PlayerRef,
	initialConfig: LobbyConfigPatch?
): (PartyState?, string?)
	if typeof(host.UserId) ~= "number" or host.UserId == 0 then
		return nil, "InvalidHostUserId"
	end
	if _partyIdByUserId[host.UserId] ~= nil then
		return nil, "AlreadyInParty"
	end

	local hostLoadout, loadoutErr = LoadoutService:GetValidatedLoadout(host)
	if hostLoadout == nil then
		return nil, loadoutErr or "InvalidHostLoadout"
	end

	local candidateConfig = mergeConfigPatch(buildDefaultConfig(), initialConfig)
	local configValid, configErr, validatedPacks = validateConfigForHost(host, candidateConfig, 1)
	if not configValid or validatedPacks == nil then
		return nil, configErr or "InvalidPartyConfig"
	end
	candidateConfig.EnabledPackIds = validatedPacks

	local partyId = generatePartyId()
	local now = os.time()
	local hostMember: PartyMember = {
		Player = host,
		UserId = host.UserId,
		Name = resolvePlayerName(host),
		IsHost = true,
		IsReady = false,
		Loadout = cloneLoadout(hostLoadout),
		JoinedAt = now,
	}

	local party: PartyState = {
		PartyId = partyId,
		HostUserId = host.UserId,
		Config = candidateConfig,
		Members = {
			[host.UserId] = hostMember,
		},
		MemberOrder = { host.UserId },
		CreatedAt = now,
		IsLaunching = false,
	}

	_parties[partyId] = party
	_partyIdByUserId[host.UserId] = partyId

	PresentationBus:Emit("LobbyPartyCreated", {
		PartyId = partyId,
		HostUserId = host.UserId,
		ActId = party.Config.ActId,
		EnabledPackIds = table.clone(party.Config.EnabledPackIds),
		MaxPlayers = party.Config.MaxPlayers,
		SfxKey = "UI_Party_Create",
	})

	return party, nil
end

function PartyService:GetParty(partyId: string): PartyState?
	return _parties[partyId]
end

function PartyService:GetPartyForPlayer(playerRef: PlayerRef): PartyState?
	local partyId = _partyIdByUserId[playerRef.UserId]
	if partyId == nil then
		return nil
	end
	return _parties[partyId]
end

function PartyService:GetMemberPlayers(partyId: string): { PlayerRef }
	local party = _parties[partyId]
	if party == nil then
		return {}
	end
	local players: { PlayerRef } = {}
	for _, userId in ipairs(party.MemberOrder) do
		local member = party.Members[userId]
		if member ~= nil then
			table.insert(players, member.Player)
		end
	end
	return players
end

function PartyService:UpdateConfig(
	partyId: string,
	actor: PlayerRef,
	patch: LobbyConfigPatch
): (boolean, string?)
	local party = _parties[partyId]
	if party == nil then
		return false, "PartyNotFound"
	end
	if party.IsLaunching then
		return false, "PartyLaunching"
	end
	if actor.UserId ~= party.HostUserId then
		return false, "OnlyHostCanConfigure"
	end

	local candidateConfig = mergeConfigPatch(party.Config, patch)
	local configValid, configErr, validatedPacks = validateConfigForHost(actor, candidateConfig, #party.MemberOrder)
	if not configValid or validatedPacks == nil then
		return false, configErr or "InvalidPartyConfig"
	end
	candidateConfig.EnabledPackIds = validatedPacks

	local shouldResetReady = gameplayConfigChanged(party.Config, candidateConfig)
	party.Config = candidateConfig

	if shouldResetReady then
		for _, userId in ipairs(party.MemberOrder) do
			local member = party.Members[userId]
			if member ~= nil then
				member.IsReady = false
			end
		end
	end

	PresentationBus:Emit("LobbyPartyConfigUpdated", {
		PartyId = partyId,
		HostUserId = party.HostUserId,
		ActId = party.Config.ActId,
		EnabledPackIds = table.clone(party.Config.EnabledPackIds),
		MixMonsters = party.Config.MixMonsters,
		MixWeapons = party.Config.MixWeapons,
		MixEncounters = party.Config.MixEncounters,
		MaxPlayers = party.Config.MaxPlayers,
		Difficulty = party.Config.Difficulty,
		ReadyReset = shouldResetReady,
		SfxKey = "UI_Party_ConfigChanged",
	})

	return true, nil
end

function PartyService:SanitizeHostPacks(partyId: string): { string }?
	local party = _parties[partyId]
	if party == nil then
		return nil
	end
	local hostMember = party.Members[party.HostUserId]
	if hostMember == nil then
		return nil
	end

	local validatedPacks = PackService:ValidateHostPacks(hostMember.Player, party.Config.EnabledPackIds)
	party.Config.EnabledPackIds = validatedPacks

	-- If the selected Act belongs to a stripped DLC pack, fall back to Base Act1_Forest.
	local actPackId = ContentRegistry:GetPackId(party.Config.ActId) or ContentIds.Packs.Base
	if not containsString(validatedPacks, actPackId) then
		party.Config.ActId = ContentIds.Acts.Act1_Forest
	end

	return table.clone(validatedPacks)
end

function PartyService:JoinParty(partyId: string, playerRef: PlayerRef): (boolean, string?)
	local party = _parties[partyId]
	if party == nil then
		return false, "PartyNotFound"
	end
	if party.IsLaunching then
		return false, "PartyLaunching"
	end
	if typeof(playerRef.UserId) ~= "number" or playerRef.UserId == 0 then
		return false, "InvalidUserId"
	end
	if _partyIdByUserId[playerRef.UserId] ~= nil then
		return false, "AlreadyInParty"
	end
	if #party.MemberOrder >= party.Config.MaxPlayers then
		return false, "PartyFull"
	end

	-- Guests do NOT need to own Host-enabled DLC packs, only have a valid personal loadout.
	local loadout, loadoutErr = LoadoutService:GetValidatedLoadout(playerRef)
	if loadout == nil then
		return false, loadoutErr or "InvalidLoadout"
	end

	local member: PartyMember = {
		Player = playerRef,
		UserId = playerRef.UserId,
		Name = resolvePlayerName(playerRef),
		IsHost = false,
		IsReady = false,
		Loadout = cloneLoadout(loadout),
		JoinedAt = os.time(),
	}

	party.Members[playerRef.UserId] = member
	table.insert(party.MemberOrder, playerRef.UserId)
	_partyIdByUserId[playerRef.UserId] = partyId

	PresentationBus:Emit("LobbyPartyMemberJoined", {
		PartyId = partyId,
		UserId = playerRef.UserId,
		MemberCount = #party.MemberOrder,
		MaxPlayers = party.Config.MaxPlayers,
		SfxKey = "UI_Party_Join",
	})

	return true, nil
end

function PartyService:DisbandParty(
	partyId: string,
	actor: PlayerRef?,
	force: boolean?
): (boolean, string?)
	local party = _parties[partyId]
	if party == nil then
		return false, "PartyNotFound"
	end
	if party.IsLaunching and force ~= true then
		return false, "PartyLaunching"
	end
	if actor ~= nil and actor.UserId ~= party.HostUserId then
		return false, "OnlyHostCanDisband"
	end

	local formerMembers = table.clone(party.MemberOrder)
	removePartyInternal(party)

	PresentationBus:Emit("LobbyPartyDisbanded", {
		PartyId = partyId,
		HostUserId = party.HostUserId,
		FormerMemberUserIds = formerMembers,
		SfxKey = "UI_Party_Disband",
	})

	return true, nil
end

function PartyService:LeaveParty(
	partyId: string,
	playerRef: PlayerRef,
	force: boolean?
): (boolean, string?)
	local party = _parties[partyId]
	if party == nil then
		return false, "PartyNotFound"
	end
	if party.IsLaunching and force ~= true then
		return false, "PartyLaunching"
	end
	if party.Members[playerRef.UserId] == nil then
		return false, "NotInParty"
	end

	-- Host leaving disbands the party cleanly so Host-owned DLC packs are never silently orphaned.
	if playerRef.UserId == party.HostUserId then
		return self:DisbandParty(partyId, playerRef, force)
	end

	party.Members[playerRef.UserId] = nil
	for i = #party.MemberOrder, 1, -1 do
		if party.MemberOrder[i] == playerRef.UserId then
			table.remove(party.MemberOrder, i)
			break
		end
	end
	if _partyIdByUserId[playerRef.UserId] == partyId then
		_partyIdByUserId[playerRef.UserId] = nil
	end

	PresentationBus:Emit("LobbyPartyMemberLeft", {
		PartyId = partyId,
		UserId = playerRef.UserId,
		MemberCount = #party.MemberOrder,
		SfxKey = "UI_Party_Leave",
	})

	return true, nil
end

function PartyService:LeaveCurrentParty(playerRef: PlayerRef, force: boolean?): (boolean, string?)
	local partyId = _partyIdByUserId[playerRef.UserId]
	if partyId == nil then
		return false, "NotInParty"
	end
	return self:LeaveParty(partyId, playerRef, force)
end

function PartyService:SetReady(
	partyId: string,
	playerRef: PlayerRef,
	isReady: boolean
): (boolean, string?)
	local party = _parties[partyId]
	if party == nil then
		return false, "PartyNotFound"
	end
	if party.IsLaunching then
		return false, "PartyLaunching"
	end
	local member = party.Members[playerRef.UserId]
	if member == nil then
		return false, "NotInParty"
	end

	if isReady then
		local loadout, loadoutErr = LoadoutService:GetValidatedLoadout(playerRef)
		if loadout == nil then
			return false, loadoutErr or "InvalidLoadout"
		end
		member.Loadout = cloneLoadout(loadout)
	end

	member.IsReady = isReady

	PresentationBus:Emit("LobbyPartyReadyChanged", {
		PartyId = partyId,
		UserId = playerRef.UserId,
		IsReady = isReady,
		SfxKey = if isReady then "UI_Party_Ready" else "UI_Party_Unready",
	})

	return true, nil
end

function PartyService:SetMemberLoadout(
	partyId: string,
	playerRef: PlayerRef,
	loadout: PlayerLoadout
): (boolean, PlayerLoadout?, string?)
	local party = _parties[partyId]
	if party == nil then
		return false, nil, "PartyNotFound"
	end
	if party.IsLaunching then
		return false, nil, "PartyLaunching"
	end
	local member = party.Members[playerRef.UserId]
	if member == nil then
		return false, nil, "NotInParty"
	end

	local ok, savedLoadout, err = LoadoutService:SetLoadout(playerRef, loadout)
	if not ok or savedLoadout == nil then
		return false, nil, err or "InvalidLoadout"
	end

	member.Loadout = cloneLoadout(savedLoadout)
	return true, cloneLoadout(savedLoadout), nil
end

function PartyService:SyncMemberLoadout(
	partyId: string,
	playerRef: PlayerRef
): (boolean, PlayerLoadout?, string?)
	local party = _parties[partyId]
	if party == nil then
		return false, nil, "PartyNotFound"
	end
	local member = party.Members[playerRef.UserId]
	if member == nil then
		return false, nil, "NotInParty"
	end

	local loadout, err = LoadoutService:GetValidatedLoadout(playerRef)
	if loadout == nil then
		return false, nil, err or "InvalidLoadout"
	end

	member.Loadout = cloneLoadout(loadout)
	return true, cloneLoadout(loadout), nil
end

function PartyService:AreAllMembersReady(partyId: string): boolean
	local party = _parties[partyId]
	if party == nil or #party.MemberOrder == 0 then
		return false
	end
	for _, userId in ipairs(party.MemberOrder) do
		local member = party.Members[userId]
		if member == nil or not member.IsReady then
			return false
		end
	end
	return true
end

function PartyService:ValidatePartyConfig(partyId: string): (boolean, string?)
	local party = _parties[partyId]
	if party == nil then
		return false, "PartyNotFound"
	end
	local hostMember = party.Members[party.HostUserId]
	if hostMember == nil then
		return false, "HostMissing"
	end
	local valid, err = validateConfigForHost(hostMember.Player, party.Config, #party.MemberOrder)
	return valid, err
end

function PartyService:ValidatePartyForLaunch(
	partyId: string
): (boolean, string?, { [string]: PlayerLoadout }?)
	local party = _parties[partyId]
	if party == nil then
		return false, "PartyNotFound", nil
	end
	if party.IsLaunching then
		return false, "PartyAlreadyLaunching", nil
	end
	if #party.MemberOrder == 0 then
		return false, "EmptyParty", nil
	end
	if #party.MemberOrder > party.Config.MaxPlayers then
		return false, "PartyExceedsMaxPlayers", nil
	end

	local hostMember = party.Members[party.HostUserId]
	if hostMember == nil then
		return false, "HostMissing", nil
	end

	local configValid, configErr, validatedPacks =
		validateConfigForHost(hostMember.Player, party.Config, #party.MemberOrder)
	if not configValid or validatedPacks == nil then
		return false, configErr or "InvalidPartyConfig", nil
	end
	party.Config.EnabledPackIds = validatedPacks

	-- Re-verify readiness and personal loadouts for every member in deterministic order.
	-- Keys are strictly tostring(userId) for DataStore/JSON safety (Hard Rule 5).
	local verifiedLoadouts: { [string]: PlayerLoadout } = {}
	for _, userId in ipairs(party.MemberOrder) do
		local member = party.Members[userId]
		if member == nil then
			return false, "CorruptedMemberEntry", nil
		end
		if not member.IsReady then
			return false, "NotAllMembersReady", nil
		end

		local loadout, loadoutErr = LoadoutService:GetValidatedLoadout(member.Player)
		if loadout == nil then
			return false,
				string.format("InvalidLoadoutForUser_%d:%s", userId, tostring(loadoutErr or "InvalidLoadout")),
				nil
		end
		member.Loadout = cloneLoadout(loadout)
		verifiedLoadouts[tostring(userId)] = cloneLoadout(loadout)
	end

	return true, nil, verifiedLoadouts
end

function PartyService:SetLaunching(partyId: string, isLaunching: boolean): boolean
	local party = _parties[partyId]
	if party == nil then
		return false
	end
	party.IsLaunching = isLaunching
	return true
end

function PartyService:RemovePartyAfterLaunch(partyId: string): ()
	local party = _parties[partyId]
	if party == nil then
		return
	end
	removePartyInternal(party)
end

function PartyService:ResetForTests(): ()
	table.clear(_parties)
	table.clear(_partyIdByUserId)
	_partySeq = 0
end

return PartyService
