--!strict

-- Lobby MetaShopService:
-- Allows players to spend AetherShards to permanently unlock Weapons, Races, Classes,
-- or Encounters (Events, Puzzles, Acts, Monsters) and any other shard-purchasable content.
-- Rejects purchases if content is missing, non-shard, already unlocked, unaffordable,
-- or belongs to an unowned DLC pack. Atomically deducts shards and records the unlock.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)

local DataService = require(ServerScriptService.Shared.DataService)
local PackService = require(ServerScriptService.Shared.PackService)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

export type PlayerRef = ProfileTypes.PlayerRef
export type PlayerProfile = ProfileTypes.PlayerProfile
export type ContentCategory = ContentTypes.ContentCategory
export type AnyContentDef = ContentTypes.AnyContentDef

export type MetaShopCatalogEntry = {
	ContentId: string,
	Category: ContentCategory,
	Name: string,
	Description: string,
	PackId: string,
	ShardCost: number,
	IsUnlocked: boolean,
	OwnsPack: boolean,
	CanAfford: boolean,
}

local PURCHASABLE_CATEGORIES: { [string]: boolean } = {
	Weapons = true,
	Races = true,
	Classes = true,
	Events = true,
	Puzzles = true,
	Acts = true,
	Monsters = true,
	Runes = true,
	Scrolls = true,
}

local function isFinitePositiveInteger(value: unknown): boolean
	if typeof(value) ~= "number" then
		return false
	end
	local num = value :: number
	return num > 0 and num == num and math.abs(num) ~= math.huge and num == math.floor(num)
end

local function playerOwnsRequiredPacks(playerRef: PlayerRef, def: AnyContentDef): (boolean, string)
	local packId = ContentRegistry:GetPackId(def.Id) or ContentIds.Packs.Base
	if not PackService:PlayerOwnsPack(playerRef, packId) then
		return false, packId
	end

	local requiredPackId = def.Unlock.RequiredPackId
	if requiredPackId ~= nil and requiredPackId ~= "" and requiredPackId ~= packId then
		if not PackService:PlayerOwnsPack(playerRef, requiredPackId) then
			return false, requiredPackId
		end
	end

	return true, packId
end

local function validatePurchaseRequest(
	playerRef: PlayerRef,
	profile: PlayerProfile,
	contentId: string
): (boolean, string?, AnyContentDef?, ContentCategory?, string?, number?)
	if typeof(contentId) ~= "string" or contentId == "" then
		return false, "InvalidContentId", nil, nil, nil, nil
	end

	local def = ContentRegistry:GetById(contentId)
	local category = ContentRegistry:GetCategory(contentId)
	if def == nil or category == nil then
		return false, "ContentNotFound", nil, nil, nil, nil
	end

	if not PURCHASABLE_CATEGORIES[category] then
		return false, "CategoryNotPurchasable", nil, nil, nil, nil
	end

	if profile.UnlockedIds[contentId] == true then
		return false, "AlreadyUnlocked", nil, nil, nil, nil
	end

	local unlock = def.Unlock
	if unlock.Method ~= "Shards" then
		return false, "NotPurchasableWithShards", nil, nil, nil, nil
	end

	local cost = unlock.ShardCost
	if not isFinitePositiveInteger(cost) then
		return false, "InvalidShardCost", nil, nil, nil, nil
	end
	local validatedCost = cost :: number

	local ownsPack, resolvedPackId = playerOwnsRequiredPacks(playerRef, def)
	if not ownsPack then
		return false, "PackNotOwned", nil, nil, nil, nil
	end

	if profile.AetherShards < validatedCost then
		return false, "InsufficientShards", nil, nil, nil, nil
	end

	return true, nil, def, category, resolvedPackId, validatedCost
end

local MetaShopService = {}

