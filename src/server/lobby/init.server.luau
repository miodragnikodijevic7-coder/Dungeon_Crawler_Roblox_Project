--!strict

-- Lobby Place server bootstrap.
-- Initializes ContentRegistry, DataService player join/leave + PackService:ReconcilePendingUnlocks,
-- LoadoutService, MetaShopService, PartyService, TeleportHandoffController,
-- and Lobby Remotes (LobbyAction, LoadoutAction, MetaShopAction, LobbyStateSync).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local DataService = require(ServerScriptService.Shared.DataService)
local PackService = require(ServerScriptService.Shared.PackService)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

local LoadoutService = require(script.LoadoutService)
local MetaShopService = require(script.MetaShopService)
local PartyService = require(script.PartyService)
local TeleportHandoffController = require(script.TeleportHandoffController)

-- 1. Bootstrap shared content registry and Lobby RemoteEvents.
ContentRegistry:Init()
local lobbyRemotes = Remotes.EnsureLobbyRemotes()

type SerializedPartyMember = {
	UserId: number,
	Name: string,
	IsHost: boolean,
	IsReady: boolean,
	Loadout: RunTypes.PlayerLoadout,
}

type SerializedPartySnapshot = {
	PartyId: string,
	HostUserId: number,
	Config: RunTypes.LobbyConfig,
	Members: { SerializedPartyMember },
	IsLaunching: boolean,
}

type ActionFeedback = {
	Channel: string,
	Action: string,
	Ok: boolean,
	Error: string?,
}

local VALID_SHOP_CATEGORIES: { [string]: ContentTypes.ContentCategory } = {
	Weapons = "Weapons",
	Runes = "Runes",
	Scrolls = "Scrolls",
	Classes = "Classes",
	Races = "Races",
	Monsters = "Monsters",
	Events = "Events",
	Puzzles = "Puzzles",
	Acts = "Acts",
}

local function serializeParty(party: PartyService.PartyState?): SerializedPartySnapshot?
	if party == nil then
		return nil
	end

	local members: { SerializedPartyMember } = {}
	for _, userId in ipairs(party.MemberOrder) do
		local member = party.Members[userId]
		if member ~= nil then
			table.insert(members, {
				UserId = member.UserId,
				Name = member.Name,
				IsHost = member.IsHost,
				IsReady = member.IsReady,
				Loadout = {
					ClassId = member.Loadout.ClassId,
					RaceId = member.Loadout.RaceId,
					StarterWeaponId = member.Loadout.StarterWeaponId,
				},
			})
		end
	end

	return {
		PartyId = party.PartyId,
		HostUserId = party.HostUserId,
		Config = {
			ActId = party.Config.ActId,
			EnabledPackIds = table.clone(party.Config.EnabledPackIds),
			MixMonsters = party.Config.MixMonsters,
			MixWeapons = party.Config.MixWeapons,
			MixEncounters = party.Config.MixEncounters,
			MaxPlayers = party.Config.MaxPlayers,
			Difficulty = party.Config.Difficulty,
		},
		Members = members,
		IsLaunching = party.IsLaunching,
	}
end

local function syncPlayerState(
	player: Player,
	feedback: ActionFeedback?,
	catalogOverride: { MetaShopService.MetaShopCatalogEntry }?
): ()
	if player.Parent ~= Players then
		return
	end

	local profile = DataService:GetProfile(player)
	local party = PartyService:GetPartyForPlayer(player)

	local profileSnapshot: { [string]: unknown }? = nil
	if profile ~= nil then
		local unlockedCopy: { [string]: boolean } = {}
		for id, flag in pairs(profile.UnlockedIds) do
			unlockedCopy[id] = flag
		end
		profileSnapshot = {
			AetherShards = profile.AetherShards,
			UnlockedIds = unlockedCopy,
			SavedLoadout = {
				ClassId = profile.SavedLoadout.ClassId,
				RaceId = profile.SavedLoadout.RaceId,
				StarterWeaponId = profile.SavedLoadout.StarterWeaponId,
			},
			Stats = table.clone(profile.Stats),
		}
	end

	lobbyRemotes.LobbyStateSync:FireClient(player, {
		Profile = profileSnapshot,
		Party = serializeParty(party),
		Catalog = catalogOverride,
		Feedback = feedback,
	})
