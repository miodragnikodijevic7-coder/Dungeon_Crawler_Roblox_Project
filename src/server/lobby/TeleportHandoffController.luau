--!strict

-- Lobby TeleportHandoffController:
-- Enforces SPEC.md Hard Rule 5 (DataStore & Teleport Safety) on party launch:
--   1. Validate party, readiness, Host DLC config, and every member's loadout.
--   2. Generate fresh TicketId + Seed and construct verified RunManifest (tostring(userId) keys).
--   3. RunHandoffService:WriteManifest(manifest) — abort cleanly on failure.
--   4. DataService:SaveAndRelease(player) for EVERY party member — abort cleanly if ANY fails.
--   5. TeleportAdapter:TeleportPartyToGame(PlaceIds.GamePlaceId, players, BuildTeleportData(manifest))
--      carrying ONLY { TicketId = manifest.TicketId }.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local PlaceIds = require(ReplicatedStorage.Shared.Config.PlaceIds)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local PartyService = require(script.Parent.PartyService)

export type PlayerRef = ProfileTypes.PlayerRef
export type PlayerLoadout = RunTypes.PlayerLoadout
export type LobbyConfig = RunTypes.LobbyConfig
export type RunManifest = RunTypes.RunManifest
export type TeleportDataPayload = RunTypes.TeleportDataPayload

export type LaunchFailureStage = "Validation" | "WriteManifest" | "SaveAndRelease" | "Teleport"

export type LaunchResult = {
	Success: boolean,
	Error: string?,
	FailedStage: LaunchFailureStage?,
	Manifest: RunManifest?,
	TicketId: string?,
	ReleasedUserIds: { number },
	RolledBackUserIds: { number }?,
	TeleportData: TeleportDataPayload?,
}

export type GenerateTicketIdFn = () -> string
export type WriteManifestFn = (manifest: RunManifest) -> (boolean, string?)
export type BuildTeleportDataFn = (manifest: RunManifest) -> TeleportDataPayload
export type SaveAndReleaseFn = (playerRef: PlayerRef) -> (boolean, string?)
export type LoadProfileFn = (playerRef: PlayerRef) -> (ProfileTypes.PlayerProfile?, string?)
export type TeleportPartyToGameFn = (
	placeId: number,
	players: { PlayerRef },
	teleportData: TeleportDataPayload
) -> (boolean, string?)

export type HandoffHooks = {
	GenerateTicketId: GenerateTicketIdFn?,
	WriteManifest: WriteManifestFn?,
	BuildTeleportData: BuildTeleportDataFn?,
	SaveAndRelease: SaveAndReleaseFn?,
	LoadProfile: LoadProfileFn?,
	TeleportPartyToGame: TeleportPartyToGameFn?,
	GamePlaceId: number?,
	NowUnix: (() -> number)?,
	GenerateSeed: (() -> number)?,
}

local _moduleHooks: HandoffHooks? = nil

local function defaultNowUnix(): number
	return os.time()
end

local function defaultGenerateSeed(): number
	return Random.new():NextInteger(1, 2147483647)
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

local function cloneMemberLoadouts(source: { [string]: PlayerLoadout }): { [string]: PlayerLoadout }
	local out: { [string]: PlayerLoadout } = {}
	for userIdKey, loadout in pairs(source) do
		out[userIdKey] = {
			ClassId = loadout.ClassId,
			RaceId = loadout.RaceId,
			StarterWeaponId = loadout.StarterWeaponId,
		}
	end
	return out
end

local function isValidStrictTeleportData(teleportData: TeleportDataPayload, expectedTicketId: string): boolean
	if typeof(teleportData) ~= "table" then
		return false
	end
	local raw = (teleportData :: unknown) :: { [string]: unknown }
	if raw.TicketId ~= expectedTicketId then
		return false
	end
	local keyCount = 0
	for key in pairs(raw) do
		keyCount += 1
		if key ~= "TicketId" then
			return false
		end
	end
	return keyCount == 1
end

local function rollbackReleasedProfiles(
	releasedPlayers: { PlayerRef },
	loadProfileFn: LoadProfileFn
): { number }
	local rolledBackUserIds: { number } = {}
	for _, playerRef in ipairs(releasedPlayers) do
		local ok, profile = pcall(loadProfileFn, playerRef)
		if ok and profile ~= nil then
			table.insert(rolledBackUserIds, playerRef.UserId)
		end
	end
	return rolledBackUserIds
