--!strict

-- Stage 2 Track D verification suite (Hard Rule 6: returns function(): () using assert()).
-- Verifies:
--   1. LoadoutService validation & persistence (valid starter + Vessel succeeds; locked/non-starter/invalid/class-disallowed rejected).
--   2. MetaShopService purchases (deducts AetherShards, permanently unlocks Base & Encounter items, rejects insufficient shards,
--      rejects DLC items when pack unowned without deducting shards, succeeds once pack is owned).
--   3. PartyService Host DLC config (owning Host enables DLC_TestPack + mix toggles; guests join without owning DLC;
--      non-owning Host rejected; MaxPlayers enforced; SanitizeHostPacks strips revoked packs).
--   4. TeleportHandoffController exact pre-teleport order:
--      WriteManifest -> SaveAndRelease (every member) -> TeleportAdapter:TeleportPartyToGame with ONLY { TicketId },
--      plus clean abort safety when Validation, WriteManifest, or SaveAndRelease fails.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local PlaceIds = require(ReplicatedStorage.Shared.Config.PlaceIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local DataService = require(ServerScriptService.Shared.DataService)
local PackService = require(ServerScriptService.Shared.PackService)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local RunHandoffService = require(ServerScriptService.Shared.RunHandoffService)
local TeleportAdapter = require(ServerScriptService.Shared.TeleportAdapter)

local LoadoutService = require(script.Parent.Parent.LoadoutService)
local MetaShopService = require(script.Parent.Parent.MetaShopService)
local PartyService = require(script.Parent.Parent.PartyService)
local TeleportHandoffController = require(script.Parent.Parent.TeleportHandoffController)

local TEST_LOCKED_STARTER_WEAPON_ID = "Test_Lobby_LockedStarterSpear"
local TEST_NON_STARTER_WEAPON_ID = "Test_Lobby_NonStarterGreatAxe"
local TEST_DLC_SHARD_WEAPON_ID = "Test_Lobby_DLC_AstralBlade"
local TEST_RESTRICTED_CLASS_ID = "Test_Lobby_SwordOnlyClass"
local TEST_SHARD_EVENT_ID = "Test_Lobby_ShardShrineEvent"
local TEST_DLC_ACT_ID = "Test_Lobby_DLC_Act2Void"

local function containsString(list: { string }, target: string): boolean
	for _, item in ipairs(list) do
		if item == target then
			return true
		end
	end
	return false
end

local function makeTestHitbox(): CombatTypes.HitboxSpec
	return {
		Shape = "Box",
		Size = Vector3.new(4, 4, 5),
	}
end

local function makeWeaponDef(
	id: string,
	packId: string,
	isStarter: boolean,
	unlock: ContentTypes.UnlockMetadata
): ContentTypes.WeaponDef
	return {
		Id = id,
		PackId = packId,
		Name = id,
		Description = "Test weapon " .. id,
		Unlock = unlock,
		IsStarter = isStarter,
		BaseDamage = 15,
		ComboSteps = {},
		M2ManaCost = 20,
		M2Cooldown = 3,
		M2Hitbox = makeTestHitbox(),
		M2Presentation = { AnimKey = id .. "_M2" },
		CriticalDamageMult = 2.0,
		CriticalHitbox = makeTestHitbox(),
		CriticalPresentation = { AnimKey = id .. "_Crit" },
	}
end

local function registerIfMissing(category: ContentTypes.ContentCategory, def: ContentTypes.AnyContentDef): ()
	if ContentRegistry:GetById(def.Id) == nil then
		ContentRegistry:Register(category, def)
	end
end

-- Self-contained content bootstrap: loads any real content modules first, then fills in missing
-- canonical definitions + isolated Test_Lobby_* fixtures so this test runs cleanly in parallel or post-integration.
local function ensureTestContent(): ()
	ContentRegistry:Init()

	local defaultUnlock: ContentTypes.UnlockMetadata = { Method = "Default" }

	-- Canonical starter weapons (only if Track A hasn't loaded them yet)
	registerIfMissing("Weapons", makeWeaponDef(ContentIds.Weapons.Sword, ContentIds.Packs.Base, true, defaultUnlock))
	registerIfMissing("Weapons", makeWeaponDef(ContentIds.Weapons.Staff, ContentIds.Packs.Base, true, defaultUnlock))
	registerIfMissing("Weapons", makeWeaponDef(ContentIds.Weapons.Knife, ContentIds.Packs.Base, true, defaultUnlock))

	-- Canonical classes (only if Track B hasn't loaded them yet)
	local aetherClass: ContentTypes.ClassDef = {
		Id = ContentIds.Classes.AetherSpellcaster,
		PackId = ContentIds.Packs.Base,
		Name = "Aether Spellcaster",
		Description = "Test fallback Aether Spellcaster",
		Unlock = defaultUnlock,
		BaseStats = { MaxHP = 100, MaxMana = 120 },
		AllowedStarterWeapons = nil,
	}
	registerIfMissing("Classes", aetherClass)

	local runeWhispererClass: ContentTypes.ClassDef = {
		Id = ContentIds.Classes.RuneWhisperer,
		PackId = ContentIds.Packs.Base,
		Name = "Rune Whisperer",
		Description = "Test fallback Rune Whisperer",
		Unlock = defaultUnlock,
		BaseStats = { MaxHP = 100, MaxMana = 100 },
		AllowedStarterWeapons = nil,
	}
	registerIfMissing("Classes", runeWhispererClass)

	-- Canonical races (only if Track B hasn't loaded them yet)
	local vesselRace: ContentTypes.RaceDef = {
		Id = ContentIds.Races.Vessel,
		PackId = ContentIds.Packs.Base,
		Name = "Vessel",
		Description = "Default balanced race",
		Unlock = defaultUnlock,
		StatBonuses = {},
	}
	registerIfMissing("Races", vesselRace)

	local cragbornRace: ContentTypes.RaceDef = {
		Id = ContentIds.Races.Cragborn,
		PackId = ContentIds.Packs.Base,
		Name = "Cragborn",
		Description = "Unlockable Earth lineage",
		Unlock = { Method = "Shards", ShardCost = 150 },
		StatBonuses = {},
	}
	registerIfMissing("Races", cragbornRace)

	-- Canonical Act 1 (only if Track C hasn't loaded it yet)
	local act1Def: ContentTypes.ActDef = {
		Id = ContentIds.Acts.Act1_Forest,
		PackId = ContentIds.Packs.Base,
		Name = "Act 1: Forest",
		Description = "Base Act 1",
		Unlock = defaultUnlock,
		ActOrder = 1,
		MonsterPoolIds = {},
		ElitePoolIds = {},
		BossMonsterId = "Act1_Boss",
		EventPoolIds = {},
		PuzzlePoolIds = {},
		BaseShardReward = 50,
	}
	registerIfMissing("Acts", act1Def)

	-- Isolated Track D synthetic fixtures
	registerIfMissing(
		"Weapons",
		makeWeaponDef(TEST_LOCKED_STARTER_WEAPON_ID, ContentIds.Packs.Base, true, {
			Method = "Shards",
			ShardCost = 100,
		})
	)
	registerIfMissing(
		"Weapons",
		makeWeaponDef(TEST_NON_STARTER_WEAPON_ID, ContentIds.Packs.Base, false, defaultUnlock)
	)
	registerIfMissing(
		"Weapons",
		makeWeaponDef(TEST_DLC_SHARD_WEAPON_ID, ContentIds.Packs.DLC_TestPack, true, {
			Method = "Shards",
			ShardCost = 120,
			RequiredPackId = ContentIds.Packs.DLC_TestPack,
		})
	)

	local restrictedClass: ContentTypes.ClassDef = {
		Id = TEST_RESTRICTED_CLASS_ID,
		PackId = ContentIds.Packs.Base,
		Name = "Sword-Only Vanguard",
		Description = "Tests ClassDef.AllowedStarterWeapons restriction",
		Unlock = defaultUnlock,
		BaseStats = { MaxHP = 110, MaxMana = 90 },
		AllowedStarterWeapons = { ContentIds.Weapons.Sword },
	}
	registerIfMissing("Classes", restrictedClass)

	local shardEvent: ContentTypes.EventDef = {
		Id = TEST_SHARD_EVENT_ID,
		PackId = ContentIds.Packs.Base,
		Name = "Shard Shrine Encounter",
		Description = "Unlockable Base encounter event",
		Unlock = { Method = "Shards", ShardCost = 60 },
		Rarity = "Rare",
		Choices = {},
	}
	registerIfMissing("Events", shardEvent)

	local dlcAct: ContentTypes.ActDef = {
		Id = TEST_DLC_ACT_ID,
		PackId = ContentIds.Packs.DLC_TestPack,
		Name = "Act 2: Void Expanse",
		Description = "DLC Act requiring DLC_TestPack",
		Unlock = {
			Method = "PackOwned",
			RequiredPackId = ContentIds.Packs.DLC_TestPack,
		},
		ActOrder = 2,
		MonsterPoolIds = {},
		ElitePoolIds = {},
		BossMonsterId = "Void_Boss",
		EventPoolIds = {},
		PuzzlePoolIds = {},
		BaseShardReward = 90,
	}
	registerIfMissing("Acts", dlcAct)
end

local function resetAllTestState(): ()
	TeleportHandoffController:ResetForTests()
	PartyService:ResetForTests()
	PackService:ResetForTests()
	TeleportAdapter:ClearMockHistory()
	DataService:ResetForTests(true)
	PresentationBus:Reset()
	ContentRegistry:Reset()
end

local function setupIsolatedEnvironment(): ()
	resetAllTestState()
	DataService:SetMockMode(true)
	DataService:SetRetryConfig(2, 0)
	RunHandoffService:SetRetryConfig(2, 0)
	TeleportAdapter:SetMockMode(true)
	PresentationBus:SetRemoteBroadcastEnabled(false)
	PresentationBus:SetCaptureEnabled(true)
	ensureTestContent()
end

local function testLoadoutValidationAndPersistence(): ()
	setupIsolatedEnvironment()

	local player: ProfileTypes.PlayerRef = { UserId = 50001, Name = "LoadoutTester" }
	PackService:SetMockOwnedPacks(player.UserId, { ContentIds.Packs.Base })

	-- Unloaded profile must fail validation cleanly
	local unloadedOk, unloadedErr = LoadoutService:ValidateLoadout(player, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	})
	assert(not unloadedOk and unloadedErr == "ProfileNotLoaded", "ValidateLoadout must reject unloaded profile")

	local profile, loadErr = DataService:LoadProfile(player)
	assert(profile ~= nil and loadErr == nil, "LoadProfile failed for LoadoutTester")

	-- Valid starter + Vessel loadout succeeds and persists to SavedLoadout
	local setOk, savedLoadout, setErr = LoadoutService:SetLoadout(player, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Staff,
	})
	assert(setOk and setErr == nil and savedLoadout ~= nil, string.format("Valid loadout failed: %s", tostring(setErr)))
	assert(profile.SavedLoadout.ClassId == ContentIds.Classes.AetherSpellcaster, "ClassId must persist to SavedLoadout")
	assert(profile.SavedLoadout.RaceId == ContentIds.Races.Vessel, "RaceId must persist to SavedLoadout")
	assert(profile.SavedLoadout.StarterWeaponId == ContentIds.Weapons.Staff, "StarterWeaponId must persist to SavedLoadout")

	-- Verify PresentationBus emitted LobbyLoadoutUpdated with string keys
	local captured = PresentationBus:GetCaptured()
	assert(#captured == 1 and captured[1].EventType == "LobbyLoadoutUpdated", "SetLoadout must emit LobbyLoadoutUpdated")
	assert(typeof(captured[1].Payload.SfxKey) == "string", "LobbyLoadoutUpdated must include string SfxKey")

	-- Individual slot setters work cleanly
	local classOk, afterClass = LoadoutService:SetClass(player, ContentIds.Classes.RuneWhisperer)
	assert(classOk and afterClass ~= nil and profile.SavedLoadout.ClassId == ContentIds.Classes.RuneWhisperer, "SetClass must persist RuneWhisperer")
	local weaponOk, afterWeapon = LoadoutService:SetStarterWeapon(player, ContentIds.Weapons.Knife)
	assert(weaponOk and afterWeapon ~= nil and profile.SavedLoadout.StarterWeaponId == ContentIds.Weapons.Knife, "SetStarterWeapon must persist Knife")

	-- Locked race (Cragborn) must be rejected without mutating SavedLoadout
	local lockedRaceOk, _, lockedRaceErr = LoadoutService:SetRace(player, ContentIds.Races.Cragborn)
	assert(not lockedRaceOk and lockedRaceErr == "RaceLocked", string.format("Expected RaceLocked, got %s", tostring(lockedRaceErr)))
	assert(profile.SavedLoadout.RaceId == ContentIds.Races.Vessel, "Rejected race must not overwrite SavedLoadout")

	-- Locked starter weapon must be rejected
	local lockedWeaponOk, _, lockedWeaponErr = LoadoutService:SetStarterWeapon(player, TEST_LOCKED_STARTER_WEAPON_ID)
	assert(not lockedWeaponOk and lockedWeaponErr == "WeaponLocked", string.format("Expected WeaponLocked, got %s", tostring(lockedWeaponErr)))

	-- Non-starter weapon must be rejected even if Default unlocked
	local nonStarterOk, _, nonStarterErr = LoadoutService:SetStarterWeapon(player, TEST_NON_STARTER_WEAPON_ID)
	assert(not nonStarterOk and nonStarterErr == "WeaponNotStarter", string.format("Expected WeaponNotStarter, got %s", tostring(nonStarterErr)))

	-- Invalid / unknown / wrong-category IDs must be rejected
	local badClassOk, _, badClassErr = LoadoutService:SetClass(player, "NonExistentClass")
	assert(not badClassOk and badClassErr == "UnknownClassId", "Unknown ClassId must be rejected")

	local badRaceOk, _, badRaceErr = LoadoutService:SetRace(player, "NonExistentRace")
	assert(not badRaceOk and badRaceErr == "UnknownRaceId", "Unknown RaceId must be rejected")

	local wrongCategoryOk, _, wrongCategoryErr = LoadoutService:SetStarterWeapon(player, ContentIds.Acts.Act1_Forest)
	assert(not wrongCategoryOk and wrongCategoryErr == "UnknownStarterWeaponId", "Non-weapon content ID must be rejected for StarterWeaponId")

	-- ClassDef.AllowedStarterWeapons must be respected when non-nil
	local disallowedComboOk, _, disallowedComboErr = LoadoutService:SetLoadout(player, {
		ClassId = TEST_RESTRICTED_CLASS_ID,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Staff,
	})
	assert(
		not disallowedComboOk and disallowedComboErr == "StarterWeaponNotAllowedForClass",
		string.format("Expected StarterWeaponNotAllowedForClass, got %s", tostring(disallowedComboErr))
	)

	local allowedComboOk, _, allowedComboErr = LoadoutService:SetLoadout(player, {
		ClassId = TEST_RESTRICTED_CLASS_ID,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	})
	assert(allowedComboOk and allowedComboErr == nil, "Allowed starter weapon for restricted class must succeed")

	local releasedOk = DataService:SaveAndRelease(player)
	assert(releasedOk, "SaveAndRelease failed for LoadoutTester")
end

local function testMetaShopPurchasesAndPackGating(): ()
	setupIsolatedEnvironment()

	local buyer: ProfileTypes.PlayerRef = { UserId = 50002, Name = "ShopTester" }
	PackService:SetMockOwnedPacks(buyer.UserId, { ContentIds.Packs.Base })

	local profile, loadErr = DataService:LoadProfile(buyer)
	assert(profile ~= nil and loadErr == nil, "LoadProfile failed for ShopTester")

	local cragbornDef = ContentRegistry:GetById(ContentIds.Races.Cragborn)
	assert(cragbornDef ~= nil, "Cragborn definition must exist")
	local cragbornCost = cragbornDef.Unlock.ShardCost
	assert(cragbornCost ~= nil, "Cragborn definition must have ShardCost")

	-- 1. Reject purchase with insufficient AetherShards
	local poorOk, poorErr = MetaShopService:PurchaseUnlock(buyer, ContentIds.Races.Cragborn)
	assert(not poorOk and poorErr == "InsufficientShards", string.format("Expected InsufficientShards, got %s", tostring(poorErr)))
	assert(profile.AetherShards == 0 and profile.UnlockedIds[ContentIds.Races.Cragborn] == nil, "Failed purchase must not mutate profile")

	-- 2. Reject non-shard (Default) item
	local defaultOk, defaultErr = MetaShopService:PurchaseUnlock(buyer, ContentIds.Weapons.Sword)
	assert(not defaultOk and (defaultErr == "AlreadyUnlocked" or defaultErr == "NotPurchasableWithShards"), "Default starter Sword must not be purchasable")

	-- 3. Grant shards and permanently unlock Cragborn
	local eventCost = 60
	local dlcWeaponCost = 120
	local startingShards = cragbornCost + eventCost + dlcWeaponCost
	DataService:MutateProfile(buyer, function(p: ProfileTypes.PlayerProfile)
		p.AetherShards = startingShards
	end)

	PresentationBus:ClearCaptured()
	local buyRaceOk, buyRaceErr, remAfterRace = MetaShopService:PurchaseUnlock(buyer, ContentIds.Races.Cragborn)
	assert(buyRaceOk and buyRaceErr == nil, string.format("Cragborn purchase failed: %s", tostring(buyRaceErr)))
	assert(remAfterRace == startingShards - cragbornCost, "Remaining shards mismatch after Cragborn purchase")
	assert(profile.AetherShards == startingShards - cragbornCost, "Profile AetherShards must be deducted")
	assert(profile.UnlockedIds[ContentIds.Races.Cragborn] == true, "Cragborn must be permanently recorded in UnlockedIds")

	local captured = PresentationBus:GetCaptured()
	assert(#captured == 1 and captured[1].EventType == "MetaShopPurchase", "MetaShop purchase must emit PresentationBus event")
	assert(captured[1].Payload.ContentId == ContentIds.Races.Cragborn, "MetaShopPurchase payload must include ContentId")

	-- Duplicate purchase must be rejected with zero shard loss
	local dupOk, dupErr = MetaShopService:PurchaseUnlock(buyer, ContentIds.Races.Cragborn)
	assert(not dupOk and dupErr == "AlreadyUnlocked", "Duplicate purchase must fail with AlreadyUnlocked")
	assert(profile.AetherShards == startingShards - cragbornCost, "Duplicate purchase must not deduct shards")

	-- Newly unlocked Cragborn is now selectable in LoadoutService
	local equipCragbornOk, _, equipCragbornErr = LoadoutService:SetRace(buyer, ContentIds.Races.Cragborn)
	assert(equipCragbornOk and equipCragbornErr == nil, "Unlocked Cragborn must be selectable via LoadoutService")

	-- 4. Unlock an Encounter (Event) with shards
	local buyEventOk, buyEventErr, remAfterEvent = MetaShopService:PurchaseUnlock(buyer, TEST_SHARD_EVENT_ID)
	assert(buyEventOk and buyEventErr == nil and remAfterEvent == dlcWeaponCost, "Encounter shard purchase must succeed")
	assert(profile.UnlockedIds[TEST_SHARD_EVENT_ID] == true, "Encounter unlock must persist in UnlockedIds")

	-- 5. Reject DLC item when player does NOT own DLC_TestPack (do NOT spend shards or add pending unlock)
	local unownedDlcOk, unownedDlcErr = MetaShopService:PurchaseUnlock(buyer, TEST_DLC_SHARD_WEAPON_ID)
	assert(not unownedDlcOk and unownedDlcErr == "PackNotOwned", string.format("Expected PackNotOwned, got %s", tostring(unownedDlcErr)))
	assert(profile.AetherShards == dlcWeaponCost, "Rejected DLC purchase must NOT deduct shards")
	assert(profile.UnlockedIds[TEST_DLC_SHARD_WEAPON_ID] == nil, "Unowned DLC item must NOT be unlocked")
	assert(profile.PendingPackUnlocks[ContentIds.Packs.DLC_TestPack] == nil, "Rejected MetaShop DLC purchase must NOT add PendingPackUnlocks")

	-- 6. Grant DLC_TestPack ownership -> DLC item purchase succeeds
	PackService:GrantMockPackOwnership(buyer.UserId, ContentIds.Packs.DLC_TestPack)
	local ownedDlcOk, ownedDlcErr, remAfterDlc = MetaShopService:PurchaseUnlock(buyer, TEST_DLC_SHARD_WEAPON_ID)
	assert(ownedDlcOk and ownedDlcErr == nil and remAfterDlc == 0, string.format("Owned DLC purchase failed: %s", tostring(ownedDlcErr)))
	assert(profile.AetherShards == 0, "Shards must be deducted to 0 after DLC weapon purchase")
	assert(profile.UnlockedIds[TEST_DLC_SHARD_WEAPON_ID] == true, "Owned DLC item must be permanently unlocked")

	-- Newly unlocked owned DLC starter weapon can now be equipped
	local equipDlcOk, _, equipDlcErr = LoadoutService:SetStarterWeapon(buyer, TEST_DLC_SHARD_WEAPON_ID)
	assert(equipDlcOk and equipDlcErr == nil, "Owned & unlocked DLC starter weapon must be equippable")

	-- Catalog helper lists shard items cleanly
	local catalog = MetaShopService:GetCatalog(buyer)
	assert(#catalog >= 3, "MetaShop catalog must expose shard-purchasable definitions")

	local releasedOk = DataService:SaveAndRelease(buyer)
	assert(releasedOk, "SaveAndRelease failed for ShopTester")
end

local function testHostDlcPartyConfigAndMembership(): ()
	setupIsolatedEnvironment()

	local host: ProfileTypes.PlayerRef = { UserId = 50010, Name = "DlcHost" }
	local guest: ProfileTypes.PlayerRef = { UserId = 50011, Name = "BaseGuest" }
	local extraPlayer: ProfileTypes.PlayerRef = { UserId = 50012, Name = "ThirdPlayer" }

	PackService:SetMockOwnedPacks(host.UserId, { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack })
	PackService:SetMockOwnedPacks(guest.UserId, { ContentIds.Packs.Base })
	PackService:SetMockOwnedPacks(extraPlayer.UserId, { ContentIds.Packs.Base })

	assert(DataService:LoadProfile(host) ~= nil, "Host LoadProfile failed")
	assert(DataService:LoadProfile(guest) ~= nil, "Guest LoadProfile failed")
	assert(DataService:LoadProfile(extraPlayer) ~= nil, "ThirdPlayer LoadProfile failed")

	-- 1. Non-owning Host trying to create party with DLC_TestPack must be rejected
	local badParty, badPartyErr = PartyService:CreateParty(guest, {
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
	})
	assert(
		badParty == nil and badPartyErr ~= nil and string.find(badPartyErr, "HostDoesNotOwnPack", 1, true) ~= nil,
		"Non-owning host must not create party with unowned DLC_TestPack"
	)

	-- Non-owning Host creating Base party then trying to enable DLC_TestPack via UpdateConfig must be rejected
	local guestParty, guestPartyErr = PartyService:CreateParty(guest)
	assert(guestParty ~= nil and guestPartyErr == nil, "Base party creation must succeed for non-owning host")
	local badUpdateOk, badUpdateErr = PartyService:UpdateConfig(guestParty.PartyId, guest, {
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
		MixMonsters = true,
	})
	assert(
		not badUpdateOk and badUpdateErr ~= nil and string.find(badUpdateErr, "HostDoesNotOwnPack", 1, true) ~= nil,
		"Non-owning host must be rejected when enabling unowned DLC_TestPack"
	)
	assert(#guestParty.Config.EnabledPackIds == 1 and guestParty.Config.EnabledPackIds[1] == ContentIds.Packs.Base, "Guest party EnabledPackIds must remain Base only")
	local disbandedGuestOk = PartyService:DisbandParty(guestParty.PartyId, guest)
	assert(disbandedGuestOk, "Host must be able to disband own party")

	-- 2. Owning Host creates and configures party with DLC_TestPack + mix toggles + DLC Act
	local party, createErr = PartyService:CreateParty(host, {
		MaxPlayers = 2,
	})
	assert(party ~= nil and createErr == nil, string.format("Host CreateParty failed: %s", tostring(createErr)))

	local cfgOk, cfgErr = PartyService:UpdateConfig(party.PartyId, host, {
		ActId = TEST_DLC_ACT_ID,
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
		MixMonsters = true,
		MixWeapons = true,
		MixEncounters = false,
		Difficulty = 2,
	})
	assert(cfgOk and cfgErr == nil, string.format("Owning host DLC config failed: %s", tostring(cfgErr)))
	assert(containsString(party.Config.EnabledPackIds, ContentIds.Packs.Base), "EnabledPackIds must contain Base")
	assert(containsString(party.Config.EnabledPackIds, ContentIds.Packs.DLC_TestPack), "EnabledPackIds must contain DLC_TestPack")
	assert(party.Config.MixMonsters == true and party.Config.MixWeapons == true and party.Config.MixEncounters == false, "Mix toggles must persist")
	assert(party.Config.ActId == TEST_DLC_ACT_ID and party.Config.Difficulty == 2, "ActId and Difficulty must persist")

	-- 3. Guest without DLC joins Host's DLC party cleanly; non-host cannot configure; MaxPlayers enforced
	local joinOk, joinErr = PartyService:JoinParty(party.PartyId, guest)
	assert(joinOk and joinErr == nil, string.format("Guest without DLC must be able to join Host DLC party: %s", tostring(joinErr)))

	local guestCfgOk, guestCfgErr = PartyService:UpdateConfig(party.PartyId, guest, { MixEncounters = true })
	assert(not guestCfgOk and guestCfgErr == "OnlyHostCanConfigure", "Guest must not be allowed to modify party config")

	local fullOk, fullErr = PartyService:JoinParty(party.PartyId, extraPlayer)
	assert(not fullOk and fullErr == "PartyFull", string.format("Expected PartyFull at MaxPlayers=2, got %s", tostring(fullErr)))

	-- 4. If Host ownership is revoked, ValidatePartyConfig rejects and SanitizeHostPacks strips unowned DLC pack
	PackService:SetMockOwnedPacks(host.UserId, { ContentIds.Packs.Base })
	local revokedValid, revokedErr = PartyService:ValidatePartyConfig(party.PartyId)
	assert(not revokedValid and revokedErr ~= nil, "ValidatePartyConfig must fail if Host no longer owns enabled DLC pack")

	local stripped = PartyService:SanitizeHostPacks(party.PartyId)
	assert(stripped ~= nil and #stripped == 1 and stripped[1] == ContentIds.Packs.Base, "SanitizeHostPacks must strip unowned DLC packs")
	assert(party.Config.ActId == ContentIds.Acts.Act1_Forest, "SanitizeHostPacks must fall back ActId when DLC act pack is stripped")

	-- Guest leaves cleanly, Host disbands
	local leaveOk = PartyService:LeaveParty(party.PartyId, guest)
	assert(leaveOk and PartyService:GetPartyForPlayer(guest) == nil, "Guest LeaveParty must clear membership")
	local disbandOk = PartyService:DisbandParty(party.PartyId, host)
	assert(disbandOk and PartyService:GetParty(party.PartyId) == nil, "Host DisbandParty must remove party")

	assert(DataService:SaveAndRelease(host), "SaveAndRelease failed for DlcHost")
	assert(DataService:SaveAndRelease(guest), "SaveAndRelease failed for BaseGuest")
	assert(DataService:SaveAndRelease(extraPlayer), "SaveAndRelease failed for ThirdPlayer")
end

local function testPreTeleportCallOrderAndAbortSafety(): ()
	setupIsolatedEnvironment()

	local host: ProfileTypes.PlayerRef = { UserId = 50020, Name = "LaunchHost" }
	local guest: ProfileTypes.PlayerRef = { UserId = 50021, Name = "LaunchGuest" }

	PackService:SetMockOwnedPacks(host.UserId, { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack })
	PackService:SetMockOwnedPacks(guest.UserId, { ContentIds.Packs.Base })

	assert(DataService:LoadProfile(host) ~= nil, "Host LoadProfile failed")
	assert(DataService:LoadProfile(guest) ~= nil, "Guest LoadProfile failed")

	assert(
		LoadoutService:SetLoadout(host, {
			ClassId = ContentIds.Classes.AetherSpellcaster,
			RaceId = ContentIds.Races.Vessel,
			StarterWeaponId = ContentIds.Weapons.Staff,
		}),
		"Host loadout update failed"
	)
	assert(
		LoadoutService:SetLoadout(guest, {
			ClassId = ContentIds.Classes.RuneWhisperer,
			RaceId = ContentIds.Races.Vessel,
			StarterWeaponId = ContentIds.Weapons.Knife,
		}),
		"Guest loadout update failed"
	)

	local party, partyErr = PartyService:CreateParty(host, {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
		MixMonsters = true,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = 4,
	})
	assert(party ~= nil and partyErr == nil, "CreateParty failed for launch test")
	assert(PartyService:JoinParty(party.PartyId, guest), "Guest JoinParty failed")

	-- A. Validation abort when not all members are ready (zero side effects)
	assert(PartyService:SetReady(party.PartyId, host, true), "Host SetReady failed")
	local unreadyCalls: { string } = {}
	local unreadyOk, unreadyRes, unreadyErr = TeleportHandoffController:LaunchParty(party.PartyId, 111, {
		WriteManifest = function(manifest: RunTypes.RunManifest): (boolean, string?)
			table.insert(unreadyCalls, "WriteManifest")
			return RunHandoffService:WriteManifest(manifest)
		end,
		SaveAndRelease = function(p: ProfileTypes.PlayerRef): (boolean, string?)
			table.insert(unreadyCalls, "SaveAndRelease:" .. tostring(p.UserId))
			return DataService:SaveAndRelease(p)
		end,
		TeleportPartyToGame = function(
			placeId: number,
			players: { ProfileTypes.PlayerRef },
			tpData: RunTypes.TeleportDataPayload
		): (boolean, string?)
			table.insert(unreadyCalls, "TeleportPartyToGame")
			return TeleportAdapter:TeleportPartyToGame(placeId, players, tpData)
		end,
	})
	assert(not unreadyOk and unreadyErr == "NotAllMembersReady", "Launch must abort when any member is unready")
	assert(unreadyRes.FailedStage == "Validation", "FailedStage must be Validation for unready member")
	assert(#unreadyCalls == 0, "Validation failure must NOT call WriteManifest, SaveAndRelease, or Teleport")

	-- Ready the guest
	assert(PartyService:SetReady(party.PartyId, guest, true), "Guest SetReady failed")

	-- B. Abort safety when WriteManifest fails -> SaveAndRelease and Teleport MUST NOT run
	local writeFailCalls: { string } = {}
	local writeFailOk, writeFailRes, writeFailErr = TeleportHandoffController:LaunchParty(party.PartyId, 222, {
		WriteManifest = function(_manifest: RunTypes.RunManifest): (boolean, string?)
			table.insert(writeFailCalls, "WriteManifest")
			return false, "SimulatedDataStoreOutage"
		end,
		SaveAndRelease = function(p: ProfileTypes.PlayerRef): (boolean, string?)
			table.insert(writeFailCalls, "SaveAndRelease:" .. tostring(p.UserId))
			return DataService:SaveAndRelease(p)
		end,
		TeleportPartyToGame = function(
			placeId: number,
			players: { ProfileTypes.PlayerRef },
			tpData: RunTypes.TeleportDataPayload
		): (boolean, string?)
			table.insert(writeFailCalls, "TeleportPartyToGame")
			return TeleportAdapter:TeleportPartyToGame(placeId, players, tpData)
		end,
	})
	assert(not writeFailOk and writeFailErr == "SimulatedDataStoreOutage", "Launch must abort with WriteManifest error")
	assert(writeFailRes.FailedStage == "WriteManifest", "FailedStage must be WriteManifest")
	assert(#writeFailCalls == 1 and writeFailCalls[1] == "WriteManifest", "WriteManifest failure must stop before SaveAndRelease and Teleport")
	assert(DataService:GetProfile(host) ~= nil and DataService:GetProfile(guest) ~= nil, "Profiles must remain loaded when WriteManifest aborts")
	assert(#TeleportAdapter:GetMockHistory() == 0, "TeleportAdapter must NOT be called when WriteManifest fails")
	assert(not party.IsLaunching, "Party IsLaunching must reset to false after WriteManifest abort")

	-- C. Abort safety when SaveAndRelease fails for ANY member -> Teleport MUST NOT run
	local saveFailCalls: { string } = {}
	local saveFailOk, saveFailRes = TeleportHandoffController:LaunchParty(party.PartyId, 333, {
		WriteManifest = function(manifest: RunTypes.RunManifest): (boolean, string?)
			table.insert(saveFailCalls, "WriteManifest")
			return RunHandoffService:WriteManifest(manifest)
		end,
		SaveAndRelease = function(p: ProfileTypes.PlayerRef): (boolean, string?)
			table.insert(saveFailCalls, "SaveAndRelease:" .. tostring(p.UserId))
			if p.UserId == guest.UserId then
				return false, "SimulatedSessionLockLost"
			end
			return DataService:SaveAndRelease(p)
		end,
		TeleportPartyToGame = function(
			placeId: number,
			players: { ProfileTypes.PlayerRef },
			tpData: RunTypes.TeleportDataPayload
		): (boolean, string?)
			table.insert(saveFailCalls, "TeleportPartyToGame")
			return TeleportAdapter:TeleportPartyToGame(placeId, players, tpData)
		end,
	})
	assert(not saveFailOk and saveFailRes.FailedStage == "SaveAndRelease", "Launch must abort at SaveAndRelease when any member fails")
	assert(#saveFailCalls == 3, "Expected WriteManifest + Host SaveAndRelease + Guest SaveAndRelease attempt")
	assert(saveFailCalls[1] == "WriteManifest", "Step 1 must be WriteManifest")
	assert(saveFailCalls[2] == "SaveAndRelease:50020", "Step 2 must be Host SaveAndRelease")
	assert(saveFailCalls[3] == "SaveAndRelease:50021", "Step 3 must be Guest SaveAndRelease")
	assert(#saveFailRes.ReleasedUserIds == 1 and saveFailRes.ReleasedUserIds[1] == host.UserId, "ReleasedUserIds must report already-released host")
	assert(#TeleportAdapter:GetMockHistory() == 0, "TeleportAdapter MUST NOT run when SaveAndRelease fails for any member")
	assert(not party.IsLaunching, "Party IsLaunching must reset to false after SaveAndRelease abort")

	-- Reload host profile (since host was released during the simulated partial failure) for happy-path launch
	assert(DataService:LoadProfile(host) ~= nil, "Reloading host profile after aborted launch failed")

	-- D. Happy-path exact pre-teleport call order + strict TeleportData ({ TicketId } only) + manifest round-trip
	local callOrder: { string } = {}
	local capturedPlaceId: number? = nil
	local capturedTeleportData: RunTypes.TeleportDataPayload? = nil
	local capturedPlayerCount = 0

	TeleportHandoffController:SetHooks({
		WriteManifest = function(manifest: RunTypes.RunManifest): (boolean, string?)
			table.insert(callOrder, "WriteManifest")
			return RunHandoffService:WriteManifest(manifest)
		end,
		SaveAndRelease = function(p: ProfileTypes.PlayerRef): (boolean, string?)
			table.insert(callOrder, "SaveAndRelease:" .. tostring(p.UserId))
			return DataService:SaveAndRelease(p)
		end,
		TeleportPartyToGame = function(
			placeId: number,
			players: { ProfileTypes.PlayerRef },
			tpData: RunTypes.TeleportDataPayload
		): (boolean, string?)
			table.insert(callOrder, "TeleportPartyToGame")
			capturedPlaceId = placeId
			capturedTeleportData = tpData
			capturedPlayerCount = #players
			return TeleportAdapter:TeleportPartyToGame(placeId, players, tpData)
		end,
	})

	local launchOk, launchRes, launchErr = TeleportHandoffController:LaunchParty(party.PartyId, 777123)
	TeleportHandoffController:ResetHooks()

	assert(launchOk and launchErr == nil and launchRes.Success, string.format("Happy-path LaunchParty failed: %s", tostring(launchErr)))
	local launchManifest = launchRes.Manifest
	local launchTicketId = launchRes.TicketId
	assert(launchManifest ~= nil and launchTicketId ~= nil and launchTicketId ~= "", "LaunchResult must include Manifest and TicketId")

	-- Assert exact call order: WriteManifest -> SaveAndRelease (every member) -> TeleportPartyToGame
	assert(#callOrder == 4, string.format("Expected exactly 4 handoff calls, got %d", #callOrder))
	assert(callOrder[1] == "WriteManifest", "1st handoff call MUST be WriteManifest")
	assert(callOrder[2] == "SaveAndRelease:50020", "2nd handoff call MUST be SaveAndRelease for Host")
	assert(callOrder[3] == "SaveAndRelease:50021", "3rd handoff call MUST be SaveAndRelease for Guest")
	assert(callOrder[4] == "TeleportPartyToGame", "4th handoff call MUST be TeleportPartyToGame")

	-- Assert TeleportData carries ONLY { TicketId = manifest.TicketId }
	assert(capturedPlaceId == PlaceIds.GamePlaceId, "TeleportPartyToGame must target PlaceIds.GamePlaceId")
	assert(capturedPlayerCount == 2, "TeleportPartyToGame must receive both party members")
	assert(capturedTeleportData ~= nil, "Captured TeleportData must be non-nil")

	local tpKeyCount = 0
	for key, val in pairs((capturedTeleportData :: unknown) :: { [string]: unknown }) do
		tpKeyCount += 1
		assert(key == "TicketId", string.format("Forbidden TeleportData key detected: %s", tostring(key)))
		assert(val == launchTicketId, "TeleportData.TicketId must match manifest.TicketId")
	end
	assert(tpKeyCount == 1, "TeleportData MUST contain strictly 1 key (TicketId)")

	-- Assert MemberLoadouts strictly uses tostring(userId) string keys (Hard Rule 5)
	local loadoutKeyCount = 0
	for key in pairs((launchManifest.MemberLoadouts :: unknown) :: { [unknown]: unknown }) do
		loadoutKeyCount += 1
		assert(typeof(key) == "string", "RunManifest.MemberLoadouts keys MUST be strings (tostring(userId))")
	end
	assert(loadoutKeyCount == 2, "RunManifest.MemberLoadouts must contain entries for both members")
	assert(launchManifest.MemberLoadouts["50020"].StarterWeaponId == ContentIds.Weapons.Staff, "Host manifest loadout mismatch")
	assert(launchManifest.MemberLoadouts["50021"].StarterWeaponId == ContentIds.Weapons.Knife, "Guest manifest loadout mismatch")

	-- Assert real Stage 1 DataStore/Manifest/Teleport state
	assert(DataService:GetProfile(host) == nil and DataService:GetProfile(guest) == nil, "All member profiles must be released before teleport")
	local persistedManifest, readErr = RunHandoffService:ReadManifest(launchTicketId)
	assert(persistedManifest ~= nil and readErr == nil, string.format("ReadManifest round-trip failed: %s", tostring(readErr)))
	assert(persistedManifest.Seed == 777123, "Manifest Seed override must persist")
	local hostValid, hostLoadout = RunHandoffService:ValidateMember(persistedManifest, host)
	local guestValid, guestLoadout = RunHandoffService:ValidateMember(persistedManifest, guest)
	assert(hostValid and hostLoadout ~= nil and hostLoadout.StarterWeaponId == ContentIds.Weapons.Staff, "Host manifest validation failed")
	assert(guestValid and guestLoadout ~= nil and guestLoadout.ClassId == ContentIds.Classes.RuneWhisperer, "Guest manifest validation failed")

	local history = TeleportAdapter:GetMockHistory()
	assert(#history == 2 and history[1].Kind == "ReserveServer" and history[2].Kind == "TeleportToGame", "TeleportAdapter mock history mismatch")
	local tpRecordData = history[2].TeleportData
	assert(tpRecordData ~= nil and tpRecordData.TicketId == launchTicketId, "TeleportAdapter mock record must carry TicketId")
	assert(PartyService:GetParty(party.PartyId) == nil, "Launched party must be removed after successful teleport")

	-- E. Studio negative local-server test UserIds (-1, -2) end-to-end launch safety
	local studioHost: ProfileTypes.PlayerRef = { UserId = -1, Name = "StudioHost" }
	local studioGuest: ProfileTypes.PlayerRef = { UserId = -2, Name = "StudioGuest" }
	assert(DataService:LoadProfile(studioHost) ~= nil, "StudioHost LoadProfile failed")
	assert(DataService:LoadProfile(studioGuest) ~= nil, "StudioGuest LoadProfile failed")
	local studioParty = PartyService:CreateParty(studioHost)
	assert(studioParty ~= nil, "StudioHost CreateParty failed")
	assert(PartyService:JoinParty(studioParty.PartyId, studioGuest), "StudioGuest JoinParty failed")
	assert(PartyService:SetReady(studioParty.PartyId, studioHost, true), "StudioHost SetReady failed")
	assert(PartyService:SetReady(studioParty.PartyId, studioGuest, true), "StudioGuest SetReady failed")

	local studioLaunchOk, studioLaunchRes, studioLaunchErr = TeleportHandoffController:LaunchParty(studioParty.PartyId, 4242)
	local studioManifest = studioLaunchRes.Manifest
	assert(studioLaunchOk and studioLaunchErr == nil and studioManifest ~= nil, string.format("Studio negative UserId launch failed: %s", tostring(studioLaunchErr)))
	assert(studioManifest.MemberLoadouts["-1"] ~= nil, "Negative UserId must use tostring(userId) key '-1'")
	assert(studioManifest.MemberLoadouts["-2"] ~= nil, "Negative UserId must use tostring(userId) key '-2'")
end

return function(): ()
	local ok, err = pcall(function()
		testLoadoutValidationAndPersistence()
		testMetaShopPurchasesAndPackGating()
		testHostDlcPartyConfigAndMembership()
		testPreTeleportCallOrderAndAbortSafety()
	end)

	-- Always clean up all mock state, profiles, parties, hooks, and temporary ContentRegistry defs.
	resetAllTestState()

	if not ok then
		error(err, 0)
	end
end