end

local function syncPartyPlayers(memberRefs: { ProfileTypes.PlayerRef }, feedback: ActionFeedback?): ()
	for _, memberRef in ipairs(memberRefs) do
		if typeof(memberRef) == "Instance" and memberRef:IsA("Player") then
			syncPlayerState(memberRef, feedback, nil)
		end
	end
end

local function parseLobbyConfigPatch(raw: unknown): PartyService.LobbyConfigPatch?
	if typeof(raw) ~= "table" then
		return nil
	end
	local tbl = raw :: { [string]: unknown }
	local patch: PartyService.LobbyConfigPatch = {}

	if typeof(tbl["ActId"]) == "string" then
		patch.ActId = tbl["ActId"] :: string
	end
	if typeof(tbl["EnabledPackIds"]) == "table" then
		local packs: { string } = {}
		for _, entry in ipairs(tbl["EnabledPackIds"] :: { unknown }) do
			if typeof(entry) == "string" and entry ~= "" then
				table.insert(packs, entry)
			end
		end
		patch.EnabledPackIds = packs
	end
	if typeof(tbl["MixMonsters"]) == "boolean" then
		patch.MixMonsters = tbl["MixMonsters"] :: boolean
	end
	if typeof(tbl["MixWeapons"]) == "boolean" then
		patch.MixWeapons = tbl["MixWeapons"] :: boolean
	end
	if typeof(tbl["MixEncounters"]) == "boolean" then
		patch.MixEncounters = tbl["MixEncounters"] :: boolean
	end
	if typeof(tbl["MaxPlayers"]) == "number" then
		patch.MaxPlayers = tbl["MaxPlayers"] :: number
	end
	if typeof(tbl["Difficulty"]) == "number" then
		patch.Difficulty = tbl["Difficulty"] :: number
	end

	return patch
end

local function extractStringArg(raw: unknown, fieldName: string): string?
	if typeof(raw) == "string" and raw ~= "" then
		return raw
	end
	if typeof(raw) == "table" then
		local value = (raw :: { [string]: unknown })[fieldName]
		if typeof(value) == "string" and value ~= "" then
			return value
		end
	end
	return nil
end

-- 2. Player join / leave lifecycle (DataService session lock + PackService pending reconciliation).
local function onPlayerAdded(player: Player): ()
	local profile, loadErr = DataService:LoadProfile(player)
	if profile == nil then
		warn(string.format("[Lobby] Failed to load profile for %s (%d): %s", player.Name, player.UserId, tostring(loadErr)))
		syncPlayerState(player, {
			Channel = "System",
			Action = "LoadProfile",
			Ok = false,
			Error = loadErr or "ProfileLoadFailed",
		}, nil)
		return
	end

	local reconciled = PackService:ReconcilePendingUnlocks(player, profile)
	if #reconciled > 0 then
		PresentationBus:EmitToPlayer(player, "PendingUnlocksReconciled", {
			UserId = player.UserId,
			ReconciledIds = table.clone(reconciled),
			SfxKey = "UI_Unlock_Reconciled",
		})
	end

	syncPlayerState(player, {
		Channel = "System",
		Action = "Joined",
		Ok = true,
		Error = nil,
	}, nil)
end

local function onPlayerRemoving(player: Player): ()
	local party = PartyService:GetPartyForPlayer(player)
	local formerMembers: { ProfileTypes.PlayerRef } = if party ~= nil
		then PartyService:GetMemberPlayers(party.PartyId)
		else {}

	if party ~= nil then
		PartyService:LeaveCurrentParty(player, true)
		syncPartyPlayers(formerMembers, nil)
	end

	if DataService:HasLoadedProfile(player) then
		DataService:SaveAndRelease(player)
	end
end

Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)
for _, existingPlayer in ipairs(Players:GetPlayers()) do
	task.spawn(onPlayerAdded, existingPlayer)
end