end

local function resolveHooks(override: HandoffHooks?): {
	GenerateTicketId: GenerateTicketIdFn,
	WriteManifest: WriteManifestFn,
	BuildTeleportData: BuildTeleportDataFn,
	SaveAndRelease: SaveAndReleaseFn,
	LoadProfile: LoadProfileFn,
	TeleportPartyToGame: TeleportPartyToGameFn,
	GamePlaceId: number,
	NowUnix: () -> number,
	GenerateSeed: () -> number,
}
	local mod = _moduleHooks

	local generateTicketId: GenerateTicketIdFn = if override ~= nil and override.GenerateTicketId ~= nil
		then override.GenerateTicketId
		elseif mod ~= nil and mod.GenerateTicketId ~= nil then mod.GenerateTicketId
		else function(): string
			return Services.RunHandoffService:GenerateTicketId()
		end

	local writeManifest: WriteManifestFn = if override ~= nil and override.WriteManifest ~= nil
		then override.WriteManifest
		elseif mod ~= nil and mod.WriteManifest ~= nil then mod.WriteManifest
		else function(manifest: RunManifest): (boolean, string?)
			return Services.RunHandoffService:WriteManifest(manifest)
		end

	local buildTeleportData: BuildTeleportDataFn = if override ~= nil and override.BuildTeleportData ~= nil
		then override.BuildTeleportData
		elseif mod ~= nil and mod.BuildTeleportData ~= nil then mod.BuildTeleportData
		else function(manifest: RunManifest): TeleportDataPayload
			return Services.RunHandoffService:BuildTeleportData(manifest)
		end

	local saveAndRelease: SaveAndReleaseFn = if override ~= nil and override.SaveAndRelease ~= nil
		then override.SaveAndRelease
		elseif mod ~= nil and mod.SaveAndRelease ~= nil then mod.SaveAndRelease
		else function(playerRef: PlayerRef): (boolean, string?)
			return Services.DataService:SaveAndRelease(playerRef)
		end

	local loadProfile: LoadProfileFn = if override ~= nil and override.LoadProfile ~= nil
		then override.LoadProfile
		elseif mod ~= nil and mod.LoadProfile ~= nil then mod.LoadProfile
		else function(playerRef: PlayerRef): (ProfileTypes.PlayerProfile?, string?)
			return Services.DataService:LoadProfile(playerRef)
		end

	local teleportPartyToGame: TeleportPartyToGameFn = if override ~= nil and override.TeleportPartyToGame ~= nil
		then override.TeleportPartyToGame
		elseif mod ~= nil and mod.TeleportPartyToGame ~= nil then mod.TeleportPartyToGame
		else function(
			placeId: number,
			players: { PlayerRef },
			teleportData: TeleportDataPayload
		): (boolean, string?)
			return Services.TeleportAdapter:TeleportPartyToGame(placeId, players, teleportData)
		end

	local gamePlaceId: number = if override ~= nil and override.GamePlaceId ~= nil
		then override.GamePlaceId
		elseif mod ~= nil and mod.GamePlaceId ~= nil then mod.GamePlaceId
		else PlaceIds.GamePlaceId

	local nowUnix: () -> number = if override ~= nil and override.NowUnix ~= nil
		then override.NowUnix
		elseif mod ~= nil and mod.NowUnix ~= nil then mod.NowUnix
		else defaultNowUnix

	local generateSeed: () -> number = if override ~= nil and override.GenerateSeed ~= nil
		then override.GenerateSeed
		elseif mod ~= nil and mod.GenerateSeed ~= nil then mod.GenerateSeed
		else defaultGenerateSeed

	return {
		GenerateTicketId = generateTicketId,
		WriteManifest = writeManifest,
		BuildTeleportData = buildTeleportData,
		SaveAndRelease = saveAndRelease,
		LoadProfile = loadProfile,
		TeleportPartyToGame = teleportPartyToGame,
		GamePlaceId = gamePlaceId,
		NowUnix = nowUnix,
		GenerateSeed = generateSeed,
	}
end

local TeleportHandoffController = {}

function TeleportHandoffController:SetHooks(hooks: HandoffHooks?): ()
	_moduleHooks = hooks
end

function TeleportHandoffController:ResetHooks(): ()
	_moduleHooks = nil
end

function TeleportHandoffController:ResetForTests(): ()
	_moduleHooks = nil