function MetaShopService:CanPurchase(playerRef: PlayerRef, contentId: string): (boolean, string?, number?)
	local profile = DataService:GetProfile(playerRef)
	if profile == nil then
		return false, "ProfileNotLoaded", nil
	end

	local ok, err, _def, _category, _packId, cost = validatePurchaseRequest(playerRef, profile, contentId)
	if not ok then
		return false, err, nil
	end
	return true, nil, cost
end

function MetaShopService:PurchaseUnlock(playerRef: PlayerRef, contentId: string): (boolean, string?, number?)
	local profile = DataService:GetProfile(playerRef)
	if profile == nil then
		return false, "ProfileNotLoaded", nil
	end

	local ok, err, _def, category, packId, cost = validatePurchaseRequest(playerRef, profile, contentId)
	if not ok or category == nil or packId == nil or cost == nil then
		return false, err or "PurchaseValidationFailed", nil
	end

	local purchaseSucceeded = false
	local mutationErr: string? = nil
	local remainingShards: number? = nil

	local mutated = DataService:MutateProfile(playerRef, function(mutableProfile: PlayerProfile)
		if mutableProfile.UnlockedIds[contentId] == true then
			mutationErr = "AlreadyUnlocked"
			return
		end
		if mutableProfile.AetherShards < cost then
			mutationErr = "InsufficientShards"
			return
		end

		-- GrantUnlock verifies pack ownership and records into UnlockedIds (clearing any pending bucket).
		-- Deduct shards ONLY when GrantUnlock confirms permanent "Unlocked" status for full atomicity.
		local grantStatus = PackService:GrantUnlock(playerRef, contentId, packId, mutableProfile)
		if grantStatus ~= "Unlocked" then
			mutationErr = if grantStatus == "Pending" then "PackNotOwned" else "AlreadyUnlocked"
			return
		end

		mutableProfile.AetherShards -= cost
		remainingShards = mutableProfile.AetherShards
		purchaseSucceeded = true
	end)

	if not mutated then
		return false, "ProfileNotLoaded", nil
	end
	if not purchaseSucceeded then
		return false, mutationErr or "PurchaseFailed", nil
	end

	PresentationBus:Emit("MetaShopPurchase", {
		UserId = playerRef.UserId,
		ContentId = contentId,
		Category = category,
		PackId = packId,
		ShardCost = cost,
		RemainingShards = remainingShards,
		AnimKey = "Lobby_MetaShop_Unlock",
		VfxKey = "MetaShop_ShardUnlockBurst",
		SfxKey = "UI_MetaShop_Purchase",
	})

	return true, nil, remainingShards
end

function MetaShopService:GetCatalog(
	playerRef: PlayerRef,
	categoryFilter: ContentCategory?
): { MetaShopCatalogEntry }
	local profile = DataService:GetProfile(playerRef)
	local defs: { AnyContentDef } = if categoryFilter ~= nil
		then ContentRegistry:GetByCategory(categoryFilter)
		else ContentRegistry:Query({})

	local entries: { MetaShopCatalogEntry } = {}
	for _, def in ipairs(defs) do
		local category = ContentRegistry:GetCategory(def.Id)
		if
			category ~= nil
			and PURCHASABLE_CATEGORIES[category]
			and def.Unlock.Method == "Shards"
			and isFinitePositiveInteger(def.Unlock.ShardCost)
		then
			local cost = def.Unlock.ShardCost :: number
			local ownsPack, packId = playerOwnsRequiredPacks(playerRef, def)
			local isUnlocked = profile ~= nil and profile.UnlockedIds[def.Id] == true
			local canAfford = profile ~= nil and profile.AetherShards >= cost

			table.insert(entries, {
				ContentId = def.Id,
				Category = category,
				Name = def.Name,
				Description = def.Description,
				PackId = packId,
				ShardCost = cost,
				IsUnlocked = isUnlocked,
				OwnsPack = ownsPack,
				CanAfford = canAfford,
			})
		end
	end

	table.sort(entries, function(a: MetaShopCatalogEntry, b: MetaShopCatalogEntry): boolean
		return a.ContentId < b.ContentId
	end)

	return entries
end

return MetaShopService