-- 3. Wire LoadoutAction RemoteEvent.
lobbyRemotes.LoadoutAction.OnServerEvent:Connect(function(player: Player, rawAction: unknown, rawPayload: unknown)
	if typeof(rawAction) ~= "string" then
		return
	end

	local ok = false
	local err: string? = nil

	if rawAction == "SetLoadout" then
		if typeof(rawPayload) == "table" then
			local tbl = rawPayload :: { [string]: unknown }
			local classId = tbl["ClassId"]
			local raceId = tbl["RaceId"]
			local weaponId = tbl["StarterWeaponId"]
			if typeof(classId) == "string" and typeof(raceId) == "string" and typeof(weaponId) == "string" then
				local setOk, _, setErr = LoadoutService:SetLoadout(player, {
					ClassId = classId,
					RaceId = raceId,
					StarterWeaponId = weaponId,
				})
				ok = setOk
				err = setErr
			else
				err = "InvalidLoadoutPayload"
			end
		else
			err = "InvalidLoadoutPayload"
		end
	elseif rawAction == "SetClass" then
		local classId = extractStringArg(rawPayload, "ClassId")
		if classId ~= nil then
			local setOk, _, setErr = LoadoutService:SetClass(player, classId)
			ok = setOk
			err = setErr
		else
			err = "InvalidClassId"
		end
	elseif rawAction == "SetRace" then
		local raceId = extractStringArg(rawPayload, "RaceId")
		if raceId ~= nil then
			local setOk, _, setErr = LoadoutService:SetRace(player, raceId)
			ok = setOk
			err = setErr
		else
			err = "InvalidRaceId"
		end
	elseif rawAction == "SetStarterWeapon" then
		local weaponId = extractStringArg(rawPayload, "StarterWeaponId")
		if weaponId ~= nil then
			local setOk, _, setErr = LoadoutService:SetStarterWeapon(player, weaponId)
			ok = setOk
			err = setErr
		else
			err = "InvalidStarterWeaponId"
		end
	elseif rawAction == "GetLoadout" then
		local loadout, getErr = LoadoutService:GetLoadout(player)
		ok = loadout ~= nil
		err = getErr
	else
		err = "UnknownLoadoutAction"
	end

	local party = PartyService:GetPartyForPlayer(player)
	if ok and party ~= nil then
		PartyService:SyncMemberLoadout(party.PartyId, player)
		syncPartyPlayers(PartyService:GetMemberPlayers(party.PartyId), nil)
	end

	syncPlayerState(player, {
		Channel = "LoadoutAction",
		Action = rawAction,
		Ok = ok,
		Error = err,
	}, nil)
end)

-- 4. Wire MetaShopAction RemoteEvent.
lobbyRemotes.MetaShopAction.OnServerEvent:Connect(function(player: Player, rawAction: unknown, rawPayload: unknown)
	if typeof(rawAction) ~= "string" then
		return
	end

	local ok = false
	local err: string? = nil
	local catalog: { MetaShopService.MetaShopCatalogEntry }? = nil

	if rawAction == "PurchaseUnlock" then
		local contentId = extractStringArg(rawPayload, "ContentId")
		if contentId ~= nil then
			local buyOk, buyErr = MetaShopService:PurchaseUnlock(player, contentId)
			ok = buyOk
			err = buyErr
			if buyOk then
				catalog = MetaShopService:GetCatalog(player, nil)
			end
		else
			err = "InvalidContentId"
		end
	elseif rawAction == "GetCatalog" then
		local categoryStr = extractStringArg(rawPayload, "Category")
		local categoryFilter: ContentTypes.ContentCategory? = if categoryStr ~= nil
			then VALID_SHOP_CATEGORIES[categoryStr]
			else nil
		catalog = MetaShopService:GetCatalog(player, categoryFilter)
		ok = true
	else
		err = "UnknownMetaShopAction"
	end

	syncPlayerState(player, {
		Channel = "MetaShopAction",
		Action = rawAction,
		Ok = ok,
		Error = err,
	}, catalog)
end)

