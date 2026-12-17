--!strict

-- Master Integration Suite (Hard Rule 6: exports return function(): () using assert()).
-- Runs ALL Stage 1 & Stage 2 unit tests (Test_01 through Test_05), then executes:
--   1. TeleportHandoffController rollback tests (Step 4 mid-party SaveAndRelease failure & Step 5 Teleport failure).
--   2. Full headless Lobby -> Game -> Lobby round-trip simulation:
--      - Host (DLC_TestPack) + Guest (Base) loadouts, MetaShop unlock, Party LaunchParty, RunDirector join & equips.
--      - Knife 5->4 Crit via Spirit_FracturedCadence + Fire_CinderFinale burn + finalRequiredSteps presentation.
--      - Earth_BastionParry block + Shield + non-double-subtracted Shield absorption.
--      - Air_GaleBlink PhaseBlink + actual M1 timing speedup + fast weapon ManaGain < GainOnHit fix.
--      - AetherSpellcaster 1.4x Mana on off-class Scroll.
--      - RuneWhisperer Campfire UpgradeRune (no HP heal) during real RNG map traversal (Combat, Event, Puzzle, Campfire, Boss).
--      - "Descend" (1.75x + higher-Act flags + Act 2 map) -> Act 2 Defeat (40% retention, losing risk mult)
--        + Guest silent PendingPackUnlocks + SaveAndRelease + TeleportToLobby + Lobby reconciliation.
--      - "SafeExtract" (100% Act 1 Victory) & Act 2 "SafeExtract" (1.75x Victory) round-trips.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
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
local PackService = require(ServerScriptService.Shared.PackService)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local RunHandoffService = require(ServerScriptService.Shared.RunHandoffService)
local Services = require(ServerScriptService.Shared.Services)
local TeleportAdapter = require(ServerScriptService.Shared.TeleportAdapter)

local LoadoutService = require(ServerScriptService.Lobby.LoadoutService)
local MetaShopService = require(ServerScriptService.Lobby.MetaShopService)
local PartyService = require(ServerScriptService.Lobby.PartyService)
local TeleportHandoffController = require(ServerScriptService.Lobby.TeleportHandoffController)

local CombatController = require(script.Parent.Parent.Combat.CombatController)
local DamagePipeline = require(script.Parent.Parent.Combat.DamagePipeline)
local DefenseService = require(script.Parent.Parent.Combat.DefenseService)
local WeaponComboEngine = require(script.Parent.Parent.Combat.WeaponComboEngine)

local CampfireService = require(script.Parent.Parent.Systems.CampfireService)
local ClassService = require(script.Parent.Parent.Systems.ClassService)
local EncounterResolver = require(script.Parent.Parent.Systems.EncounterResolver)
local MapGenerator = require(script.Parent.Parent.Systems.MapGenerator)
local RaceService = require(script.Parent.Parent.Systems.RaceService)
local RunDirector = require(script.Parent.Parent.Systems.RunDirector)
local RuneService = require(script.Parent.Parent.Systems.RuneService)
local ScrollService = require(script.Parent.Parent.Systems.ScrollService)

local Test_01 = require(ServerScriptService.Shared.Tests.Test_01_CoreAndData)
local Test_02 = require(script.Parent.Test_02_CombatWeapons)
local Test_03 = require(script.Parent.Test_03_Builds)
local Test_04 = require(script.Parent.Test_04_MapRNG)
local Test_05 = require(ServerScriptService.Lobby.Tests.Test_05_LobbyHandoff)

local function approxEqual(a: number, b: number, eps: number?): boolean
	return math.abs(a - b) <= (eps or 1e-4)
end

local function containsString(list: { string }, target: string): boolean
	for _, value in ipairs(list) do
		if value == target then
			return true
		end
	end
	return false
end

local function resetAllSystems(clearMockData: boolean): ()
	RunDirector:Reset()
	CombatController:Reset()
	CampfireService:Reset()
	RuneService:Reset()
	ScrollService:Reset()
	ClassService:Reset()
	RaceService:Reset()
	EncounterResolver:ResetForTests()
	TeleportHandoffController:ResetForTests()
	PartyService:ResetForTests()
	PackService:ResetForTests()
	EntityManager:ClearAll()
	PresentationBus:Reset()
	TeleportAdapter:ClearMockHistory()
	DataService:ResetForTests(clearMockData)
	Services:Reset()
	ContentRegistry:Reset()
end

local function setupHeadlessMode(): ()
	DataService:SetMockMode(true)
	DataService:SetRetryConfig(2, 0)
	RunHandoffService:SetRetryConfig(2, 0)
	TeleportAdapter:SetMockMode(true)
	TeleportAdapter:ClearMockHistory()
	PresentationBus:SetRemoteBroadcastEnabled(false)
	PresentationBus:SetCaptureEnabled(true)
	ContentRegistry:Init()
end

local function bitMaskForPlaceType(placeType: RunTypes.PlaceType): number
	if placeType == "Combat" or placeType == "Elite" then
		return 1
	elseif placeType == "Event" then
		return 2
	elseif placeType == "Puzzle" then
		return 4
	end
	return 0
end

local function countMaskBits(mask: number): number
	local count = 0
	if bit32.band(mask, 1) ~= 0 then
		count += 1
	end
	if bit32.band(mask, 2) ~= 0 then
		count += 1
	end
	if bit32.band(mask, 4) ~= 0 then
		count += 1
	end
	return count
end

-- Finds a directed path from StartNodeId's outgoing edges to BossNodeId maximizing coverage of Combat, Event, and Puzzle.
local function findRichPathToBoss(actMap: RunTypes.ActMap): { string }
	type ParentEntry = {
		PrevNodeId: string?,
		PrevMask: number,
	}

	local layers = MapGenerator:GetSortedDepthLayers(actMap)
	local dp: { [string]: { [number]: ParentEntry } } = {}
	dp[actMap.StartNodeId] = {
		[0] = { PrevNodeId = nil, PrevMask = 0 },
	}

	for _, layer in ipairs(layers) do
		for _, node in ipairs(layer) do
			local states = dp[node.NodeId]
			if states ~= nil then
				for mask in pairs(states) do
					for _, nextId in ipairs(node.NextNodeIds) do
						local nextNode = actMap.Nodes[nextId]
						if nextNode ~= nil then
							local nextMask = bit32.bor(mask, bitMaskForPlaceType(nextNode.PlaceType))
							local nextBucket = dp[nextId]
							if nextBucket == nil then
								nextBucket = {}
								dp[nextId] = nextBucket
							end
							if nextBucket[nextMask] == nil then
								nextBucket[nextMask] = {
									PrevNodeId = node.NodeId,
									PrevMask = mask,
								}
							end
						end
					end
				end
			end
		end
	end

	local bossBucket = dp[actMap.BossNodeId]
	assert(bossBucket ~= nil, "BossNodeId must be reachable from StartNodeId")

	local bestMask = -1
	local bestBits = -1
	for mask in pairs(bossBucket) do
		local bits = countMaskBits(mask)
		if bits > bestBits then
			bestBits = bits
			bestMask = mask
		end
	end
	assert(bestMask >= 0, "No valid path mask to BossNodeId found")

	local reversed: { string } = {}
	local cursorId: string? = actMap.BossNodeId
	local cursorMask = bestMask
	while cursorId ~= nil and cursorId ~= actMap.StartNodeId do
		table.insert(reversed, cursorId)
		local bucket = dp[cursorId]
		assert(bucket ~= nil, "Broken DP backtrack bucket")
		local entry = bucket[cursorMask]
		assert(entry ~= nil, "Broken DP backtrack entry")
		cursorId = entry.PrevNodeId
		cursorMask = entry.PrevMask
	end

	local path: { string } = {}
	for i = #reversed, 1, -1 do
		table.insert(path, reversed[i])
	end
	return path
