--!strict

-- Game-server RunDirector:
-- Orchestrates the authoritative co-op run lifecycle:
--   1. Player join: reads TicketId from TeleportData (or Studio fallback), fetches RunManifest via RunHandoffService,
--      validates membership, loads PlayerProfile via DataService, reconciles pending DLC unlocks via PackService,
--      builds RunContentPool using Host UnlockedIds, generates ActMap via MapGenerator, and equips Class/Race/Weapon
--      after guaranteeing Services.CombatAPI is registered.
--   2. Active run traversal: routes adjacent MapNodes (never StartNodeId) through EncounterResolver, CampfireService,
--      and CombatController/EntityManager monster encounters.
--   3. Act Boss Clear -> ExtractionDecision ("SafeExtract" = 100% safe bank & Victory;
--      "Descend" = ActIndex + 1, RewardMultiplier *= 1.75, higher-Act exclusive unlock flags, next ActMap).
--   4. Act 2+ Defeat: retains 40% of accumulated shards (losing the Descend risk multiplier).
--   5. Run End -> Return to Lobby: commits AetherShards + permanent unlocks via PackService:GrantUnlock
--      (instant for owners, silent PendingPackUnlocks for guests), SaveAndRelease for every player,
--      and TeleportAdapter:TeleportToLobby(PlaceIds.LobbyPlaceId, players).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local PlaceIds = require(ReplicatedStorage.Shared.Config.PlaceIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local DataService = require(ServerScriptService.Shared.DataService)
local EntityManager = require(ServerScriptService.Shared.EntityManager)
local EventBus = require(ServerScriptService.Shared.EventBus)
local PackService = require(ServerScriptService.Shared.PackService)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local RunHandoffService = require(ServerScriptService.Shared.RunHandoffService)
local Services = require(ServerScriptService.Shared.Services)
local TeleportAdapter = require(ServerScriptService.Shared.TeleportAdapter)

local CombatController = require(script.Parent.Parent.Combat.CombatController)
local CampfireService = require(script.Parent.CampfireService)
local ClassService = require(script.Parent.ClassService)
local EncounterResolver = require(script.Parent.EncounterResolver)
local MapGenerator = require(script.Parent.MapGenerator)
local RaceService = require(script.Parent.RaceService)
local RuneService = require(script.Parent.RuneService)
local ScrollService = require(script.Parent.ScrollService)

export type PlayerRef = ProfileTypes.PlayerRef
export type PlayerProfile = ProfileTypes.PlayerProfile
export type RunManifest = RunTypes.RunManifest
export type RunState = RunTypes.RunState
export type ExtractionChoice = RunTypes.ExtractionChoice

export type StudioFallbackConfig = {
	ActId: string?,
	EnabledPackIds: { string }?,
	MixMonsters: boolean?,
	MixWeapons: boolean?,
	MixEncounters: boolean?,
	Seed: number?,
	Difficulty: number?,
}

export type RunDirectorInitOptions = {
	BindCombatRemote: boolean?,
	RunBus: CombatTypes.EventBus?,
	StudioFallback: StudioFallbackConfig?,
	LobbyPlaceId: number?,
}

export type EarnedUnlockRecord = {
	ContentId: string,
	PackId: string?,
}

export type RunEndSummary = {
	TicketId: string,
	Outcome: "Victory" | "Defeat",
	ActIndex: number,
	BankedShards: number,
	RewardMultiplier: number,
	HigherActExclusiveFlags: { [string]: boolean },
	UnlockResultsByUserId: { [number]: { [string]: PackService.GrantUnlockResult } },
	ReleasedUserIds: { number },
	FailedReleaseUserIds: { number },
	TeleportedToLobby: boolean,
	TeleportError: string?,
}

export type ExtractionResolution = {
	Choice: ExtractionChoice,
	ActIndex: number,
	RewardMultiplier: number,
	BankedShards: number,
	HigherActExclusiveFlags: { [string]: boolean },
	RunEnded: boolean,
	EndSummary: RunEndSummary?,
}

export type RunStateSnapshot = {
	TicketId: string,
	Phase: RunTypes.RunPhase,
	ActIndex: number,
	CurrentActId: string,
	CurrentNodeId: string?,
	AvailableNextNodeIds: { string },
	EncountersClearedInAct: number,
	EncountersSinceLastRune: number,
	CampfiresVisited: number,
	RewardMultiplier: number,
	BankedShards: number,
	PendingShards: number,
	ActiveCampfireVisitId: string?,
	HigherActExclusiveFlags: { [string]: boolean },
	ParticipantUserIds: { number },
	ExtractionVotes: { [string]: ExtractionChoice },
}

export type StateSyncCallback = (snapshot: RunStateSnapshot) -> ()

local ACT_HP_SCALE_PER_ACT = 0.35
local ELITE_STAT_MULTIPLIER = 1.25

local _initialized = false
local _manifest: RunManifest? = nil
local _runState: RunState? = nil
local _hostContentPoolFinalized = false
local _playersByUserId: { [number]: PlayerRef } = {}
local _entitiesByUserId: { [number]: CombatTypes.Entity } = {}
local _profilesByUserId: { [number]: PlayerProfile } = {}
local _startedRunRecorded: { [number]: boolean } = {}
local _reconciledByUserId: { [number]: { string } } = {}
local _activeCampfireVisitId: string? = nil
local _activeMonsters: { CombatTypes.Entity } = {}
local _monsterHandles: { CombatTypes.DisconnectHandle } = {}
local _encounterEarnedShards = 0
local _bossDefeatedRecordedForAct = 0
local _earnedUnlocks: { EarnedUnlockRecord } = {}
local _earnedUnlockSet: { [string]: boolean } = {}
local _higherActExclusiveFlags: { [string]: boolean } = {}
local _studioFallbackConfig: StudioFallbackConfig? = nil
local _lobbyPlaceId: number = PlaceIds.LobbyPlaceId
local _runEnded = false
local _lastEndSummary: RunEndSummary? = nil
local _stateSyncCallback: StateSyncCallback? = nil

local function containsString(list: { string }, target: string): boolean
	for _, item in ipairs(list) do
		if item == target then
			return true
		end
	end
	return false
end

local function cloneBoolMap(map: { [string]: boolean }): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for k, v in pairs(map) do
		out[k] = v
	end
	return out
end

local function cloneVoteMap(map: { [string]: ExtractionChoice }): { [string]: ExtractionChoice }
	local out: { [string]: ExtractionChoice } = {}
	for k, v in pairs(map) do
		out[k] = v
	end
	return out
end

local function emitStateSync(): ()
	local syncCallback = _stateSyncCallback
	local runState = _runState
	if syncCallback == nil or runState == nil then
		return
	end
	local currentMap = runState.CurrentMap
	local snapshot: RunStateSnapshot = {
		TicketId = runState.TicketId,
		Phase = runState.Phase,
		ActIndex = runState.ActIndex,
		CurrentActId = runState.CurrentActId,
		CurrentNodeId = if currentMap ~= nil then currentMap.CurrentNodeId else nil,
		AvailableNextNodeIds = EncounterResolver:GetAvailableNextNodeIds(runState),
		EncountersClearedInAct = runState.EncountersClearedInAct,
		EncountersSinceLastRune = runState.EncountersSinceLastRune,
		CampfiresVisited = runState.CampfiresVisited,
		RewardMultiplier = runState.RewardMultiplier,
		BankedShards = runState.BankedShards,
		PendingShards = runState.PendingShards,
		ActiveCampfireVisitId = _activeCampfireVisitId,
		HigherActExclusiveFlags = cloneBoolMap(_higherActExclusiveFlags),
		ParticipantUserIds = table.clone(runState.ParticipantUserIds),
		ExtractionVotes = cloneVoteMap(runState.ExtractionVotes),
	}
	syncCallback(snapshot)
end

local function disconnectHandles(handles: { CombatTypes.DisconnectHandle }): ()
	for _, handle in ipairs(handles) do
		handle:Disconnect()
	end
end

local function clearActiveMonsters(): ()
	disconnectHandles(_monsterHandles)
	table.clear(_monsterHandles)

	for _, monster in ipairs(_activeMonsters) do
		CombatController:UnregisterEntity(monster)
		EntityManager:RemoveEntity(monster.Id)
	end
	table.clear(_activeMonsters)
	_encounterEarnedShards = 0
end

local function cleanupPlayerEntity(entity: CombatTypes.Entity): ()
	CombatController:UnregisterEntity(entity)
	RuneService:ClearEntity(entity)
	ScrollService:ClearEntity(entity)
	ClassService:ClearEntity(entity)
	RaceService:ClearEntity(entity)
	EntityManager:RemoveEntity(entity.Id)
end

local function getJoinedPlayerRefsOrdered(): { PlayerRef }
	local ordered: { PlayerRef } = {}
	local seen: { [number]: boolean } = {}

	if _runState ~= nil then
		for _, userId in ipairs(_runState.ParticipantUserIds) do
			local ref = _playersByUserId[userId]
			if ref ~= nil and not seen[userId] then
				seen[userId] = true
				table.insert(ordered, ref)
			end
		end
	end

	local remainingIds: { number } = {}
	for userId in pairs(_playersByUserId) do
		if not seen[userId] then
			table.insert(remainingIds, userId)
		end
	end
	table.sort(remainingIds)
	for _, userId in ipairs(remainingIds) do
		local ref = _playersByUserId[userId]
		if ref ~= nil then
			table.insert(ordered, ref)
		end
	end

	return ordered
end

local function getLivingPlayerEntities(): { CombatTypes.Entity }
	local living: { CombatTypes.Entity } = {}
	for _, playerRef in ipairs(getJoinedPlayerRefsOrdered()) do
		local entity = _entitiesByUserId[playerRef.UserId]
		if entity ~= nil and entity.CombatState ~= "Dead" and entity.HP > 0 then
			table.insert(living, entity)
		end
	end
	return living
end

local function readTicketIdFromPlayer(
	playerRef: PlayerRef,
	teleportDataOverride: RunTypes.TeleportDataPayload?
): string?
	if teleportDataOverride ~= nil then
		local tid = teleportDataOverride.TicketId
		if typeof(tid) == "string" and tid ~= "" then
			return tid
		end
	end

	if typeof(playerRef) == "Instance" and playerRef:IsA("Player") then
		local ok, joinData = pcall(function()
			return playerRef:GetJoinData()
		end)
		if ok and typeof(joinData) == "table" then
			local rawJoin = joinData :: { [string]: unknown }
			local teleportData = rawJoin["TeleportData"]
			if typeof(teleportData) == "table" then
				local rawTp = teleportData :: { [string]: unknown }
				local tid = rawTp["TicketId"]
				if typeof(tid) == "string" and tid ~= "" then
					return tid
				end
			end
		end
	end

	return nil
end

local function buildStudioFallbackManifest(playerRef: PlayerRef, profile: PlayerProfile): (RunManifest?, string?)
	local cfg = _studioFallbackConfig
	local actId = if cfg ~= nil and cfg.ActId ~= nil and cfg.ActId ~= ""
		then cfg.ActId
		else ContentIds.Acts.Act1_Forest
	local enabledPacks: { string } = if cfg ~= nil and cfg.EnabledPackIds ~= nil
		then table.clone(cfg.EnabledPackIds)
		else { ContentIds.Packs.Base }
	local seed = if cfg ~= nil and cfg.Seed ~= nil
		then math.floor(cfg.Seed)
		else Random.new():NextInteger(1, 2147483647)

	local manifest: RunManifest = {
		TicketId = RunHandoffService:GenerateTicketId(),
		Seed = seed,
		HostUserId = playerRef.UserId,
		CreatedAt = os.time(),
		LobbyConfig = {
			ActId = actId,
			EnabledPackIds = enabledPacks,
			MixMonsters = if cfg ~= nil and cfg.MixMonsters == true then true else false,
			MixWeapons = if cfg ~= nil and cfg.MixWeapons == true then true else false,
			MixEncounters = if cfg ~= nil and cfg.MixEncounters == true then true else false,
			MaxPlayers = 4,
			Difficulty = if cfg ~= nil then cfg.Difficulty else 1,
		},
		MemberUserIds = { playerRef.UserId },
		MemberLoadouts = {
			[tostring(playerRef.UserId)] = {
				ClassId = profile.SavedLoadout.ClassId,
				RaceId = profile.SavedLoadout.RaceId,
				StarterWeaponId = profile.SavedLoadout.StarterWeaponId,
			},
		},
	}

	local wroteOk, writeErr = RunHandoffService:WriteManifest(manifest)
	if not wroteOk then
		return nil, writeErr or "StudioFallbackManifestWriteFailed"
	end

	return manifest, nil
end

local function ensureCombatBootstrapped(options: RunDirectorInitOptions?): CombatTypes.CombatAPI
	ContentRegistry:Init()

	local runBus = if options ~= nil and options.RunBus ~= nil
		then options.RunBus
		elseif Services.RunBus ~= nil then Services.RunBus
		else EventBus.new()
	Services:SetRunBus(runBus)

	-- Register Services:SetCombatAPI BEFORE any Class, Race, Weapon, or Rune equips.
	local api = CombatController:Init({
		BindRemote = if options ~= nil and options.BindCombatRemote == true then true else false,
		RunBus = runBus,
	})
	Services:SetCombatAPI(api)

	CombatController:SetScrollHandler(function(
		entity: CombatTypes.Entity,
		slotIndex: number,
		payload: CombatController.CombatIntentPayload?,
		now: number
	): (boolean, string?, CombatTypes.ScrollCastContext?)
		local targetPos = if payload ~= nil then payload.TargetPosition else nil
		return ScrollService:CastScroll(entity, slotIndex, targetPos, now)
	end)

	RaceService:SyncRunBus()
	return api
end

local function resolveNextActId(runState: RunState, nextActIndex: number): string
	for _, candidateId in ipairs(runState.ContentPool.AllowedActIds) do
		if ContentRegistry:GetCategory(candidateId) == "Acts" then
			local rawDef = ContentRegistry:GetById(candidateId)
			if rawDef ~= nil then
				local actDef = (rawDef :: unknown) :: ContentTypes.ActDef
				if actDef.ActOrder == nextActIndex then
					return actDef.Id
				end
			end
		end
	end
	return runState.CurrentActId
end

local function resolveActDef(actId: string): ContentTypes.ActDef?
	if ContentRegistry:GetCategory(actId) ~= "Acts" then
		return nil
	end
	local rawDef = ContentRegistry:GetById(actId)
	if rawDef == nil then
		return nil
	end
	return (rawDef :: unknown) :: ContentTypes.ActDef
end

local function spawnSquadEntities(squad: { RunTypes.RolledSquadEntry }, actIndex: number): { CombatTypes.Entity }
	clearActiveMonsters()

	local actScale = 1.0 + math.max(0, actIndex - 1) * ACT_HP_SCALE_PER_ACT
	local api = Services:GetCombatAPI()

	for index, entry in ipairs(squad) do
		local monsterDef: ContentTypes.MonsterDef? = nil
		if ContentRegistry:GetCategory(entry.MonsterId) == "Monsters" then
			local rawDef = ContentRegistry:GetById(entry.MonsterId)
			if rawDef ~= nil then
				monsterDef = (rawDef :: unknown) :: ContentTypes.MonsterDef
			end
		end

		local eliteMult = if entry.EliteElement ~= nil then ELITE_STAT_MULTIPLIER else 1.0
		local baseHP = if monsterDef ~= nil then monsterDef.MaxHP else 60
		local basePoise = if monsterDef ~= nil then monsterDef.MaxPoise else 40
		local moveSpeed = if monsterDef ~= nil then monsterDef.MoveSpeed else 14
		local shardReward = if monsterDef ~= nil then monsterDef.ShardReward else 10

		local tags: { [string]: boolean } = {}
		if monsterDef ~= nil and monsterDef.Tags ~= nil then
			for _, tag in ipairs(monsterDef.Tags) do
				if typeof(tag) == "string" and tag ~= "" then
					tags[tag] = true
				end
			end
		end
		if entry.EliteElement ~= nil then
			tags["ElementalElite"] = true
			tags["EliteElement_" .. entry.EliteElement] = true
		end
		if monsterDef ~= nil and monsterDef.Tier == "Boss" then
			tags["Boss"] = true
		end

		local spawnOffsetX = (index - 1) * 4.5
		local monster = EntityManager:CreateMonsterEntity(entry.MonsterId, {
			MaxHP = math.max(1, math.floor(baseHP * actScale * eliteMult + 0.5)),
			MaxPoise = math.max(1, math.floor(basePoise * eliteMult + 0.5)),
			MoveSpeed = moveSpeed,
			CFrame = CFrame.new(spawnOffsetX, 0, -6),
			Tags = tags,
		})

		if monsterDef ~= nil and monsterDef.Bind ~= nil then
			local bound: { CombatTypes.DisconnectHandle } = monsterDef.Bind(monster, api)
			for _, handle in ipairs(bound) do
				table.insert(_monsterHandles, handle)
			end
		end

		local killHandle = monster.Bus.OnKill:Subscribe(function(killEvent: CombatTypes.KillEvent)
			if killEvent.Victim ~= monster then
				return
			end
			_encounterEarnedShards += shardReward

			local killer = killEvent.Killer
			if killer ~= nil and killer.UserId ~= nil then
				local killerRef = _playersByUserId[killer.UserId]
				if killerRef ~= nil then
					DataService:MutateProfile(killerRef, function(profile: PlayerProfile)
						profile.Stats.TotalKills += 1
					end)
				end
			else
				for _, playerRef in ipairs(getJoinedPlayerRefsOrdered()) do
					DataService:MutateProfile(playerRef, function(profile: PlayerProfile)
						profile.Stats.TotalKills += 1
					end)
				end
			end
		end, 100)
		table.insert(_monsterHandles, killHandle)

		table.insert(_activeMonsters, monster)
	end

	return table.clone(_activeMonsters)
end

local RunDirector = {}

function RunDirector:Init(options: RunDirectorInitOptions?): ()
	if options ~= nil and options.StudioFallback ~= nil then
		_studioFallbackConfig = options.StudioFallback
	end
	if options ~= nil and options.LobbyPlaceId ~= nil then
		_lobbyPlaceId = options.LobbyPlaceId
	else
		_lobbyPlaceId = PlaceIds.LobbyPlaceId
	end

	ensureCombatBootstrapped(options)
	_initialized = true
end

function RunDirector:SetStudioFallbackConfig(config: StudioFallbackConfig?): ()
	_studioFallbackConfig = config
end

function RunDirector:SetStateSyncCallback(callback: StateSyncCallback?): ()
	_stateSyncCallback = callback
end

function RunDirector:GetRunState(): RunState?
	return _runState
end

function RunDirector:GetManifest(): RunManifest?
	return _manifest
end

function RunDirector:GetPlayerEntity(playerOrUserId: PlayerRef | number): CombatTypes.Entity?
	local userId = if typeof(playerOrUserId) == "number" then playerOrUserId else playerOrUserId.UserId
	return _entitiesByUserId[userId]
end

function RunDirector:GetActiveMonsters(): { CombatTypes.Entity }
	return table.clone(_activeMonsters)
end

function RunDirector:GetActiveCampfireVisitId(): string?
	return _activeCampfireVisitId
end

function RunDirector:GetReconciledUnlocks(userId: number): { string }
	local list = _reconciledByUserId[userId]
	return if list ~= nil then table.clone(list) else {}
end

function RunDirector:GetHigherActExclusiveFlags(): { [string]: boolean }
	return cloneBoolMap(_higherActExclusiveFlags)
end

function RunDirector:GetLastEndSummary(): RunEndSummary?
	return _lastEndSummary
end

function RunDirector:HasRunEnded(): boolean
	return _runEnded
end

function RunDirector:RecordRunUnlock(contentId: string, packId: string?): ()
	assert(typeof(contentId) == "string" and contentId ~= "", "RecordRunUnlock requires a non-empty contentId")
	if _earnedUnlockSet[contentId] then
		return
	end
	_earnedUnlockSet[contentId] = true
	table.insert(_earnedUnlocks, {
		ContentId = contentId,
		PackId = packId,
	})
end

function RunDirector:HandlePlayerJoin(
	playerRef: PlayerRef,
	teleportDataOverride: RunTypes.TeleportDataPayload?
): (boolean, CombatTypes.Entity?, string?)
	if _runEnded then
		return false, nil, "RunAlreadyEnded"
	end

	if not _initialized or Services.CombatAPI == nil then
		ensureCombatBootstrapped(nil)
		_initialized = true
	end

	local existingEntity = _entitiesByUserId[playerRef.UserId]
	if existingEntity ~= nil then
		return true, existingEntity, nil
	end

	local ticketId = readTicketIdFromPlayer(playerRef, teleportDataOverride)
	local preloadedFallbackProfile: PlayerProfile? = nil

	if _manifest == nil then
		if ticketId ~= nil then
			local manifest, readErr = RunHandoffService:ReadManifest(ticketId)
			if manifest == nil then
				return false, nil, readErr or "ManifestNotFound"
			end
			_manifest = manifest
		elseif RunService:IsStudio() or _studioFallbackConfig ~= nil then
			local fallbackProfile, loadErr = DataService:LoadProfile(playerRef)
			if fallbackProfile == nil then
				return false, nil, loadErr or "ProfileLoadFailed"
			end
			preloadedFallbackProfile = fallbackProfile

			local fallbackManifest, manifestErr = buildStudioFallbackManifest(playerRef, fallbackProfile)
			if fallbackManifest == nil then
				return false, nil, manifestErr or "StudioFallbackManifestFailed"
			end
			_manifest = fallbackManifest
			ticketId = fallbackManifest.TicketId
		else
			return false, nil, "MissingTeleportTicketId"
		end
	elseif ticketId ~= nil and ticketId ~= _manifest.TicketId then
		return false, nil, "TicketIdMismatch"
	end

	local manifest = _manifest :: RunManifest

	-- Validate member against RunManifest.
	local isValidMember, loadout, memberErr = RunHandoffService:ValidateMember(manifest, playerRef)
	if not isValidMember or loadout == nil then
		return false, nil, memberErr or "UserNotInManifest"
	end

	-- Load PlayerProfile via DataService (reusing preloaded profile in Studio fallback path).
	local profile: PlayerProfile? = preloadedFallbackProfile
	if profile == nil then
		local loadedProfile, loadErr = DataService:LoadProfile(playerRef)
		if loadedProfile == nil then
			return false, nil, loadErr or "ProfileLoadFailed"
		end
		profile = loadedProfile
	end
	local activeProfile = profile :: PlayerProfile

	-- Reconcile any pending DLC unlocks owned by this player on join.
	local reconciled = PackService:ReconcilePendingUnlocks(playerRef, activeProfile)
	_reconciledByUserId[playerRef.UserId] = reconciled
	if #reconciled > 0 then
		PresentationBus:Emit("PendingUnlocksReconciled", {
			UserId = playerRef.UserId,
			ReconciledIds = table.clone(reconciled),
			SfxKey = "UI_Unlock_Reconciled",
		})
	end

	_playersByUserId[playerRef.UserId] = playerRef
	_profilesByUserId[playerRef.UserId] = activeProfile

	-- Initialize RunContentPool (passing Host's UnlockedIds) and ActMap on first join,
	-- or finalize pool if a guest arrived slightly before the Host.
	local isHost = playerRef.UserId == manifest.HostUserId
	if _runState == nil then
		local hostRef: PlayerRef = if isHost then playerRef else { UserId = manifest.HostUserId }
		local hostProfile = if isHost then activeProfile else DataService:GetProfile(hostRef)
		local hostUnlockedIds = if hostProfile ~= nil then hostProfile.UnlockedIds else nil
		_hostContentPoolFinalized = hostProfile ~= nil

		local contentPool = PackService:BuildRunContentPool(hostRef, manifest.LobbyConfig, hostUnlockedIds)
		local actMap = MapGenerator:GenerateFromActId(manifest.LobbyConfig.ActId, contentPool, manifest.Seed, 1)

		_runState = {
			TicketId = manifest.TicketId,
			Seed = manifest.Seed,
			HostUserId = manifest.HostUserId,
			Phase = "MapSelect",
			ActIndex = 1,
			CurrentActId = actMap.ActId,
			CurrentMap = actMap,
			EncountersClearedInAct = 0,
			EncountersSinceLastRune = 0,
			CampfiresVisited = 0,
			RewardMultiplier = 1.0,
			BankedShards = 0,
			PendingShards = 0,
			ContentPool = contentPool,
			ParticipantUserIds = table.clone(manifest.MemberUserIds),
			ExtractionVotes = {},
		}
	elseif isHost and not _hostContentPoolFinalized then
		local runState = _runState :: RunState
		_hostContentPoolFinalized = true
		local finalizedPool = PackService:BuildRunContentPool(playerRef, manifest.LobbyConfig, activeProfile.UnlockedIds)
		runState.ContentPool = finalizedPool

		local currentMap = runState.CurrentMap
		if
			currentMap ~= nil
			and runState.EncountersClearedInAct == 0
			and currentMap.CurrentNodeId == currentMap.StartNodeId
		then
			runState.CurrentMap = MapGenerator:GenerateFromActId(
				manifest.LobbyConfig.ActId,
				finalizedPool,
				manifest.Seed,
				runState.ActIndex
			)
		end
	end

	-- Create player combat entity and equip Class -> Race -> Starter Weapon (CombatAPI is guaranteed registered).
	local memberIndex = 0
	for _ in pairs(_entitiesByUserId) do
		memberIndex += 1
	end
	local spawnCFrame = CFrame.new(memberIndex * 3.5, 0, 0)
	local entity = EntityManager:CreatePlayerEntity(playerRef, loadout, spawnCFrame)

	local classOk, classErr = ClassService:ApplyClass(entity, loadout.ClassId)
	if not classOk then
		cleanupPlayerEntity(entity)
		return false, nil, classErr or "ApplyClassFailed"
	end

	local raceOk, raceErr = RaceService:ApplyRace(entity, loadout.RaceId)
	if not raceOk then
		cleanupPlayerEntity(entity)
		return false, nil, raceErr or "ApplyRaceFailed"
	end

	local weaponOk, weaponErr = CombatController:RegisterEntity(entity, loadout.StarterWeaponId)
	if not weaponOk then
		cleanupPlayerEntity(entity)
		return false, nil, weaponErr or "EquipStarterWeaponFailed"
	end

	_entitiesByUserId[playerRef.UserId] = entity

	if not _startedRunRecorded[playerRef.UserId] then
		_startedRunRecorded[playerRef.UserId] = true
		DataService:MutateProfile(playerRef, function(p: PlayerProfile)
			p.Stats.RunsStarted += 1
			p.Stats.DeepestActReached = math.max(p.Stats.DeepestActReached, 1)
		end)
	end

	PresentationBus:Emit("RunPlayerJoined", {
		TicketId = manifest.TicketId,
		UserId = playerRef.UserId,
		EntityId = entity.Id,
		ClassId = loadout.ClassId,
		RaceId = loadout.RaceId,
		StarterWeaponId = loadout.StarterWeaponId,
		ActId = (_runState :: RunState).CurrentActId,
		SfxKey = "Run_Player_Spawn",
	})

	emitStateSync()
	return true, entity, nil
end

function RunDirector:HandlePlayerLeave(playerRef: PlayerRef): ()
	local userId = playerRef.UserId
	local entity = _entitiesByUserId[userId]
	if entity ~= nil then
		cleanupPlayerEntity(entity)
		_entitiesByUserId[userId] = nil
	end

	_playersByUserId[userId] = nil
	_profilesByUserId[userId] = nil

	if not _runEnded and DataService:HasLoadedProfile(playerRef) then
		DataService:SaveAndRelease(playerRef)
	end

	emitStateSync()
end

function RunDirector:GetAvailableNextNodeIds(): { string }
	local runState = _runState
	if runState == nil then
		return {}
	end
	return EncounterResolver:GetAvailableNextNodeIds(runState)
end

function RunDirector:SelectNode(nodeId: string): (boolean, EncounterResolver.ActiveEncounterState?, string?)
	local runState = _runState
	if runState == nil then
		return false, nil, "RunNotInitialized"
	end
	if _runEnded then
		return false, nil, "RunAlreadyEnded"
	end
	if runState.Phase ~= "MapSelect" then
		return false, nil, "NotInMapSelect"
	end

	local actMap = runState.CurrentMap
	if actMap == nil then
		return false, nil, "NoActiveMap"
	end

	-- Never call EncounterResolver:EnterNode on StartNodeId; only traverse outgoing NextNodeIds.
	if nodeId == actMap.StartNodeId then
		return false, nil, "CannotEnterStartNode"
	end

	local available = EncounterResolver:GetAvailableNextNodeIds(runState)
	if not containsString(available, nodeId) then
		return false, nil, "NodeNotAdjacent"
	end

	local ok, activeState, err = EncounterResolver:EnterNode(runState, nodeId)
	if not ok or activeState == nil then
		return false, nil, err or "EnterNodeFailed"
	end

	if activeState.PlaceType == "Combat" or activeState.PlaceType == "Elite" or activeState.PlaceType == "Boss" then
		local squad = activeState.RolledSquad or {}
		spawnSquadEntities(squad, runState.ActIndex)
	elseif activeState.PlaceType == "Campfire" then
		clearActiveMonsters()
		local session = CampfireService:EnterCampfire({
			ActIndex = runState.ActIndex,
			CampfireIndex = runState.CampfiresVisited + 1,
			NodeId = nodeId,
			Entities = getLivingPlayerEntities(),
			ParticipantUserIds = runState.ParticipantUserIds,
		})
		_activeCampfireVisitId = session.VisitId
	else
		clearActiveMonsters()
	end

	emitStateSync()
	return true, activeState, nil
end

function RunDirector:SubmitEventChoice(
	choiceId: string,
	autoComplete: boolean?,
	targetEntities: { CombatTypes.Entity }?
): (boolean, EncounterResolver.NodeActionResult?, string?)
	local runState = _runState
	if runState == nil then
		return false, nil, "RunNotInitialized"
	end

	local ok, actionResult, err = EncounterResolver:SubmitNodeAction(runState, {
		Kind = "EventChoice",
		ChoiceId = choiceId,
		TargetEntities = targetEntities or getLivingPlayerEntities(),
	})
	if not ok or actionResult == nil then
		return false, nil, err or "EventChoiceFailed"
	end

	local eventOutcome = actionResult.EventOutcome
	if eventOutcome ~= nil and eventOutcome.TriggeredAmbush and eventOutcome.AmbushSquad ~= nil then
		spawnSquadEntities(eventOutcome.AmbushSquad, runState.ActIndex)
	elseif autoComplete == true and actionResult.ReadyToComplete then
		local completeOk, _, completeErr = RunDirector:CompleteCurrentNode({ Victory = true })
		if not completeOk then
			return false, actionResult, completeErr
		end
	else
		emitStateSync()
	end

	return true, actionResult, nil
end

function RunDirector:SubmitPuzzleStep(
	stepInput: string,
	autoComplete: boolean?,
	targetEntities: { CombatTypes.Entity }?
): (boolean, EncounterResolver.NodeActionResult?, string?)
	local runState = _runState
	if runState == nil then
		return false, nil, "RunNotInitialized"
	end

	local ok, actionResult, err = EncounterResolver:SubmitNodeAction(runState, {
		Kind = "PuzzleStep",
		StepInput = stepInput,
		TargetEntities = targetEntities or getLivingPlayerEntities(),
	})
	if not ok or actionResult == nil then
		return false, nil, err or "PuzzleStepFailed"
	end

	if autoComplete == true and actionResult.ReadyToComplete then
		local completeOk, _, completeErr = RunDirector:CompleteCurrentNode({ Victory = true })
		if not completeOk then
			return false, actionResult, completeErr
		end
	else
		emitStateSync()
	end

	return true, actionResult, nil
end

local function resolveEntityArg(playerOrEntity: PlayerRef | CombatTypes.Entity): CombatTypes.Entity?
	if typeof(playerOrEntity) == "Instance" and playerOrEntity:IsA("Player") then
		return _entitiesByUserId[playerOrEntity.UserId]
	end
	local raw = (playerOrEntity :: unknown) :: { [string]: unknown }
	if typeof(raw["Bus"]) == "table" then
		return (playerOrEntity :: unknown) :: CombatTypes.Entity
	end
	local userId = raw["UserId"]
	if typeof(userId) == "number" then
		return _entitiesByUserId[userId]
	end
	return nil
end

function RunDirector:GetCampfireOptions(playerOrEntity: PlayerRef | CombatTypes.Entity): { RunTypes.CampfireOption }
	local visitId = _activeCampfireVisitId
	if visitId == nil then
		return {}
	end

	local entity = resolveEntityArg(playerOrEntity)
	if entity == nil then
		return {}
	end
	return CampfireService:GetOptions(visitId, entity)
end

function RunDirector:SubmitCampfireChoice(
	playerOrEntity: PlayerRef | CombatTypes.Entity,
	payload: CampfireService.CampfireChoicePayload,
	autoCompleteIfAllChosen: boolean?
): (boolean, CampfireService.CampfireChoiceResult?, string?)
	local runState = _runState
	local visitId = _activeCampfireVisitId
	if runState == nil or runState.Phase ~= "Campfire" or visitId == nil then
		return false, nil, "NotAtCampfire"
	end

	local entity = resolveEntityArg(playerOrEntity)
	if entity == nil then
		return false, nil, "EntityNotFound"
	end

	local ok, result, err = CampfireService:SubmitChoice(visitId, entity, payload)
	if not ok or result == nil then
		return false, nil, err or "CampfireChoiceFailed"
	end

	if autoCompleteIfAllChosen == true then
		local allChosen = true
		for _, living in ipairs(getLivingPlayerEntities()) do
			if not CampfireService:HasChosen(visitId, living) then
				allChosen = false
				break
			end
		end
		if allChosen then
			RunDirector:CompleteCampfire()
			return true, result, nil
		end
	end

	emitStateSync()
	return true, result, nil
end

function RunDirector:CompleteCampfire(): (boolean, EncounterResolver.NodeCompletionSummary?, string?)
	local runState = _runState
	if runState == nil or runState.Phase ~= "Campfire" then
		return false, nil, "NotAtCampfire"
	end

	local visitId = _activeCampfireVisitId
	if visitId ~= nil then
		CampfireService:CloseSession(visitId)
		_activeCampfireVisitId = nil
	end

	return RunDirector:CompleteCurrentNode({ Victory = true })
end

function RunDirector:CompleteCurrentNode(
	outcome: EncounterResolver.NodeCompletionOutcome?
): (boolean, EncounterResolver.NodeCompletionSummary?, string?)
	local runState = _runState
	if runState == nil then
		return false, nil, "RunNotInitialized"
	end
	if _runEnded then
		return false, nil, "RunAlreadyEnded"
	end

	local actMap = runState.CurrentMap
	if actMap == nil or actMap.CurrentNodeId == nil then
		return false, nil, "NoCurrentNode"
	end
	local currentNode = actMap.Nodes[actMap.CurrentNodeId]
	if currentNode == nil then
		return false, nil, "CurrentNodeMissing"
	end

	local shardReward: number? = if outcome ~= nil then outcome.ShardReward else nil
	if shardReward == nil then
		if _encounterEarnedShards > 0 then
			shardReward = _encounterEarnedShards
		elseif currentNode.PlaceType == "Combat" or currentNode.PlaceType == "Elite" or currentNode.PlaceType == "Boss" then
			local actDef = resolveActDef(runState.CurrentActId)
			local baseActReward = if actDef ~= nil then actDef.BaseShardReward else 25
			if currentNode.PlaceType == "Boss" then
				shardReward = baseActReward * 3
			elseif currentNode.PlaceType == "Elite" then
				shardReward = math.floor(baseActReward * 1.5 + 0.5)
			else
				shardReward = baseActReward
			end
		end
	end

	local resolvedOutcome: EncounterResolver.NodeCompletionOutcome = {
		ShardReward = shardReward,
		GrantedRune = if outcome ~= nil then outcome.GrantedRune else nil,
		Victory = if outcome ~= nil then outcome.Victory else true,
	}

	clearActiveMonsters()
	local visitId = _activeCampfireVisitId
	if visitId ~= nil then
		CampfireService:CloseSession(visitId)
		_activeCampfireVisitId = nil
	end

	local ok, summary, err = EncounterResolver:CompleteNode(runState, resolvedOutcome)
	if not ok or summary == nil then
		return false, nil, err or "CompleteNodeFailed"
	end

	if currentNode.PlaceType == "Boss" and resolvedOutcome.Victory ~= false then
		table.clear(runState.ExtractionVotes)
		if _bossDefeatedRecordedForAct < runState.ActIndex then
			_bossDefeatedRecordedForAct = runState.ActIndex
			for _, playerRef in ipairs(getJoinedPlayerRefsOrdered()) do
				DataService:MutateProfile(playerRef, function(p: PlayerProfile)
					p.Stats.BossesDefeated += 1
					p.Stats.DeepestActReached = math.max(p.Stats.DeepestActReached, runState.ActIndex)
				end)
			end
		end

		PresentationBus:Emit("ExtractionPrompted", {
			TicketId = runState.TicketId,
			ActIndex = runState.ActIndex,
			PendingShards = runState.PendingShards,
			BankedShards = runState.BankedShards,
			RewardMultiplier = runState.RewardMultiplier,
			Options = { "SafeExtract", "Descend" },
			VfxKey = "Extraction_Portal_Open",
			SfxKey = "Extraction_Prompt_Chime",
		})
	elseif currentNode.PlaceType == "Boss" and resolvedOutcome.Victory == false then
		RunDirector:HandleDefeat()
		return true, summary, nil
	end

	emitStateSync()
	return true, summary, nil
end

function RunDirector:EndRun(outcome: "Victory" | "Defeat"): (boolean, RunEndSummary?, string?)
	local runState = _runState
	if runState == nil then
		return false, nil, "RunNotInitialized"
	end
	local prevSummary = _lastEndSummary
	if _runEnded and prevSummary ~= nil then
		return true, prevSummary, nil
	end

	_runEnded = true
	runState.Phase = outcome

	clearActiveMonsters()
	local visitId = _activeCampfireVisitId
	if visitId ~= nil then
		CampfireService:CloseSession(visitId)
		_activeCampfireVisitId = nil
	end
	EncounterResolver:ClearRunEncounter(runState.TicketId)

	local players = getJoinedPlayerRefsOrdered()
	local unlockResultsByUserId: { [number]: { [string]: PackService.GrantUnlockResult } } = {}
	local releasedUserIds: { number } = {}
	local failedReleaseUserIds: { number } = {}

	-- Commit AetherShards + permanent unlocks, disconnect entities, and SaveAndRelease EVERY player BEFORE teleporting.
	for _, playerRef in ipairs(players) do
		local userId = playerRef.UserId
		local userUnlockResults: { [string]: PackService.GrantUnlockResult } = {}
		unlockResultsByUserId[userId] = userUnlockResults

		DataService:MutateProfile(playerRef, function(profile: PlayerProfile)
			if runState.BankedShards > 0 then
				profile.AetherShards += runState.BankedShards
				profile.Stats.TotalShardsEarned += runState.BankedShards
			end
			if outcome == "Victory" then
				profile.Stats.RunsCleared += 1
			end
			profile.Stats.DeepestActReached = math.max(profile.Stats.DeepestActReached, runState.ActIndex)

			for _, unlockRec in ipairs(_earnedUnlocks) do
				local grantStatus = PackService:GrantUnlock(playerRef, unlockRec.ContentId, unlockRec.PackId, profile)
				userUnlockResults[unlockRec.ContentId] = grantStatus
			end
		end)

		local entity = _entitiesByUserId[userId]
		if entity ~= nil then
			cleanupPlayerEntity(entity)
			_entitiesByUserId[userId] = nil
		end

		if DataService:HasLoadedProfile(playerRef) then
			local releasedOk = DataService:SaveAndRelease(playerRef)
			if releasedOk then
				table.insert(releasedUserIds, userId)
			else
				table.insert(failedReleaseUserIds, userId)
			end
		end
	end

	local teleportOk = true
	local teleportErr: string? = nil
	if #players > 0 then
		teleportOk, teleportErr = TeleportAdapter:TeleportToLobby(_lobbyPlaceId, players)
	end

	local summary: RunEndSummary = {
		TicketId = runState.TicketId,
		Outcome = outcome,
		ActIndex = runState.ActIndex,
		BankedShards = runState.BankedShards,
		RewardMultiplier = runState.RewardMultiplier,
		HigherActExclusiveFlags = cloneBoolMap(_higherActExclusiveFlags),
		UnlockResultsByUserId = unlockResultsByUserId,
		ReleasedUserIds = releasedUserIds,
		FailedReleaseUserIds = failedReleaseUserIds,
		TeleportedToLobby = teleportOk,
		TeleportError = teleportErr,
	}
	_lastEndSummary = summary

	PresentationBus:Emit("RunEnded", {
		TicketId = runState.TicketId,
		Outcome = outcome,
		ActIndex = runState.ActIndex,
		BankedShards = runState.BankedShards,
		RewardMultiplier = runState.RewardMultiplier,
		ReleasedUserIds = table.clone(releasedUserIds),
		TeleportedToLobby = teleportOk,
		VfxKey = if outcome == "Victory" then "Run_Victory_Ascend" else "Run_Defeat_Collapse",
		SfxKey = if outcome == "Victory" then "Run_Victory_Fanfare" else "Run_Defeat_Toll",
	})

	emitStateSync()
	return true, summary, nil
end

function RunDirector:ResolveExtractionDecision(
	choice: ExtractionChoice
): (boolean, ExtractionResolution?, string?)
	local runState = _runState
	if runState == nil then
		return false, nil, "RunNotInitialized"
	end
	if _runEnded then
		return false, nil, "RunAlreadyEnded"
	end
	if runState.Phase ~= "Extraction" then
		return false, nil, "NotInExtractionPhase"
	end
	if choice ~= "SafeExtract" and choice ~= "Descend" then
		return false, nil, "InvalidExtractionChoice"
	end

	if choice == "SafeExtract" then
		-- Return to Aether: bank 100% of accumulated run AetherShards (with current Risk RewardMultiplier) safely and conclude as Victory.
		local extractedShards = math.floor(
			runState.PendingShards * runState.RewardMultiplier * CombatConstants.Extraction.Safe + 0.5
		)
		runState.BankedShards += extractedShards
		runState.PendingShards = 0
		table.clear(runState.ExtractionVotes)

		PresentationBus:Emit("RunSafeExtracted", {
			TicketId = runState.TicketId,
			ActIndex = runState.ActIndex,
			BankedShards = runState.BankedShards,
			RewardMultiplier = runState.RewardMultiplier,
			VfxKey = "Extraction_SafeReturn",
			SfxKey = "Extraction_Success",
		})

		local endOk, endSummary, endErr = RunDirector:EndRun("Victory")
		if not endOk then
			return false, nil, endErr
		end

		return true,
			{
				Choice = "SafeExtract",
				ActIndex = runState.ActIndex,
				RewardMultiplier = runState.RewardMultiplier,
				BankedShards = runState.BankedShards,
				HigherActExclusiveFlags = cloneBoolMap(_higherActExclusiveFlags),
				RunEnded = true,
				EndSummary = endSummary,
			},
			nil
	end

	-- "Descend": advance Act index, apply 1.75x RewardMultiplier, enable higher-Act exclusive unlock flags, and generate next Act map.
	runState.ActIndex += 1
	runState.RewardMultiplier *= CombatConstants.Extraction.DescendMult

	_higherActExclusiveFlags["Act2Plus"] = true
	_higherActExclusiveFlags["HigherActExclusive"] = true
	_higherActExclusiveFlags["Act" .. tostring(runState.ActIndex) .. "Exclusive"] = true

	local nextActId = resolveNextActId(runState, runState.ActIndex)
	local nextActSeed = runState.Seed + runState.ActIndex * 104729
	local nextActMap = MapGenerator:GenerateFromActId(nextActId, runState.ContentPool, nextActSeed, runState.ActIndex)

	runState.CurrentActId = nextActId
	runState.CurrentMap = nextActMap
	runState.EncountersClearedInAct = 0
	runState.EncountersSinceLastRune = 0
	runState.CampfiresVisited = 0
	runState.Phase = "MapSelect"
	table.clear(runState.ExtractionVotes)

	for _, playerRef in ipairs(getJoinedPlayerRefsOrdered()) do
		DataService:MutateProfile(playerRef, function(profile: PlayerProfile)
			profile.Stats.DeepestActReached = math.max(profile.Stats.DeepestActReached, runState.ActIndex)
		end)
	end

	PresentationBus:Emit("RunDescended", {
		TicketId = runState.TicketId,
		ActIndex = runState.ActIndex,
		ActId = nextActId,
		RewardMultiplier = runState.RewardMultiplier,
		HigherActExclusiveFlags = cloneBoolMap(_higherActExclusiveFlags),
		VfxKey = "Extraction_Descend_Rift",
		SfxKey = "Extraction_Descend_Horn",
	})

	emitStateSync()

	return true,
		{
			Choice = "Descend",
			ActIndex = runState.ActIndex,
			RewardMultiplier = runState.RewardMultiplier,
			BankedShards = runState.BankedShards,
			HigherActExclusiveFlags = cloneBoolMap(_higherActExclusiveFlags),
			RunEnded = false,
			EndSummary = nil,
		},
		nil
end

function RunDirector:SubmitExtractionDecision(
	playerRef: PlayerRef,
	choice: ExtractionChoice
): (boolean, ExtractionResolution?, string?)
	local runState = _runState
	if runState == nil then
		return false, nil, "RunNotInitialized"
	end
	if _runEnded then
		return false, nil, "RunAlreadyEnded"
	end
	if runState.Phase ~= "Extraction" then
		return false, nil, "NotInExtractionPhase"
	end
	if choice ~= "SafeExtract" and choice ~= "Descend" then
		return false, nil, "InvalidExtractionChoice"
	end
	if _playersByUserId[playerRef.UserId] == nil then
		return false, nil, "NotRunParticipant"
	end

	runState.ExtractionVotes[tostring(playerRef.UserId)] = choice

	PresentationBus:Emit("ExtractionVoteRecorded", {
		TicketId = runState.TicketId,
		UserId = playerRef.UserId,
		Choice = choice,
		SfxKey = "UI_Vote_Cast",
	})

	local activePlayers = getJoinedPlayerRefsOrdered()
	local safeVotes = 0
	local descendVotes = 0
	local allVoted = true

	for _, memberRef in ipairs(activePlayers) do
		local vote = runState.ExtractionVotes[tostring(memberRef.UserId)]
		if vote == nil then
			allVoted = false
			break
		elseif vote == "SafeExtract" then
			safeVotes += 1
		elseif vote == "Descend" then
			descendVotes += 1
		end
	end

	if not allVoted then
		emitStateSync()
		return true, nil, nil
	end

	local winningChoice: ExtractionChoice
	if descendVotes > safeVotes then
		winningChoice = "Descend"
	elseif safeVotes > descendVotes then
		winningChoice = "SafeExtract"
	else
		-- On tie, honor Host's vote if present; otherwise favor SafeExtract.
		local hostVote = runState.ExtractionVotes[tostring(runState.HostUserId)]
		winningChoice = if hostVote == "Descend" then "Descend" else "SafeExtract"
	end

	return RunDirector:ResolveExtractionDecision(winningChoice)
end

function RunDirector:HandleDefeat(): (boolean, RunEndSummary?, string?)
	local runState = _runState
	if runState == nil then
		return false, nil, "RunNotInitialized"
	end
	local prevSummary = _lastEndSummary
	if _runEnded and prevSummary ~= nil then
		return true, prevSummary, nil
	end

	-- Act 2+ Defeat: retain 40% of accumulated shards, losing the Descend risk multiplier.
	-- Act 1 Defeat: retain 0 pending shards.
	if runState.ActIndex >= 2 then
		local retainedShards = math.floor(runState.PendingShards * CombatConstants.Extraction.Act2DefeatKeep + 0.5)
		runState.BankedShards += retainedShards
	end
	runState.PendingShards = 0
	runState.RewardMultiplier = 1.0
	table.clear(runState.ExtractionVotes)

	return RunDirector:EndRun("Defeat")
end

function RunDirector:AreActiveMonstersDefeated(): boolean
	if #_activeMonsters == 0 then
		return false
	end
	for _, monster in ipairs(_activeMonsters) do
		if monster.CombatState ~= "Dead" and monster.HP > 0 then
			return false
		end
	end
	return true
end

function RunDirector:AreAllPlayersDefeated(): boolean
	local players = getJoinedPlayerRefsOrdered()
	if #players == 0 then
		return false
	end
	for _, playerRef in ipairs(players) do
		local entity = _entitiesByUserId[playerRef.UserId]
		if entity ~= nil and entity.CombatState ~= "Dead" and entity.HP > 0 then
			return false
		end
	end
	return true
end

function RunDirector:Tick(_dt: number): ()
	local runState = _runState
	if runState == nil or _runEnded then
		return
	end
	if runState.Phase == "Encounter" or runState.Phase == "Boss" then
		if RunDirector:AreAllPlayersDefeated() then
			RunDirector:HandleDefeat()
		elseif RunDirector:AreActiveMonstersDefeated() then
			RunDirector:CompleteCurrentNode({ Victory = true })
		end
	end
end

function RunDirector:Reset(): ()
	clearActiveMonsters()

	local visitId = _activeCampfireVisitId
	if visitId ~= nil then
		CampfireService:CloseSession(visitId)
		_activeCampfireVisitId = nil
	end

	local runState = _runState
	if runState ~= nil then
		EncounterResolver:ClearRunEncounter(runState.TicketId)
	end

	for _, entity in pairs(_entitiesByUserId) do
		cleanupPlayerEntity(entity)
	end

	table.clear(_playersByUserId)
	table.clear(_entitiesByUserId)
	table.clear(_profilesByUserId)
	table.clear(_startedRunRecorded)
	table.clear(_reconciledByUserId)
	table.clear(_earnedUnlocks)
	table.clear(_earnedUnlockSet)
	table.clear(_higherActExclusiveFlags)

	_manifest = nil
	_runState = nil
	_hostContentPoolFinalized = false
	_bossDefeatedRecordedForAct = 0
	_studioFallbackConfig = nil
	_lobbyPlaceId = PlaceIds.LobbyPlaceId
	_runEnded = false
	_lastEndSummary = nil
	_stateSyncCallback = nil
	_initialized = false
end

return RunDirector