-- 5. Wire LobbyAction RemoteEvent (Party CRUD, Ready, Config, LaunchParty).
lobbyRemotes.LobbyAction.OnServerEvent:Connect(function(player: Player, rawAction: unknown, rawPayload: unknown)
	if typeof(rawAction) ~= "string" then
		return
	end

	local ok = false
	local err: string? = nil
	local affectedMembers: { ProfileTypes.PlayerRef } = {}

	if rawAction == "CreateParty" then
		local patch = parseLobbyConfigPatch(rawPayload)
		local party, createErr = PartyService:CreateParty(player, patch)
		ok = party ~= nil
		err = createErr
		if party ~= nil then
			affectedMembers = PartyService:GetMemberPlayers(party.PartyId)
		end
	elseif rawAction == "JoinParty" then
		local partyId = extractStringArg(rawPayload, "PartyId")
		if partyId ~= nil then
			local joinOk, joinErr = PartyService:JoinParty(partyId, player)
			ok = joinOk
			err = joinErr
			if joinOk then
				affectedMembers = PartyService:GetMemberPlayers(partyId)
			end
		else
			err = "InvalidPartyId"
		end
	elseif rawAction == "LeaveParty" then
		local party = PartyService:GetPartyForPlayer(player)
		if party ~= nil then
			affectedMembers = PartyService:GetMemberPlayers(party.PartyId)
			ok, err = PartyService:LeaveParty(party.PartyId, player)
		else
			err = "NotInParty"
		end
	elseif rawAction == "DisbandParty" then
		local party = PartyService:GetPartyForPlayer(player)
		if party ~= nil then
			affectedMembers = PartyService:GetMemberPlayers(party.PartyId)
			ok, err = PartyService:DisbandParty(party.PartyId, player)
		else
			err = "NotInParty"
		end
	elseif rawAction == "UpdateConfig" then
		local party = PartyService:GetPartyForPlayer(player)
		local patch = parseLobbyConfigPatch(rawPayload)
		if party == nil then
			err = "NotInParty"
		elseif patch == nil then
			err = "InvalidConfigPatch"
		else
			ok, err = PartyService:UpdateConfig(party.PartyId, player, patch)
			if ok then
				affectedMembers = PartyService:GetMemberPlayers(party.PartyId)
			end
		end
	elseif rawAction == "SetReady" then
		local party = PartyService:GetPartyForPlayer(player)
		local isReady: boolean? = nil
		if typeof(rawPayload) == "boolean" then
			isReady = rawPayload
		elseif typeof(rawPayload) == "table" then
			local field = (rawPayload :: { [string]: unknown })["IsReady"]
			if typeof(field) == "boolean" then
				isReady = field
			end
		end

		if party == nil then
			err = "NotInParty"
		elseif isReady == nil then
			err = "InvalidReadyState"
		else
			ok, err = PartyService:SetReady(party.PartyId, player, isReady)
			if ok then
				affectedMembers = PartyService:GetMemberPlayers(party.PartyId)
			end
		end
	elseif rawAction == "LaunchParty" then
		local party = PartyService:GetPartyForPlayer(player)
		if party == nil then
			err = "NotInParty"
		elseif party.HostUserId ~= player.UserId then
			err = "OnlyHostCanLaunch"
		else
			local seedOverride: number? = nil
			if typeof(rawPayload) == "table" then
				local rawSeed = (rawPayload :: { [string]: unknown })["Seed"]
				if typeof(rawSeed) == "number" then
					seedOverride = rawSeed
				end
			end
			affectedMembers = PartyService:GetMemberPlayers(party.PartyId)
			local launchOk, _launchResult, launchErr = TeleportHandoffController:LaunchParty(party.PartyId, seedOverride)
			ok = launchOk
			err = launchErr
		end
	elseif rawAction == "RequestSync" then
		ok = true
	else
		err = "UnknownLobbyAction"
	end

	local feedback: ActionFeedback = {
		Channel = "LobbyAction",
		Action = rawAction,
		Ok = ok,
		Error = err,
	}

	if #affectedMembers > 0 then
		syncPartyPlayers(affectedMembers, nil)
	end
	syncPlayerState(player, feedback, nil)
end)
