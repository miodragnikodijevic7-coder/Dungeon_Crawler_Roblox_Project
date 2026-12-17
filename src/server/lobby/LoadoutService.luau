--!strict

-- Lobby LoadoutService:
-- Selects and validates a player's ClassId, RaceId, and StarterWeaponId against ContentRegistry,
-- PackService ownership, ClassDef.AllowedStarterWeapons, and PlayerProfile.UnlockedIds,
-- persisting validated selections to PlayerProfile.SavedLoadout via DataService:MutateProfile.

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

export type PlayerRef = ProfileTypes.PlayerRef
export type PlayerProfile = ProfileTypes.PlayerProfile
export type PlayerLoadout = RunTypes.PlayerLoadout

local FROZEN_STARTER_WEAPONS: { [string]: boolean } = {
	[ContentIds.Weapons.Sword] = true,
	[ContentIds.Weapons.Staff] = true,
	[ContentIds.Weapons.Knife] = true,
}

local DEFAULT_ALWAYS_UNLOCKED_IDS: { [string]: boolean } = {
	[ContentIds.Weapons.Sword] = true,
	[ContentIds.Weapons.Staff] = true,
	[ContentIds.Weapons.Knife] = true,
	[ContentIds.Classes.AetherSpellcaster] = true,
	[ContentIds.Classes.RuneWhisperer] = true,
	[ContentIds.Races.Vessel] = true,
}

local function cloneLoadout(loadout: PlayerLoadout): PlayerLoadout
	return {
		ClassId = loadout.ClassId,
		RaceId = loadout.RaceId,
		StarterWeaponId = loadout.StarterWeaponId,
	}
end

local function containsString(list: { string }, target: string): boolean
	for _, item in ipairs(list) do
		if item == target then
			return true
		end
	end
	return false
end

local function isNonEmptyString(value: unknown): boolean
	return typeof(value) == "string" and (value :: string) ~= ""
end

local function hasRequiredPackAccess(playerRef: PlayerRef, def: ContentTypes.AnyContentDef): boolean
	local packId = ContentRegistry:GetPackId(def.Id) or ContentIds.Packs.Base
	if packId ~= "" and packId ~= ContentIds.Packs.Base then
		if not PackService:PlayerOwnsPack(playerRef, packId) then
			return false
		end
	end

	local requiredPackId = def.Unlock.RequiredPackId
	if requiredPackId ~= nil and requiredPackId ~= "" and requiredPackId ~= ContentIds.Packs.Base then
		if not PackService:PlayerOwnsPack(playerRef, requiredPackId) then
			return false
		end
	end

	return true
end

local function isUnlockedForPlayer(
	playerRef: PlayerRef,
	profile: PlayerProfile,
	def: ContentTypes.AnyContentDef
): (boolean, string?)
	if not hasRequiredPackAccess(playerRef, def) then
		return false, "PackNotOwned"
	end

	if DEFAULT_ALWAYS_UNLOCKED_IDS[def.Id] == true then
		return true, nil
	end

	local method = def.Unlock.Method
	if method == "Default" then
		return true, nil
	end

	if method == "PackOwned" then
		-- Pack access was already validated above.
		return true, nil
	end

	if profile.UnlockedIds[def.Id] == true then
		return true, nil
	end

	return false, "Locked"
end

local LoadoutService = {}