end

local function defeatActiveMonsters(attacker: CombatTypes.Entity): ()
	local api = Services:GetCombatAPI()
	local monsters = RunDirector:GetActiveMonsters()
	for _, monster in ipairs(monsters) do
		if monster.CombatState ~= "Dead" and monster.HP > 0 then
			api:ApplyDamage({
				Source = attacker,
				Target = monster,
				Amount = monster.HP + monster.Shield + 100,
				DamageType = "True",
				PoiseDamage = 0,
				IsCritical = false,
				CanParry = false,
				IgnoreShield = true,
				Cancelled = false,
				ActionKind = "M1",
				SourceId = attacker.Equipped.WeaponId,
				Presentation = { AnimKey = "Debug_Finish" },
				Tags = { NoManaGain = true },
			})
		end
	end
	assert(RunDirector:AreActiveMonstersDefeated(), "All active monsters must be defeated")
end

-- Test A: Verify TeleportHandoffController rollback reloads already-released profiles on Step 4 & Step 5 failures.
local function testTeleportHandoffRollback(): ()
	resetAllSystems(true)
	setupHeadlessMode()

	local host: ProfileTypes.PlayerRef = { UserId = 81001, Name = "RollbackHost" }
	local guest: ProfileTypes.PlayerRef = { UserId = 81002, Name = "RollbackGuest" }

	PackService:SetMockOwnedPacks(host.UserId, { ContentIds.Packs.Base })
	PackService:SetMockOwnedPacks(guest.UserId, { ContentIds.Packs.Base })

	assert(DataService:LoadProfile(host) ~= nil, "RollbackHost LoadProfile failed")
	assert(DataService:LoadProfile(guest) ~= nil, "RollbackGuest LoadProfile failed")

	local party, partyErr = PartyService:CreateParty(host)
	assert(party ~= nil and partyErr == nil, "Rollback CreateParty failed")
	assert(PartyService:JoinParty(party.PartyId, guest), "Rollback Guest JoinParty failed")
	assert(PartyService:SetReady(party.PartyId, host, true), "Rollback Host SetReady failed")
	assert(PartyService:SetReady(party.PartyId, guest, true), "Rollback Guest SetReady failed")

	-- Case 1: Step 4 fails mid-party (Host released, Guest fails) -> Host MUST be reloaded via rollback.
	local rollbackCallsStep4: { number } = {}
	local step4Ok, step4Res = TeleportHandoffController:LaunchParty(party.PartyId, 9001, {
		SaveAndRelease = function(p: ProfileTypes.PlayerRef): (boolean, string?)
			if p.UserId == guest.UserId then
				return false, "SimulatedMidPartyReleaseFailure"
			end
			return DataService:SaveAndRelease(p)
		end,
		LoadProfile = function(p: ProfileTypes.PlayerRef): (ProfileTypes.PlayerProfile?, string?)
			table.insert(rollbackCallsStep4, p.UserId)
			return DataService:LoadProfile(p)
		end,
	})
	assert(not step4Ok and step4Res.FailedStage == "SaveAndRelease", "Mid-party SaveAndRelease must abort at SaveAndRelease")
	assert(#step4Res.ReleasedUserIds == 1 and step4Res.ReleasedUserIds[1] == host.UserId, "Host must be recorded in ReleasedUserIds")
	assert(#rollbackCallsStep4 == 1 and rollbackCallsStep4[1] == host.UserId, "Rollback must reload already-released Host profile")
	assert(
		step4Res.RolledBackUserIds ~= nil
			and #step4Res.RolledBackUserIds == 1
			and step4Res.RolledBackUserIds[1] == host.UserId,
		"LaunchResult.RolledBackUserIds must include reloaded Host"
	)
	assert(DataService:HasLoadedProfile(host), "Host profile must be reloaded in Lobby after Step 4 rollback")
	assert(DataService:HasLoadedProfile(guest), "Guest profile must remain loaded in Lobby after Step 4 abort")
	assert(not party.IsLaunching, "Party IsLaunching must reset to false after Step 4 rollback")
	assert(#TeleportAdapter:GetMockHistory() == 0, "Teleport must not run after Step 4 failure")

	-- Case 2: Step 5 (TeleportPartyToGame) fails after all members were released -> BOTH Host and Guest MUST be reloaded!
	local rollbackCallsStep5: { number } = {}
	local step5Ok, step5Res, step5Err = TeleportHandoffController:LaunchParty(party.PartyId, 9002, {
		LoadProfile = function(p: ProfileTypes.PlayerRef): (ProfileTypes.PlayerProfile?, string?)
			table.insert(rollbackCallsStep5, p.UserId)
			return DataService:LoadProfile(p)
		end,
		TeleportPartyToGame = function(
			_placeId: number,
			_players: { ProfileTypes.PlayerRef },
			_tpData: RunTypes.TeleportDataPayload
		): (boolean, string?)
			return false, "SimulatedTeleportServiceOutage"
		end,
	})
	assert(
		not step5Ok and step5Res.FailedStage == "Teleport" and step5Err == "SimulatedTeleportServiceOutage",
		"Teleport failure must abort cleanly at Teleport stage"
	)
	assert(#step5Res.ReleasedUserIds == 2, "Both members should have been released before Step 5 failure")
	assert(#rollbackCallsStep5 == 2, "Step 5 failure rollback must reload BOTH released profiles")
	assert(
		step5Res.RolledBackUserIds ~= nil and #step5Res.RolledBackUserIds == 2,
		"LaunchResult.RolledBackUserIds must report both reloaded users"
	)
	assert(DataService:HasLoadedProfile(host), "Host profile must be reloaded in Lobby after Step 5 rollback")
	assert(DataService:HasLoadedProfile(guest), "Guest profile must be reloaded in Lobby after Step 5 rollback")
	assert(not party.IsLaunching, "Party IsLaunching must reset to false after Step 5 rollback")
end

-- Test B: Full Headless Lobby -> Game -> Lobby Round-Trip Simulation.
local function testFullLobbyToGameToLobbyRoundTrip(): ()
	resetAllSystems(true)
	setupHeadlessMode()

	local host: ProfileTypes.PlayerRef = { UserId = 80001, Name = "DlcHost" }
	local guest: ProfileTypes.PlayerRef = { UserId = 80002, Name = "BaseGuest" }

	PackService:SetMockOwnedPacks(host.UserId, { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack })
	PackService:SetMockOwnedPacks(guest.UserId, { ContentIds.Packs.Base })

	-- 1. LOBBY: Load profiles, unlock Cragborn for Guest via MetaShop, select Classes, Races, Starter Weapons.
	local hostLobbyProfile = DataService:LoadProfile(host)
	local guestLobbyProfile = DataService:LoadProfile(guest)
	assert(hostLobbyProfile ~= nil and guestLobbyProfile ~= nil, "Lobby LoadProfile failed for Host/Guest")

	DataService:MutateProfile(guest, function(p: ProfileTypes.PlayerProfile)
		p.AetherShards = 150
	end)
	local buyCragbornOk, buyCragbornErr = MetaShopService:PurchaseUnlock(guest, ContentIds.Races.Cragborn)
	assert(buyCragbornOk and buyCragbornErr == nil, string.format("Guest Cragborn purchase failed: %s", tostring(buyCragbornErr)))
	assert(guestLobbyProfile.AetherShards == 0, "Guest shards must be deducted to 0 after buying Cragborn")

	local hostLoadoutOk, _, hostLoadoutErr = LoadoutService:SetLoadout(host, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Knife,
	})
	assert(hostLoadoutOk and hostLoadoutErr == nil, string.format("Host loadout failed: %s", tostring(hostLoadoutErr)))

	local guestLoadoutOk, _, guestLoadoutErr = LoadoutService:SetLoadout(guest, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		RaceId = ContentIds.Races.Cragborn,
		StarterWeaponId = ContentIds.Weapons.Sword,
	})
	assert(guestLoadoutOk and guestLoadoutErr == nil, string.format("Guest loadout failed: %s", tostring(guestLoadoutErr)))

	-- Host creates DLC-enabled party; Base-only Guest joins; both ready up.
	local party, partyErr = PartyService:CreateParty(host, {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
		MixMonsters = true,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = 4,
	})
	assert(party ~= nil and partyErr == nil, string.format("Host CreateParty failed: %s", tostring(partyErr)))
	assert(PartyService:JoinParty(party.PartyId, guest), "Base-only Guest must join Host DLC party cleanly")
	assert(PartyService:SetReady(party.PartyId, host, true), "Host SetReady failed")
	assert(PartyService:SetReady(party.PartyId, guest, true), "Guest SetReady failed")

	-- LaunchParty: WriteManifest -> SaveAndRelease -> TeleportPartyToGame ({ TicketId } only).
	local handoffOrder: { string } = {}
	local launchOk, launchRes, launchErr = TeleportHandoffController:LaunchParty(party.PartyId, 20261217, {
		WriteManifest = function(manifest: RunTypes.RunManifest): (boolean, string?)
			table.insert(handoffOrder, "WriteManifest")
			return RunHandoffService:WriteManifest(manifest)
		end,
		SaveAndRelease = function(p: ProfileTypes.PlayerRef): (boolean, string?)
			table.insert(handoffOrder, "SaveAndRelease:" .. tostring(p.UserId))
			return DataService:SaveAndRelease(p)
		end,
		TeleportPartyToGame = function(
			placeId: number,
			players: { ProfileTypes.PlayerRef },
			tpData: RunTypes.TeleportDataPayload
		): (boolean, string?)
			table.insert(handoffOrder, "TeleportPartyToGame")
			return TeleportAdapter:TeleportPartyToGame(placeId, players, tpData)
		end,
	})
	assert(launchOk and launchErr == nil and launchRes.TeleportData ~= nil, string.format("LaunchParty failed: %s", tostring(launchErr)))
	assert(#handoffOrder == 4, "Expected exact 4 handoff steps")
	assert(handoffOrder[1] == "WriteManifest", "1st handoff call must be WriteManifest")
	assert(handoffOrder[2] == "SaveAndRelease:80001", "2nd handoff call must be Host SaveAndRelease")
	assert(handoffOrder[3] == "SaveAndRelease:80002", "3rd handoff call must be Guest SaveAndRelease")
	assert(handoffOrder[4] == "TeleportPartyToGame", "4th handoff call must be TeleportPartyToGame")
	assert(DataService:GetProfile(host) == nil and DataService:GetProfile(guest) == nil, "Profiles must be released before entering Game server")

	local teleportData = launchRes.TeleportData :: RunTypes.TeleportDataPayload
	TeleportAdapter:ClearMockHistory()

	-- 2. GAME SERVER: RunDirector reads manifest, loads profiles, builds DLC RunContentPool, equips both players.
	RunDirector:Init({
		BindCombatRemote = false,
		LobbyPlaceId = PlaceIds.LobbyPlaceId,
	})
	assert(Services.CombatAPI ~= nil, "Services.CombatAPI MUST be registered before player equips")

	local hostJoinOk, hostEntity, hostJoinErr = RunDirector:HandlePlayerJoin(host, teleportData)
	assert(hostJoinOk and hostEntity ~= nil and hostJoinErr == nil, string.format("Host Game join failed: %s", tostring(hostJoinErr)))

	local guestJoinOk, guestEntity, guestJoinErr = RunDirector:HandlePlayerJoin(guest, teleportData)
	assert(guestJoinOk and guestEntity ~= nil and guestJoinErr == nil, string.format("Guest Game join failed: %s", tostring(guestJoinErr)))

	local runState = RunDirector:GetRunState()
	assert(runState ~= nil and runState.CurrentMap ~= nil, "RunDirector must create RunState and ActMap")
	assert(
		containsString(runState.ContentPool.AllowedMonsterIds, "DLC_RiftProwler"),
		"Host DLC_TestPack + MixMonsters=true must include DLC_RiftProwler in RunContentPool"
	)

	assert(hostEntity.Equipped.ClassId == ContentIds.Classes.AetherSpellcaster, "Host ClassId mismatch")
	assert(hostEntity.Equipped.RaceId == ContentIds.Races.Vessel, "Host RaceId mismatch")
	assert(hostEntity.Equipped.WeaponId == ContentIds.Weapons.Knife, "Host StarterWeaponId mismatch")
	assert(guestEntity.Equipped.ClassId == ContentIds.Classes.RuneWhisperer, "Guest ClassId mismatch")
	assert(guestEntity.Equipped.RaceId == ContentIds.Races.Cragborn, "Guest RaceId mismatch")
	assert(guestEntity.Equipped.WeaponId == ContentIds.Weapons.Sword, "Guest StarterWeaponId mismatch")
	assert(guestEntity.Shield > 0, "Guest Cragborn race must convert 30% MaxHP into starting Shield")

	-- Guardrail: RunDirector must never call EncounterResolver:EnterNode on StartNodeId.
	local actMap1 = runState.CurrentMap :: RunTypes.ActMap
	local startEnterOk, _, startEnterErr = RunDirector:SelectNode(actMap1.StartNodeId)
	assert(not startEnterOk and startEnterErr == "CannotEnterStartNode", "RunDirector must reject entering StartNodeId")

	-- 3. COMBAT & BUILD VERIFICATION:
	local fakeNow = 1000.0
	CombatController:SetClock(function(): number
		return fakeNow
	end)

	hostEntity.CFrame = CFrame.new(0, 0, 0)
	local dummy = EntityManager:CreateMonsterEntity("Integration_TestDummy", {
		Id = "Integration_TestDummy",
		MaxHP = 2000,
		MaxPoise = 500,
		CFrame = CFrame.new(0, 0, -4),
	})

	-- 3a. Baseline Knife takes 5 hits to Crit; equipping Spirit_FracturedCadence drops it to 4 hits + triggers Fire_CinderFinale burn.
	for step = 1, 4 do
		fakeNow += 0.2
		local res = WeaponComboEngine:ExecuteM1(hostEntity, nil, fakeNow)
		assert(res.Success and not res.IsCritical, string.format("Baseline Knife hit %d must not crit yet", step))
	end
	fakeNow += 0.2
	local baselineCrit = WeaponComboEngine:ExecuteM1(hostEntity, nil, fakeNow)
	assert(baselineCrit.Success and baselineCrit.IsCritical and baselineCrit.ComboStepExecuted == 5, "Baseline Knife must crit on hit 5")

	-- Capture baseline Knife step-1 M1 timing before Air_GaleBlink.
	fakeNow += 2.0 -- let combo timeout reset cleanly
	local preBlinkM1 = WeaponComboEngine:ExecuteM1(hostEntity, nil, fakeNow)
	local preTiming = preBlinkM1.Timing
	local preCtx = preBlinkM1.Context
	assert(preBlinkM1.Success and preTiming ~= nil and preCtx ~= nil, "Pre-blink M1 failed")
	local baselineM1Total = preTiming.TotalSeconds
	local baselineM1Windup = preCtx.WindupSeconds
	hostEntity.ComboStep = 0

	assert(RuneService:Equip(hostEntity, ContentIds.Runes.Spirit_FracturedCadence, 1), "Equip Spirit_FracturedCadence failed")
	assert(RuneService:Equip(hostEntity, ContentIds.Runes.Fire_CinderFinale, 1), "Equip Fire_CinderFinale failed")

	local sawCinderFinaleBurn = false
	local burnSub = dummy.Bus.OnTakeDamage:Subscribe(function(ev: CombatTypes.TakeDamageEvent)
		if
			ev.Packet.SourceId == ContentIds.Runes.Fire_CinderFinale
			and ev.Packet.DamageType == "Fire"
			and ev.Packet.Tags["Burn"] == true
		then
			sawCinderFinaleBurn = true
		end
	end)

	PresentationBus:ClearCaptured()
	for step = 1, 3 do
		fakeNow += 0.2
		local res = WeaponComboEngine:ExecuteM1(hostEntity, nil, fakeNow)
		assert(res.Success and not res.IsCritical, string.format("Knife + Spirit_FracturedCadence hit %d must not crit yet", step))
	end
	fakeNow += 0.2
	local spiritCrit = WeaponComboEngine:ExecuteM1(hostEntity, nil, fakeNow)
	assert(
		spiritCrit.Success and spiritCrit.IsCritical and spiritCrit.ComboStepExecuted == 4 and hostEntity.ComboStep == 0,
		"Knife + Spirit_FracturedCadence must drop Crit from 5 hits to 4 hits"
	)
	assert(sawCinderFinaleBurn, "4-hit Knife Critical must trigger Fire_CinderFinale AoE Fire burn")

	local sawFinalRequired4 = false
	for _, ev in ipairs(PresentationBus:GetCaptured()) do
		if ev.EventType == "WeaponCritical" and ev.Payload.RequiredComboSteps == 4 then
			sawFinalRequired4 = true
			break
		end
	end
	assert(sawFinalRequired4, "WeaponCritical presentation must emit finalRequiredSteps (4)")
	burnSub:Disconnect()

	-- 3b. Earth_BastionParry blocks incoming attack, grants Shield, and Shield absorption NEVER double-subtracts.
	assert(RuneService:Equip(hostEntity, ContentIds.Runes.Earth_BastionParry, 1), "Equip Earth_BastionParry failed")
	hostEntity.Shield = 0
	hostEntity.HP = hostEntity.MaxHP
	local dummyHpBeforeParry = dummy.HP

	fakeNow += 1.0
	local parryStart = CombatController:HandleIntent(hostEntity, "Parry", nil, fakeNow)
	assert(parryStart.Accepted, "Parry start failed")

	local parriedHit = DamagePipeline:ApplyDamage({
		Source = dummy,
		Target = hostEntity,
		Amount = 35,
		DamageType = "Physical",
		PoiseDamage = 20,
		IsCritical = false,
		CanParry = true,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "M1",
		SourceId = dummy.ContentId,
		Presentation = { AnimKey = "Dummy_Swing" },
		Tags = {},
	}, fakeNow + 0.05)
	assert(parriedHit.WasParried and not parriedHit.Applied, "Earth_BastionParry must block parryable attack")
	assert(hostEntity.HP == hostEntity.MaxHP, "Parried hit must deal 0 HP damage")
	assert(approxEqual(hostEntity.Shield, 20), string.format("Earth_BastionParry T1 must grant 20 Shield, got %s", tostring(hostEntity.Shield)))
	assert(dummy.HP < dummyHpBeforeParry, "Earth_BastionParry shockwave must damage nearby attacker")

	-- Verify Shield absorption does NOT double-subtract target.Shield!
	local chipHit = DamagePipeline:ApplyDamage({
		Source = dummy,
		Target = hostEntity,
		Amount = 10,
		DamageType = "Physical",
		PoiseDamage = 0,
		IsCritical = false,
		CanParry = false,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "M1",
		SourceId = dummy.ContentId,
		Presentation = { AnimKey = "Dummy_Chip" },
		Tags = {},
	}, fakeNow + 0.10)
	assert(chipHit.Applied and approxEqual(chipHit.ShieldAbsorbed, 10) and approxEqual(chipHit.HpDamage, 0), "10 damage must be fully absorbed by 20 Shield")
	assert(
		approxEqual(hostEntity.Shield, 10),
		string.format("target.Shield must drop from 20 -> 10 (never double-subtracted to 0), got %s", tostring(hostEntity.Shield))
	)
	-- Advance past timed shield duration (5s) and verify clean expiry to 0.
	DefenseService:PruneExpiredShields(hostEntity, fakeNow + 6.0)
	assert(approxEqual(hostEntity.Shield, 0), "Remaining timed shield must expire cleanly to 0")

	-- 3c. Air_GaleBlink shifts Dash to "PhaseBlink" and actually speeds up M1 timing.
	assert(RuneService:Equip(hostEntity, ContentIds.Runes.Air_GaleBlink, 1), "Equip Air_GaleBlink failed")
	fakeNow += 7.0
	hostEntity.ComboStep = 0
	local dashIntent = CombatController:HandleIntent(hostEntity, "Dash", { Direction = Vector3.new(0, 0, -1) }, fakeNow)
	assert(dashIntent.Accepted, "Air_GaleBlink Dash must succeed")
	local dashCtx = dashIntent.Data :: CombatTypes.DashContext
	assert(dashCtx.DashMode == "PhaseBlink" and dashCtx.IsBlink == true, "Air_GaleBlink must shift Dash to PhaseBlink")
	assert(
		hostEntity.Stats:Get("AttackSpeed", fakeNow + 0.05) > 1.0,
		"Air_GaleBlink must grant >1.0 AttackSpeed surge after PhaseBlink"
	)

	-- Move dummy in front of Host's blinked position and verify M1 timing is strictly faster!
	dummy.CFrame = hostEntity.CFrame * CFrame.new(0, 0, -4)
	local postBlinkM1 = WeaponComboEngine:ExecuteM1(hostEntity, nil, fakeNow + 0.05)
	local postTiming = postBlinkM1.Timing
	local postCtx = postBlinkM1.Context
	assert(postBlinkM1.Success and postTiming ~= nil and postCtx ~= nil, "Post-blink M1 failed")
	local fastM1Total = postTiming.TotalSeconds
	local fastM1Windup = postCtx.WindupSeconds
	assert(
		fastM1Total < baselineM1Total and fastM1Windup < baselineM1Windup,
		string.format(
			"Air_GaleBlink AttackSpeed must speed up M1 timing (total %.4f < %.4f, windup %.4f < %.4f)",
			fastM1Total,
			baselineM1Total,
			fastM1Windup,
			baselineM1Windup
		)
	)

	-- 3d. Verify Step 0 stepDef.ManaGain fix: fast weapon with ManaGain < GainOnHit (5 < 12) grants exact 5 Mana.
	local fastWeaponDef: ContentTypes.WeaponDef = {
		Id = "Test_Harness_FastNeedle",
		PackId = ContentIds.Packs.Base,
		Name = "Test Fast Needle",
		Description = "Verifies ManaGain < CombatConstants.Mana.GainOnHit is not over-granted",
		Unlock = { Method = "Default" },
		IsStarter = true,
		BaseDamage = 6,
		ComboSteps = {
			{
				StepIndex = 1,
				DamageMult = 1.0,
				WindupSeconds = 0.05,
				ActiveSeconds = 0.05,
				RecoverySeconds = 0.05,
				Hitbox = { Shape = "Sphere", Radius = 8 },
				ManaGain = 5,
				PoiseDamage = 2,
				Presentation = { AnimKey = "Needle_1" },
			},
			{
				StepIndex = 2,
				DamageMult = 1.0,
				WindupSeconds = 0.05,
				ActiveSeconds = 0.05,
				RecoverySeconds = 0.05,
				Hitbox = { Shape = "Sphere", Radius = 8 },
				ManaGain = 5,
				PoiseDamage = 2,
				Presentation = { AnimKey = "Needle_2" },
			},
		},
		M2ManaCost = 10,
		M2Cooldown = 2.0,
		M2Hitbox = { Shape = "Sphere", Radius = 8 },
		M2Presentation = { AnimKey = "Needle_M2" },
		CriticalDamageMult = 2.0,
		CriticalHitbox = { Shape = "Sphere", Radius = 8 },
		CriticalPresentation = { AnimKey = "Needle_Crit" },
	}
	ContentRegistry:Register("Weapons", fastWeaponDef)
	assert(CombatController:EquipWeapon(hostEntity, "Test_Harness_FastNeedle"), "Equip fast test weapon failed")
	hostEntity.Mana = 10
	local needleHit = WeaponComboEngine:ExecuteM1(hostEntity, nil, fakeNow + 0.15)
	assert(needleHit.Success and #needleHit.TargetsHit == 1, "Fast test weapon M1 must hit dummy")
	assert(
		approxEqual(hostEntity.Mana, 15),
		string.format("Fast weapon with ManaGain=5 must grant exact 5 Mana (10 -> 15), got %s", tostring(hostEntity.Mana))
	)
	assert(CombatController:EquipWeapon(hostEntity, ContentIds.Weapons.Knife), "Restore Knife failed")

	-- 3e. AetherSpellcaster pays 1.4x Mana on off-class Scroll (Whisper_RunicWard base 20 -> 28 Mana).
	local learnedOk, learnedSlot, learnedErr = ScrollService:LearnScroll(hostEntity, "Whisper_RunicWard")
	assert(
		learnedOk and learnedSlot == 1 and learnedErr == nil,
		string.format("AetherSpellcaster must learn off-class Whisper_RunicWard: %s", tostring(learnedErr))
	)
	hostEntity.Mana = 100
	local scrollIntent = CombatController:HandleIntent(hostEntity, "Scroll1", nil, fakeNow + 0.25)
	assert(scrollIntent.Accepted, "AetherSpellcaster Scroll1 intent must succeed")
	local scrollCtx = scrollIntent.Data :: CombatTypes.ScrollCastContext
	assert(
		approxEqual(scrollCtx.ManaCost, 28) and approxEqual(hostEntity.Mana, 72),
		string.format("AetherSpellcaster must pay 1.4x Mana (28) on off-class scroll, remaining Mana=%s", tostring(hostEntity.Mana))
	)

	-- Clean up combat dummy before traversing the Act 1 RNG map.
	EntityManager:RemoveEntity(dummy.Id)
	CombatController:SetClock(nil)
	hostEntity.CFrame = CFrame.new(0, 0, 0)
	hostEntity.HP = hostEntity.MaxHP
	guestEntity.HP = guestEntity.MaxHP

	-- 4. TRAVERSE REAL ACT 1 RNG MAP: Combat + Event + Puzzle + Campfire (RuneWhisperer UpgradeRune) + Boss.
	assert(RuneService:Equip(guestEntity, ContentIds.Runes.Water_TidalFlow, 1), "Equip Water_TidalFlow on Guest failed")

	local path = findRichPathToBoss(actMap1)
	local sawCombat = false
	local sawEvent = false
	local sawPuzzle = false
	local sawCampfire = false
	local sawBoss = false
	local testedRuneWhispererCampfire = false

	for _, nodeId in ipairs(path) do
		local node = actMap1.Nodes[nodeId]
		assert(node ~= nil, string.format("Path node %s missing", nodeId))

		local enterOk, activeState, enterErr = RunDirector:SelectNode(nodeId)
		assert(enterOk and activeState ~= nil and enterErr == nil, string.format("SelectNode(%s) failed: %s", nodeId, tostring(enterErr)))

		if node.PlaceType == "Combat" or node.PlaceType == "Elite" then
			sawCombat = true
			assert(#RunDirector:GetActiveMonsters() >= 1, "Combat/Elite node must spawn active monsters")
			defeatActiveMonsters(hostEntity)
			local compOk, _, compErr = RunDirector:CompleteCurrentNode({ Victory = true })
			assert(compOk and compErr == nil, string.format("Combat CompleteCurrentNode failed: %s", tostring(compErr)))
		elseif node.PlaceType == "Event" then
			sawEvent = true
			local evtSession = activeState.EventSession
			assert(evtSession ~= nil, "Event node must create EventSession")
			local chosenChoice = evtSession.EventDef.Choices[1]
			local actOk, actRes, actErr = RunDirector:SubmitEventChoice(chosenChoice.ChoiceId, false)
			assert(actOk and actRes ~= nil and actErr == nil, string.format("SubmitEventChoice failed: %s", tostring(actErr)))
			if not actRes.ReadyToComplete then
				-- Choice triggered an ambush squad; defeat ambush before completing Event node.
				defeatActiveMonsters(hostEntity)
			end
			local compOk, _, compErr = RunDirector:CompleteCurrentNode({ Victory = true })
			assert(compOk and compErr == nil, string.format("Event CompleteCurrentNode failed: %s", tostring(compErr)))
		elseif node.PlaceType == "Puzzle" then
			sawPuzzle = true
			local pzlSession = activeState.PuzzleSession
			assert(pzlSession ~= nil, "Puzzle node must create PuzzleSession")
			local lastRes: EncounterResolver.NodeActionResult? = nil
			for _, stepToken in ipairs(pzlSession.SolutionSteps) do
				local stepOk, stepRes, stepErr = RunDirector:SubmitPuzzleStep(stepToken, false)
				assert(stepOk and stepRes ~= nil and stepErr == nil, string.format("SubmitPuzzleStep failed: %s", tostring(stepErr)))
				lastRes = stepRes
			end
			assert(lastRes ~= nil and lastRes.ReadyToComplete, "Solved puzzle must be ReadyToComplete")
			local compOk, _, compErr = RunDirector:CompleteCurrentNode({ Victory = true })
			assert(compOk and compErr == nil, string.format("Puzzle CompleteCurrentNode failed: %s", tostring(compErr)))
		elseif node.PlaceType == "Campfire" then
			sawCampfire = true
			if not testedRuneWhispererCampfire then
				testedRuneWhispererCampfire = true
				-- Injure Guest (RuneWhisperer) and Host; Guest upgrades Water_TidalFlow instead of healing!
				guestEntity.HP = 40
				hostEntity.HP = 50

				local guestOpts = RunDirector:GetCampfireOptions(guest)
				local hasUpgradeRune = false
				for _, opt in ipairs(guestOpts) do
					if opt.OptionId == "UpgradeRune" then
						hasUpgradeRune = true
						break
					end
				end
				assert(hasUpgradeRune, "RuneWhisperer must receive UpgradeRune option at Campfire")

				local upOk, upRes, upErr = RunDirector:SubmitCampfireChoice(guest, {
					OptionId = "UpgradeRune",
					RuneId = ContentIds.Runes.Water_TidalFlow,
				}, false)
				assert(upOk and upRes ~= nil and upErr == nil, string.format("RuneWhisperer UpgradeRune failed: %s", tostring(upErr)))
				assert(
					RuneService:GetRuneTier(guestEntity, ContentIds.Runes.Water_TidalFlow) == 2,
					"RuneWhisperer Campfire UpgradeRune must upgrade Water_TidalFlow to Tier 2"
				)
				assert(guestEntity.HP == 40, "RuneWhisperer UpgradeRune must NOT heal HP")

				-- Host rests and heals
				local restOk, restRes, restErr = RunDirector:SubmitCampfireChoice(host, {
					OptionId = "Rest",
				}, false)
				assert(restOk and restRes ~= nil and restErr == nil and hostEntity.HP > 50, "Host Campfire Rest must heal HP")
			end
			local compOk, _, compErr = RunDirector:CompleteCampfire()
			assert(compOk and compErr == nil, string.format("CompleteCampfire failed: %s", tostring(compErr)))
		elseif node.PlaceType == "Boss" then
			sawBoss = true
			assert(#RunDirector:GetActiveMonsters() >= 1, "Boss node must spawn Boss entity")
			defeatActiveMonsters(hostEntity)
			local compOk, _, compErr = RunDirector:CompleteCurrentNode({ Victory = true })
			assert(compOk and compErr == nil, string.format("Boss CompleteCurrentNode failed: %s", tostring(compErr)))
		end
	end

	assert(sawCombat, "Act 1 traversal must clear at least one Combat/Elite node")
	assert(sawEvent, "Act 1 traversal must clear at least one Event node")
	assert(sawPuzzle, "Act 1 traversal must clear at least one Puzzle node")
	assert(sawCampfire and testedRuneWhispererCampfire, "Act 1 traversal must exercise Campfire & RuneWhisperer UpgradeRune")
	assert(sawBoss, "Act 1 traversal must clear Boss node")
	assert(runState.Phase == "Extraction", "Clearing Act 1 Boss must enter Extraction phase")

	-- 5. EXTRACTION "Descend" (1.75x + Higher-Act Exclusive Flags + Act 2 Map) -> ACT 2 DEFEAT (40%, losing risk mult)
	--    + Guest PendingPackUnlocks + SaveAndRelease + Return Teleport to Lobby.
	local dlcUnlockId = "DLC_TestPack_HollowRelic"
	RunDirector:RecordRunUnlock(dlcUnlockId, ContentIds.Packs.DLC_TestPack)

	local shardsAtBossClear = runState.PendingShards
	assert(shardsAtBossClear > 0, "Expected accumulated PendingShards > 0 after clearing Act 1")

	local hostVoteOk, hostVoteRes, hostVoteErr = RunDirector:SubmitExtractionDecision(host, "Descend")
	assert(hostVoteOk and hostVoteRes == nil and hostVoteErr == nil, "Host Descend vote should await Guest vote")

	local guestVoteOk, descendRes, guestVoteErr = RunDirector:SubmitExtractionDecision(guest, "Descend")
	assert(guestVoteOk and descendRes ~= nil and guestVoteErr == nil, string.format("Descend resolution failed: %s", tostring(guestVoteErr)))
	assert(descendRes.Choice == "Descend" and not descendRes.RunEnded, "Descend must continue run into Act 2")
	assert(runState.ActIndex == 2, "Descend must advance ActIndex to 2")
	assert(
		approxEqual(runState.RewardMultiplier, CombatConstants.Extraction.DescendMult),
		string.format("Descend must apply 1.75x RewardMultiplier, got %s", tostring(runState.RewardMultiplier))
	)
	local higherActFlags = RunDirector:GetHigherActExclusiveFlags()
	assert(higherActFlags["Act2Plus"] == true and higherActFlags["HigherActExclusive"] == true, "Descend must enable higher-Act exclusive unlock flags")
	assert(runState.CurrentMap ~= nil and (runState.CurrentMap :: RunTypes.ActMap).ActIndex == 2, "Descend must generate Act 2 map")
	assert(runState.Phase == "MapSelect", "Descend must return phase to MapSelect for Act 2")

	-- Enter first Act 2 node, add some Act 2 shards, then suffer Act 2 Defeat -> retain exact 40% (losing 1.75x multiplier).
	local act2Choices = RunDirector:GetAvailableNextNodeIds()
	assert(#act2Choices >= 1, "Act 2 map must expose Depth-1 outgoing choices")
	local act2EnterOk, _, act2EnterErr = RunDirector:SelectNode(act2Choices[1])
	assert(act2EnterOk and act2EnterErr == nil, string.format("Act 2 SelectNode failed: %s", tostring(act2EnterErr)))

	runState.PendingShards += 40
	local totalAccumulatedShards = runState.PendingShards
	local expectedAct2DefeatShards = math.floor(totalAccumulatedShards * CombatConstants.Extraction.Act2DefeatKeep + 0.5)

	local defeatOk, defeatSummary, defeatErr = RunDirector:HandleDefeat()
	assert(defeatOk and defeatSummary ~= nil and defeatErr == nil, string.format("HandleDefeat failed: %s", tostring(defeatErr)))
	assert(defeatSummary.Outcome == "Defeat", "Act 2 defeat must conclude run as Defeat")
	assert(
		defeatSummary.BankedShards == expectedAct2DefeatShards,
		string.format("Act 2 Defeat must retain 40%% (%d), got %d", expectedAct2DefeatShards, defeatSummary.BankedShards)
	)
	assert(#defeatSummary.ReleasedUserIds == 2, "Run end must SaveAndRelease both players")
	assert(DataService:GetProfile(host) == nil and DataService:GetProfile(guest) == nil, "Both profiles must be released before return teleport")
	assert(defeatSummary.TeleportedToLobby, "Run end must teleport party back to Lobby")

	local returnHistory = TeleportAdapter:GetMockHistory()
	assert(#returnHistory == 1 and returnHistory[1].Kind == "TeleportToLobby", "TeleportAdapter must record TeleportToLobby")
	assert(returnHistory[1].PlaceId == PlaceIds.LobbyPlaceId, "Return teleport must target PlaceIds.LobbyPlaceId")
	assert(#returnHistory[1].PlayerUserIds == 2, "Return teleport must include both Host and Guest")

	-- 6. RETURN TO LOBBY: Reload profiles and verify shards, Host instant unlock, Guest silent PendingPackUnlocks + reconciliation.
	local returnedHostProfile, hostReloadErr = DataService:LoadProfile(host)
	local returnedGuestProfile, guestReloadErr = DataService:LoadProfile(guest)
	assert(returnedHostProfile ~= nil and hostReloadErr == nil, "Host Lobby reload after run failed")
	assert(returnedGuestProfile ~= nil and guestReloadErr == nil, "Guest Lobby reload after run failed")

	assert(returnedHostProfile.AetherShards == expectedAct2DefeatShards, "Host must bank Act 2 Defeat 40% shards")
	assert(returnedGuestProfile.AetherShards == expectedAct2DefeatShards, "Guest must bank Act 2 Defeat 40% shards")
	assert(returnedHostProfile.UnlockedIds[dlcUnlockId] == true, "DLC-owning Host must immediately unlock DLC reward")
	assert(returnedGuestProfile.UnlockedIds[dlcUnlockId] == nil, "Base-only Guest must NOT immediately unlock unowned DLC reward")
	assert(
		returnedGuestProfile.PendingPackUnlocks[ContentIds.Packs.DLC_TestPack] ~= nil
			and returnedGuestProfile.PendingPackUnlocks[ContentIds.Packs.DLC_TestPack][dlcUnlockId] == true,
		"Base-only Guest must silently store DLC reward in PendingPackUnlocks"
	)

	-- Guest later purchases DLC_TestPack and reconciles pending unlocks cleanly on Lobby join.
	PackService:GrantMockPackOwnership(guest.UserId, ContentIds.Packs.DLC_TestPack)
	local reconciledIds = PackService:ReconcilePendingUnlocks(guest, returnedGuestProfile)
	assert(#reconciledIds == 1 and reconciledIds[1] == dlcUnlockId, "Guest ReconcilePendingUnlocks must unlock pending DLC reward")
	assert(returnedGuestProfile.UnlockedIds[dlcUnlockId] == true, "Reconciled DLC reward must appear in Guest UnlockedIds")
	assert(DataService:SaveAndRelease(host) and DataService:SaveAndRelease(guest), "Cleanup SaveAndRelease failed")
end

-- Test C: Verify SafeExtract (100% Act 1 Victory) and Descend -> Act 2 Boss SafeExtract (1.75x Victory).
local function testSafeExtractAndDescendVictoryMultipliers(): ()
	-- Case 1: Act 1 Boss Clear -> SafeExtract banks exact 100% of PendingShards & concludes Victory.
	resetAllSystems(true)
	setupHeadlessMode()

	local solo: ProfileTypes.PlayerRef = { UserId = 82001, Name = "SafeExtractor" }
	PackService:SetMockOwnedPacks(solo.UserId, { ContentIds.Packs.Base })
	assert(DataService:LoadProfile(solo) ~= nil, "Solo LoadProfile failed")

	local party = PartyService:CreateParty(solo)
	assert(party ~= nil, "Solo CreateParty failed")
	assert(PartyService:SetReady(party.PartyId, solo, true), "Solo SetReady failed")

	local launchOk, launchRes = TeleportHandoffController:LaunchParty(party.PartyId, 44444)
	assert(launchOk and launchRes.TeleportData ~= nil, "Solo LaunchParty failed")
	TeleportAdapter:ClearMockHistory()

	RunDirector:Init({ BindCombatRemote = false, LobbyPlaceId = PlaceIds.LobbyPlaceId })
	local joinOk = RunDirector:HandlePlayerJoin(solo, launchRes.TeleportData)
	assert(joinOk, "Solo RunDirector join failed")

	local runState = RunDirector:GetRunState() :: RunTypes.RunState
	runState.PendingShards = 200
	runState.Phase = "Extraction"

	local safeOk, safeRes, safeErr = RunDirector:SubmitExtractionDecision(solo, "SafeExtract")
	assert(safeOk and safeRes ~= nil and safeErr == nil, string.format("SafeExtract failed: %s", tostring(safeErr)))
	assert(safeRes.Choice == "SafeExtract" and safeRes.RunEnded, "SafeExtract must end run cleanly")
	assert(safeRes.EndSummary ~= nil and safeRes.EndSummary.Outcome == "Victory", "SafeExtract must conclude as Victory")
	assert(safeRes.BankedShards == 200, string.format("Act 1 SafeExtract must bank 100%% (200), got %d", safeRes.BankedShards))
	assert(DataService:GetProfile(solo) == nil, "Solo profile must be released after SafeExtract")

	local tpHistory1 = TeleportAdapter:GetMockHistory()
	assert(#tpHistory1 == 1 and tpHistory1[1].Kind == "TeleportToLobby", "SafeExtract must return player to Lobby")

	local reloadedSolo1 = DataService:LoadProfile(solo)
	assert(reloadedSolo1 ~= nil and reloadedSolo1.AetherShards == 200 and reloadedSolo1.Stats.RunsCleared == 1, "Lobby profile must persist 100% SafeExtract shards + RunsCleared")

	-- Case 2: Act 1 Boss -> Descend (1.75x) -> Act 2 Boss -> SafeExtract banks exact 1.75x (200 * 1.75 = 350).
	local party2 = PartyService:CreateParty(solo)
	assert(party2 ~= nil, "Solo party2 failed")
	assert(PartyService:SetReady(party2.PartyId, solo, true), "Solo party2 SetReady failed")
	local launch2Ok, launch2Res = TeleportHandoffController:LaunchParty(party2.PartyId, 55555)
	assert(launch2Ok and launch2Res.TeleportData ~= nil, "Solo party2 LaunchParty failed")
	TeleportAdapter:ClearMockHistory()

	RunDirector:Reset()
	RunDirector:Init({ BindCombatRemote = false, LobbyPlaceId = PlaceIds.LobbyPlaceId })
	assert(RunDirector:HandlePlayerJoin(solo, launch2Res.TeleportData), "Solo RunDirector join #2 failed")

	local runState2 = RunDirector:GetRunState() :: RunTypes.RunState
	runState2.PendingShards = 200
	runState2.Phase = "Extraction"

	local descOk, descRes = RunDirector:SubmitExtractionDecision(solo, "Descend")
	assert(descOk and descRes ~= nil and runState2.ActIndex == 2 and approxEqual(runState2.RewardMultiplier, 1.75), "Descend to Act 2 failed")

	runState2.Phase = "Extraction"
	local act2SafeOk, act2SafeRes = RunDirector:SubmitExtractionDecision(solo, "SafeExtract")
	assert(act2SafeOk and act2SafeRes ~= nil and act2SafeRes.EndSummary ~= nil, "Act 2 SafeExtract failed")
	assert(act2SafeRes.BankedShards == 350, string.format("Act 2 SafeExtract must bank 1.75x (350), got %d", act2SafeRes.BankedShards))

	local reloadedSolo2 = DataService:LoadProfile(solo)
	assert(reloadedSolo2 ~= nil and reloadedSolo2.AetherShards == 550 and reloadedSolo2.Stats.RunsCleared == 2, "Lobby profile must accumulate 200 + 350 = 550 shards")
	assert(DataService:SaveAndRelease(solo), "Final solo SaveAndRelease failed")
end

return function(): ()
	local ok, err = pcall(function()
		print("[BackendTestHarness] Running Test_01_CoreAndData...")
		Test_01()
		print("[BackendTestHarness] PASS Test_01_CoreAndData")

		print("[BackendTestHarness] Running Test_02_CombatWeapons...")
		Test_02()
		print("[BackendTestHarness] PASS Test_02_CombatWeapons")

		print("[BackendTestHarness] Running Test_03_Builds...")
		Test_03()
		print("[BackendTestHarness] PASS Test_03_Builds")

		print("[BackendTestHarness] Running Test_04_MapRNG...")
		Test_04()
		print("[BackendTestHarness] PASS Test_04_MapRNG")

		print("[BackendTestHarness] Running Test_05_LobbyHandoff...")
		Test_05()
		print("[BackendTestHarness] PASS Test_05_LobbyHandoff")

		print("[BackendTestHarness] Running TeleportHandoffController rollback assertions...")
		testTeleportHandoffRollback()
		print("[BackendTestHarness] PASS TeleportHandoffController rollback")

		print("[BackendTestHarness] Running Full Lobby -> Game -> Lobby Round-Trip Simulation...")
		testFullLobbyToGameToLobbyRoundTrip()
		print("[BackendTestHarness] PASS Full Lobby -> Game -> Lobby Round-Trip")

		print("[BackendTestHarness] Running SafeExtract (100%) & Descend (1.75x) Victory Multiplier Assertions...")
		testSafeExtractAndDescendVictoryMultipliers()
		print("[BackendTestHarness] PASS SafeExtract & Descend Multipliers")

		print("[BackendTestHarness] ALL TESTS PASSED!")
	end)

	resetAllSystems(true)

	if not ok then
		error(err, 0)
	end
end
