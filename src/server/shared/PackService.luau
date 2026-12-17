--!strict

-- DLC-first PackService:
-- 1. Validates Host owned packs (with Studio mock override).
-- 2. Builds party RunContentPool honoring MixMonsters, MixWeapons, MixEncounters toggles.
-- 3. Grants unlocks into UnlockedIds if owned or PendingPackUnlocks[PackId] if guest.
-- 4. Auto-reconciles pending unlocks when a player joins after purchasing a pack.

local MarketplaceService = game:GetService("MarketplaceService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local DataService = require(script.Parent.DataService)

export type PlayerRef = ProfileTypes.PlayerRef
export type PlayerProfile = ProfileTypes.PlayerProfile
export type PackDef = ContentTypes.PackDef
export type LobbyConfig = RunTypes.LobbyConfig
export type RunContentPool = RunTypes.RunContentPool
export type GrantUnlockResult = "Unlocked" | "Pending" | "AlreadyUnlocked"

local _packs: { [string]: PackDef } = {}
local _mockOwnedPacks: { [number]: { [string]: boolean } } = {}
local _liveOwnershipCache: { [number]: { [string]: boolean } } = {}
local _gamePassCheckerOverride: ((userId: number, gamePassId: number) -> boolean)? = nil

local function registerBuiltInPacks(): ()
	_packs[ContentIds.Packs.Base] = {
		Id = ContentIds.Packs.Base,
		Name = "Base Game",
		Description = "Core co-op roguelike content owned by every player.",
		IsBase = true,
		GamePassId = nil,
		Unlock = { Method = "Default" },
	}

	_packs[ContentIds.Packs.DLC_TestPack] = {
		Id = ContentIds.Packs.DLC_TestPack,
		Name = "DLC Test Pack",
		Description = "Verification pack for DLC host-sharing, mix-and-match toggles, and guest pending unlocks.",
		IsBase = false,
		GamePassId = nil,
		Unlock = {
			Method = "PackOwned",
			RequiredPackId = ContentIds.Packs.DLC_TestPack,
		},
	}
end

registerBuiltInPacks()

local function containsString(list: { string }, target: string): boolean
	for _, item in ipairs(list) do
		if item == target then
			return true
		end
	end
	return false
end

local function extractSortedIds(
	defs: { ContentTypes.AnyContentDef },
	unlockedIds: { [string]: boolean }?
): { string }
	local ids: { string } = {}
	for _, def in ipairs(defs) do
		local allowed = true
		if unlockedIds ~= nil then
			local method = def.Unlock.Method
			if method ~= "Default" and method ~= "PackOwned" then
				allowed = unlockedIds[def.Id] == true
			end
		end
		if allowed then
			table.insert(ids, def.Id)
		end
	end
	table.sort(ids)
	return ids
end

local PackService = {}

function PackService:RegisterPack(packDef: PackDef): ()
	assert(typeof(packDef.Id) == "string" and packDef.Id ~= "", "PackDef.Id must be a non-empty string")
	_packs[packDef.Id] = packDef
end

function PackService:GetPack(packId: string): PackDef?
	return _packs[packId]
end

function PackService:SetMockOwnedPacks(userId: number, packIds: { string }): ()
	local owned: { [string]: boolean } = {
		[ContentIds.Packs.Base] = true,
	}
	for _, packId in ipairs(packIds) do
		owned[packId] = true
	end
	_mockOwnedPacks[userId] = owned
	_liveOwnershipCache[userId] = nil
end

function PackService:GrantMockPackOwnership(userId: number, packId: string): ()
	local owned = _mockOwnedPacks[userId]
	if owned == nil then
		owned = { [ContentIds.Packs.Base] = true }
		_mockOwnedPacks[userId] = owned
	end
	owned[packId] = true
	_liveOwnershipCache[userId] = nil
end

function PackService:ClearMockOwnership(userId: number?): ()
	if userId ~= nil then
		_mockOwnedPacks[userId] = nil
		_liveOwnershipCache[userId] = nil
	else
		table.clear(_mockOwnedPacks)
		table.clear(_liveOwnershipCache)
	end
end

function PackService:ClearOwnershipCache(userId: number?): ()
	if userId ~= nil then
		_liveOwnershipCache[userId] = nil
	else
		table.clear(_liveOwnershipCache)
	end
end

function PackService:SetGamePassCheckerForTests(checker: ((userId: number, gamePassId: number) -> boolean)?): ()
	_gamePassCheckerOverride = checker
end

function PackService:PlayerOwnsPack(playerRef: PlayerRef, packId: string): boolean
	if packId == "" or packId == ContentIds.Packs.Base then
		return true
	end

	local packDef = _packs[packId]
	if packDef ~= nil and packDef.IsBase then
		return true
	end

	local userId = playerRef.UserId

	-- Studio/test mock ownership override takes precedence when configured for this user.
	local mockOwned = _mockOwnedPacks[userId]
	if mockOwned ~= nil then
		return mockOwned[packId] == true
	end

	local cachedUser = _liveOwnershipCache[userId]
	if cachedUser ~= nil and cachedUser[packId] ~= nil then
		return cachedUser[packId]
	end

	if packDef == nil or packDef.GamePassId == nil or packDef.GamePassId <= 0 then
		return false
	end

	local gamePassId = packDef.GamePassId
	local ok, owns = pcall(function()
		if _gamePassCheckerOverride ~= nil then
			return _gamePassCheckerOverride(userId, gamePassId)
		end
		return MarketplaceService:UserOwnsGamePassAsync(userId, gamePassId)
	end)

	-- Never cache failed MarketplaceService lookups so transient errors cannot lock out paying DLC owners.
	if not ok then
		return false
	end

	local result = owns == true
	if cachedUser == nil then
		cachedUser = {}
		_liveOwnershipCache[userId] = cachedUser
	end
	cachedUser[packId] = result
	return result
end

function PackService:ValidateHostPacks(host: PlayerRef, requestedPackIds: { string }): { string }
	local validated: { string } = { ContentIds.Packs.Base }
	local seen: { [string]: boolean } = {
		[ContentIds.Packs.Base] = true,
	}

	for _, packId in ipairs(requestedPackIds) do
		if not seen[packId] and PackService:PlayerOwnsPack(host, packId) then
			seen[packId] = true
			table.insert(validated, packId)
		end
	end

	table.sort(validated)
	return validated
end

function PackService:BuildRunContentPool(
	host: PlayerRef,
	lobbyConfig: LobbyConfig,
	unlockedIds: { [string]: boolean }?
): RunContentPool
	local activePackIds = PackService:ValidateHostPacks(host, lobbyConfig.EnabledPackIds)

	local actPackId = ContentRegistry:GetPackId(lobbyConfig.ActId)
	local selectedActPackId = if actPackId ~= nil and containsString(activePackIds, actPackId)
		then actPackId
		else ContentIds.Packs.Base

	local monsterPackIds: { string } = if lobbyConfig.MixMonsters then activePackIds else { selectedActPackId }
	local weaponPackIds: { string } = if lobbyConfig.MixWeapons then activePackIds else { selectedActPackId }
	local encounterPackIds: { string } = if lobbyConfig.MixEncounters then activePackIds else { selectedActPackId }

	local allowedMonsters = ContentRegistry:Query({
		Category = "Monsters",
		PackIds = monsterPackIds,
	})
	local allowedWeapons = ContentRegistry:Query({
		Category = "Weapons",
		PackIds = weaponPackIds,
	})
	local allowedEvents = ContentRegistry:Query({
		Category = "Events",
		PackIds = encounterPackIds,
	})
	local allowedPuzzles = ContentRegistry:Query({
		Category = "Puzzles",
		PackIds = encounterPackIds,
	})
	local allowedRunes = ContentRegistry:Query({
		Category = "Runes",
		PackIds = activePackIds,
	})
	local allowedScrolls = ContentRegistry:Query({
		Category = "Scrolls",
		PackIds = activePackIds,
	})
	local allowedActs = ContentRegistry:Query({
		Category = "Acts",
		PackIds = activePackIds,
	})

	return {
		HostUserId = host.UserId,
		SelectedActId = lobbyConfig.ActId,
		SelectedActPackId = selectedActPackId,
		ActivePackIds = activePackIds,
		MonsterPackIds = monsterPackIds,
		WeaponPackIds = weaponPackIds,
		EncounterPackIds = encounterPackIds,
		AllowedMonsterIds = extractSortedIds(allowedMonsters, unlockedIds),
		AllowedWeaponIds = extractSortedIds(allowedWeapons, unlockedIds),
		AllowedEventIds = extractSortedIds(allowedEvents, unlockedIds),
		AllowedPuzzleIds = extractSortedIds(allowedPuzzles, unlockedIds),
		AllowedRuneIds = extractSortedIds(allowedRunes, unlockedIds),
		AllowedScrollIds = extractSortedIds(allowedScrolls, unlockedIds),
		AllowedActIds = extractSortedIds(allowedActs, unlockedIds),
	}
end

function PackService:GrantUnlock(
	playerRef: PlayerRef,
	contentId: string,
	packId: string?,
	profileOverride: PlayerProfile?
): GrantUnlockResult
	assert(typeof(contentId) == "string" and contentId ~= "", "GrantUnlock requires a non-empty contentId")

	local profile = if profileOverride ~= nil then profileOverride else DataService:GetProfile(playerRef)
	assert(profile ~= nil, string.format("Cannot GrantUnlock '%s': profile not loaded for user %d", contentId, playerRef.UserId))

	if profile.UnlockedIds[contentId] == true then
		return "AlreadyUnlocked"
	end

	local resolvedPackId: string = if packId ~= nil and packId ~= ""
		then packId
		else (ContentRegistry:GetPackId(contentId) or ContentIds.Packs.Base)

	if PackService:PlayerOwnsPack(playerRef, resolvedPackId) then
		profile.UnlockedIds[contentId] = true
		local pendingBucket = profile.PendingPackUnlocks[resolvedPackId]
		if pendingBucket ~= nil then
			pendingBucket[contentId] = nil
			if next(pendingBucket) == nil then
				profile.PendingPackUnlocks[resolvedPackId] = nil
			end
		end
		return "Unlocked"
	end

	local pendingBucket = profile.PendingPackUnlocks[resolvedPackId]
	if pendingBucket == nil then
		pendingBucket = {}
		profile.PendingPackUnlocks[resolvedPackId] = pendingBucket
	end
	pendingBucket[contentId] = true
	return "Pending"
end

function PackService:ReconcilePendingUnlocks(
	playerRef: PlayerRef,
	profileOverride: PlayerProfile?
): { string }
	local profile = if profileOverride ~= nil then profileOverride else DataService:GetProfile(playerRef)
	if profile == nil then
		return {}
	end

	local reconciled: { string } = {}
	local packsToClear: { string } = {}

	for packId, pendingMap in pairs(profile.PendingPackUnlocks) do
		if PackService:PlayerOwnsPack(playerRef, packId) then
			for contentId, isPending in pairs(pendingMap) do
				if isPending and profile.UnlockedIds[contentId] ~= true then
					profile.UnlockedIds[contentId] = true
					table.insert(reconciled, contentId)
				end
			end
			table.insert(packsToClear, packId)
		end
	end

	for _, packId in ipairs(packsToClear) do
		profile.PendingPackUnlocks[packId] = nil
	end

	table.sort(reconciled)
	return reconciled
end

function PackService:ResetForTests(): ()
	table.clear(_packs)
	table.clear(_mockOwnedPacks)
	table.clear(_liveOwnershipCache)
	_gamePassCheckerOverride = nil
	registerBuiltInPacks()
end

return PackService