end

function TeleportHandoffController:LaunchParty(
	partyId: string,
	seedOverride: number?,
	hooksOverride: HandoffHooks?
): (boolean, LaunchResult, string?)
	-- Step 1: Validate party, readiness, Host DLC config, and every member's loadout.
	if typeof(partyId) ~= "string" or partyId == "" then
		local reason = "InvalidPartyId"
		return false, {
			Success = false,
			Error = reason,
			FailedStage = "Validation",
			ReleasedUserIds = {},
		}, reason
	end

	if seedOverride ~= nil then
		if typeof(seedOverride) ~= "number" or seedOverride ~= seedOverride or math.abs(seedOverride) == math.huge then
			local reason = "InvalidSeed"
			return false, {
				Success = false,
				Error = reason,
				FailedStage = "Validation",
				ReleasedUserIds = {},
			}, reason
		end
	end

	local valid, validErr, verifiedLoadouts = PartyService:ValidatePartyForLaunch(partyId)
	if not valid or verifiedLoadouts == nil then
		local reason = validErr or "PartyValidationFailed"
		PresentationBus:Emit("LobbyLaunchAborted", {
			PartyId = partyId,
			Stage = "Validation",
			Reason = reason,
			SfxKey = "UI_Launch_Error",
		})
		return false, {
			Success = false,
			Error = reason,
			FailedStage = "Validation",
			ReleasedUserIds = {},
		}, reason
	end

	local party = PartyService:GetParty(partyId)
	if party == nil then
		local reason = "PartyNotFound"
		return false, {
			Success = false,
			Error = reason,
			FailedStage = "Validation",
			ReleasedUserIds = {},
		}, reason
	end

	local memberPlayers = PartyService:GetMemberPlayers(partyId)
	if #memberPlayers == 0 then
		local reason = "EmptyParty"
		return false, {
			Success = false,
			Error = reason,
			FailedStage = "Validation",
			ReleasedUserIds = {},
		}, reason
	end

	local hooks = resolveHooks(hooksOverride)
	PartyService:SetLaunching(partyId, true)

	-- Step 2: Generate fresh TicketId + Seed and build verified RunManifest (tostring(userId) keys).
	local ticketId = hooks.GenerateTicketId()
	if typeof(ticketId) ~= "string" or ticketId == "" then
		PartyService:SetLaunching(partyId, false)
		local reason = "InvalidTicketId"
		PresentationBus:Emit("LobbyLaunchAborted", {
			PartyId = partyId,
			Stage = "Validation",
			Reason = reason,
			SfxKey = "UI_Launch_Error",
		})
		return false, {
			Success = false,
			Error = reason,
			FailedStage = "Validation",
			ReleasedUserIds = {},
		}, reason
	end

	local seed = if seedOverride ~= nil then math.floor(seedOverride) else hooks.GenerateSeed()
	local memberUserIds: { number } = {}
	for index, playerRef in ipairs(memberPlayers) do
		memberUserIds[index] = playerRef.UserId
	end

	local manifest: RunManifest = {
		TicketId = ticketId,
		Seed = seed,
		HostUserId = party.HostUserId,
		CreatedAt = hooks.NowUnix(),
		LobbyConfig = cloneLobbyConfig(party.Config),
		MemberUserIds = memberUserIds,
		MemberLoadouts = cloneMemberLoadouts(verifiedLoadouts),
	}

	PresentationBus:Emit("LobbyLaunchStarted", {
		PartyId = partyId,
		TicketId = ticketId,
		Seed = seed,
		HostUserId = party.HostUserId,
		MemberUserIds = table.clone(memberUserIds),
		ActId = manifest.LobbyConfig.ActId,
		SfxKey = "UI_Launch_Begin",
	})

	-- Step 3: Write RunManifest to DataStore BEFORE releasing sessions or teleporting.
	local wroteOk, writeErr = hooks.WriteManifest(manifest)
	if not wroteOk then
		PartyService:SetLaunching(partyId, false)
		local reason = writeErr or "WriteManifestFailed"
		PresentationBus:Emit("LobbyLaunchAborted", {
			PartyId = partyId,
			TicketId = ticketId,
			Stage = "WriteManifest",
			Reason = reason,
			SfxKey = "UI_Launch_Error",
		})
		return false, {
			Success = false,
			Error = reason,
			FailedStage = "WriteManifest",
			Manifest = manifest,
			TicketId = ticketId,
			ReleasedUserIds = {},
		}, reason
	end

	-- Step 4: SaveAndRelease DataService profile lock for EVERY party member BEFORE teleporting.
	local releasedUserIds: { number } = {}
	local releasedPlayers: { PlayerRef } = {}
	for _, playerRef in ipairs(memberPlayers) do
		local releasedOk, releaseErr = hooks.SaveAndRelease(playerRef)
		if not releasedOk then
			-- Best-effort rollback so already-released players are not stranded in the Lobby with unloaded profiles.
			local rolledBackUserIds = rollbackReleasedProfiles(releasedPlayers, hooks.LoadProfile)
			PartyService:SetLaunching(partyId, false)
			local reason = string.format(
				"SaveAndReleaseFailedForUser_%d:%s",
				playerRef.UserId,
				tostring(releaseErr or "UnknownError")
			)
			PresentationBus:Emit("LobbyLaunchAborted", {
				PartyId = partyId,
				TicketId = ticketId,
				Stage = "SaveAndRelease",
				FailedUserId = playerRef.UserId,
				RolledBackUserIds = table.clone(rolledBackUserIds),
				Reason = reason,
				SfxKey = "UI_Launch_Error",
			})
			return false, {
				Success = false,
				Error = reason,
				FailedStage = "SaveAndRelease",
				Manifest = manifest,
				TicketId = ticketId,
				ReleasedUserIds = releasedUserIds,
				RolledBackUserIds = rolledBackUserIds,
			}, reason
		end
		table.insert(releasedUserIds, playerRef.UserId)
		table.insert(releasedPlayers, playerRef)
	end

	-- Step 5: Teleport party with ONLY { TicketId = manifest.TicketId }.
	local teleportData = hooks.BuildTeleportData(manifest)
	if not isValidStrictTeleportData(teleportData, ticketId) then
		local rolledBackUserIds = rollbackReleasedProfiles(releasedPlayers, hooks.LoadProfile)
		PartyService:SetLaunching(partyId, false)
		local reason = "InvalidTeleportDataPayload"
		PresentationBus:Emit("LobbyLaunchAborted", {
			PartyId = partyId,
			TicketId = ticketId,
			Stage = "Teleport",
			RolledBackUserIds = table.clone(rolledBackUserIds),
			Reason = reason,
			SfxKey = "UI_Launch_Error",
		})
		return false, {
			Success = false,
			Error = reason,
			FailedStage = "Teleport",
			Manifest = manifest,
			TicketId = ticketId,
			ReleasedUserIds = releasedUserIds,
			RolledBackUserIds = rolledBackUserIds,
			TeleportData = teleportData,
		}, reason
	end

	local teleportOk, teleportErr = hooks.TeleportPartyToGame(hooks.GamePlaceId, memberPlayers, teleportData)
	if not teleportOk then
		local rolledBackUserIds = rollbackReleasedProfiles(releasedPlayers, hooks.LoadProfile)
		PartyService:SetLaunching(partyId, false)
		local reason = teleportErr or "TeleportPartyFailed"
		PresentationBus:Emit("LobbyLaunchAborted", {
			PartyId = partyId,
			TicketId = ticketId,
			Stage = "Teleport",
			RolledBackUserIds = table.clone(rolledBackUserIds),
			Reason = reason,
			SfxKey = "UI_Launch_Error",
		})
		return false, {
			Success = false,
			Error = reason,
			FailedStage = "Teleport",
			Manifest = manifest,
			TicketId = ticketId,
			ReleasedUserIds = releasedUserIds,
			RolledBackUserIds = rolledBackUserIds,
			TeleportData = teleportData,
		}, reason
	end

	PartyService:RemovePartyAfterLaunch(partyId)

	PresentationBus:Emit("LobbyLaunchSucceeded", {
		PartyId = partyId,
		TicketId = ticketId,
		PlaceId = hooks.GamePlaceId,
		MemberUserIds = table.clone(memberUserIds),
		VfxKey = "Lobby_Portal_Launch",
		SfxKey = "UI_Launch_Teleport",
	})

	local result: LaunchResult = {
		Success = true,
		Error = nil,
		FailedStage = nil,
		Manifest = manifest,
		TicketId = ticketId,
		ReleasedUserIds = releasedUserIds,
		TeleportData = teleportData,
	}
	return true, result, nil
end

return TeleportHandoffController