function LoadoutService:ValidateLoadout(
	playerRef: PlayerRef,
	loadout: PlayerLoadout,
	profileOverride: PlayerProfile?
): (boolean, string?)
	if typeof(loadout) ~= "table" then
		return false, "InvalidLoadout"
	end

	local profile = if profileOverride ~= nil then profileOverride else DataService:GetProfile(playerRef)
	if profile == nil then
		return false, "ProfileNotLoaded"
	end

	-- 1. Validate ClassId
	if not isNonEmptyString(loadout.ClassId) then
		return false, "InvalidClassId"
	end
	local rawClassDef = ContentRegistry:GetById(loadout.ClassId)
	local classCategory = ContentRegistry:GetCategory(loadout.ClassId)
	if rawClassDef == nil or classCategory ~= "Classes" then
		return false, "UnknownClassId"
	end
	local classDef = rawClassDef :: ContentTypes.ClassDef
	local classUnlocked, classLockReason = isUnlockedForPlayer(playerRef, profile, classDef)
	if not classUnlocked then
		return false, if classLockReason == "PackNotOwned" then "ClassPackNotOwned" else "ClassLocked"
	end

	-- 2. Validate RaceId
	if not isNonEmptyString(loadout.RaceId) then
		return false, "InvalidRaceId"
	end
	local rawRaceDef = ContentRegistry:GetById(loadout.RaceId)
	local raceCategory = ContentRegistry:GetCategory(loadout.RaceId)
	if rawRaceDef == nil or raceCategory ~= "Races" then
		return false, "UnknownRaceId"
	end
	local raceDef = rawRaceDef :: ContentTypes.RaceDef
	local raceUnlocked, raceLockReason = isUnlockedForPlayer(playerRef, profile, raceDef)
	if not raceUnlocked then
		return false, if raceLockReason == "PackNotOwned" then "RacePackNotOwned" else "RaceLocked"
	end

	-- 3. Validate StarterWeaponId
	if not isNonEmptyString(loadout.StarterWeaponId) then
		return false, "InvalidStarterWeaponId"
	end
	local rawWeaponDef = ContentRegistry:GetById(loadout.StarterWeaponId)
	local weaponCategory = ContentRegistry:GetCategory(loadout.StarterWeaponId)
	if rawWeaponDef == nil or weaponCategory ~= "Weapons" then
		return false, "UnknownStarterWeaponId"
	end
	local weaponDef = rawWeaponDef :: ContentTypes.WeaponDef

	local isStarterWeapon = weaponDef.IsStarter == true or FROZEN_STARTER_WEAPONS[weaponDef.Id] == true
	if not isStarterWeapon then
		return false, "WeaponNotStarter"
	end

	local allowedForClass = classDef.AllowedStarterWeapons
	if allowedForClass ~= nil and not containsString(allowedForClass, weaponDef.Id) then
		return false, "StarterWeaponNotAllowedForClass"
	end

	local weaponUnlocked, weaponLockReason = isUnlockedForPlayer(playerRef, profile, weaponDef)
	if not weaponUnlocked then
		return false, if weaponLockReason == "PackNotOwned" then "WeaponPackNotOwned" else "WeaponLocked"
	end

	return true, nil
end

function LoadoutService:GetLoadout(playerRef: PlayerRef): (PlayerLoadout?, string?)
	local profile = DataService:GetProfile(playerRef)
	if profile == nil then
		return nil, "ProfileNotLoaded"
	end
	return cloneLoadout(profile.SavedLoadout), nil
end

function LoadoutService:GetValidatedLoadout(playerRef: PlayerRef): (PlayerLoadout?, string?)
	local loadout, getErr = self:GetLoadout(playerRef)
	if loadout == nil then
		return nil, getErr
	end

	local valid, validErr = self:ValidateLoadout(playerRef, loadout)
	if not valid then
		return nil, validErr
	end

	return loadout, nil
end

function LoadoutService:SetLoadout(
	playerRef: PlayerRef,
	loadout: PlayerLoadout
): (boolean, PlayerLoadout?, string?)
	local valid, validErr = self:ValidateLoadout(playerRef, loadout)
	if not valid then
		return false, nil, validErr
	end

	local sanitized = cloneLoadout(loadout)
	local mutated = DataService:MutateProfile(playerRef, function(profile: PlayerProfile)
		profile.SavedLoadout = cloneLoadout(sanitized)
	end)
	if not mutated then
		return false, nil, "ProfileNotLoaded"
	end

	PresentationBus:Emit("LobbyLoadoutUpdated", {
		UserId = playerRef.UserId,
		ClassId = sanitized.ClassId,
		RaceId = sanitized.RaceId,
		StarterWeaponId = sanitized.StarterWeaponId,
		AnimKey = "Lobby_Loadout_Equip",
		VfxKey = "Lobby_Loadout_Swap",
		SfxKey = "UI_Loadout_Confirm",
	})

	return true, sanitized, nil
end

function LoadoutService:SetClass(
	playerRef: PlayerRef,
	classId: string
): (boolean, PlayerLoadout?, string?)
	local current, err = self:GetLoadout(playerRef)
	if current == nil then
		return false, nil, err
	end
	current.ClassId = classId
	return self:SetLoadout(playerRef, current)
end

function LoadoutService:SetRace(
	playerRef: PlayerRef,
	raceId: string
): (boolean, PlayerLoadout?, string?)
	local current, err = self:GetLoadout(playerRef)
	if current == nil then
		return false, nil, err
	end
	current.RaceId = raceId
	return self:SetLoadout(playerRef, current)
end

function LoadoutService:SetStarterWeapon(
	playerRef: PlayerRef,
	weaponId: string
): (boolean, PlayerLoadout?, string?)
	local current, err = self:GetLoadout(playerRef)
	if current == nil then
		return false, nil, err
	end
	current.StarterWeaponId = weaponId
	return self:SetLoadout(playerRef, current)
end

return LoadoutService
