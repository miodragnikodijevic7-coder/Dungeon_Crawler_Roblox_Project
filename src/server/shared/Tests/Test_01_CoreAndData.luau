--!strict

-- Stage 1 verification suite (Hard Rule 6: returns function(): () using assert()).
-- Verifies:
--   1. EventBus priority ordering, Spirit overrides last, and Disconnect() cleanup.
--   2. StatCalculator (Base + Flat) * Mult, Override precedence, and timed modifier expiry.
--   3. EntityManager, ContentRegistry, PresentationBus, and Services integration.
--   4. DataService MockDataStore session locking -> SaveAndRelease -> reload.
--   5. RunHandoffService round-trip + member validation + TeleportAdapter mock enforcement.
--   6. PackService host-sharing, mix-and-match toggles, guest pending unlocks, and join reconciliation.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local DataService = require(script.Parent.Parent.DataService)
local EntityManager = require(script.Parent.Parent.EntityManager)
local EventBus = require(script.Parent.Parent.EventBus)
local PackService = require(script.Parent.Parent.PackService)
local PresentationBus = require(script.Parent.Parent.PresentationBus)
local RunHandoffService = require(script.Parent.Parent.RunHandoffService)
local Services = require(script.Parent.Parent.Services)
local StatCalculator = require(script.Parent.Parent.StatCalculator)
local TeleportAdapter = require(script.Parent.Parent.TeleportAdapter)

local function approxEqual(a: number, b: number, eps: number?): boolean
	return math.abs(a - b) <= (eps or 1e-6)
end

local function containsString(list: { string }, value: string): boolean
	for _, item in ipairs(list) do
		if item == value then
			return true
		end
	end
	return false
end

local function testEventBus(): ()
	local bus = EventBus.new()
	local entity = EntityManager:CreateEntity({
		Kind = "Player",
		Team = "Players",
		UserId = 90001,
	})

	local orderLog: { string } = {}

	-- Register Spirit override FIRST with very low numeric priority (1): must STILL run LAST.
	local spiritLow = bus.ModifyDamageOutgoing:Subscribe(function(packet: CombatTypes.DamagePacket)
		table.insert(orderLog, "Spirit_P1")
		packet.Amount = math.floor(packet.Amount) + 5
	end, 1, true)

	local spiritHigh = bus.ModifyDamageOutgoing:Subscribe(function(packet: CombatTypes.DamagePacket)
		table.insert(orderLog, "Spirit_P50")
		packet.Amount *= 2
	end, 50, true)

	local normalLate = bus.ModifyDamageOutgoing:Subscribe(function(packet: CombatTypes.DamagePacket)
		table.insert(orderLog, "Normal_P200")
		packet.Amount += 10
	end, 200, false)

	local normalEarlyA = bus.ModifyDamageOutgoing:Subscribe(function(packet: CombatTypes.DamagePacket)
		table.insert(orderLog, "Normal_P10_A")
		packet.Amount *= 1.5
	end, 10, false)

	local normalEarlyB = bus.ModifyDamageOutgoing:Subscribe(function(packet: CombatTypes.DamagePacket)
		table.insert(orderLog, "Normal_P10_B")
		packet.Amount += 4
	end, 10, false)

	local packet: CombatTypes.DamagePacket = {
		Source = entity,
		Target = entity,
		Amount = 20,
		DamageType = "Physical",
		PoiseDamage = 10,
		IsCritical = false,
		CanParry = true,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "M1",
		SourceId = ContentIds.Weapons.Sword,
		Presentation = { AnimKey = "Sword_M1_1" },
		Tags = {},
	}

	bus.ModifyDamageOutgoing:Run(packet)

	-- Expected order: Normal_P10_A (20*1.5=30) -> Normal_P10_B (+4=34) -> Normal_P200 (+10=44) -> Spirit_P1 (+5=49) -> Spirit_P50 (*2=98)
	assert(#orderLog == 5, "Expected 5 EventBus modify listeners to run")
	assert(orderLog[1] == "Normal_P10_A", "Priority 10 A should run first")
	assert(orderLog[2] == "Normal_P10_B", "Priority 10 B should tie-break second")
	assert(orderLog[3] == "Normal_P200", "Priority 200 normal should run third")
	assert(orderLog[4] == "Spirit_P1", "Spirit override P1 must run after all normal listeners")
	assert(orderLog[5] == "Spirit_P50", "Spirit override P50 must run last")
	assert(approxEqual(packet.Amount, 98), string.format("Expected mutated damage 98, got %s", tostring(packet.Amount)))

	-- Disconnect cleanup & idempotency
	assert(spiritHigh:IsConnected(), "Handle should report connected before Disconnect")
	spiritHigh:Disconnect()
	spiritHigh:Disconnect() -- idempotent
	assert(not spiritHigh:IsConnected(), "Handle should report disconnected after Disconnect")
	assert(bus.ModifyDamageOutgoing:Count() == 4, "Listener count should drop to 4 after disconnect")

	-- Safe mid-dispatch disconnect of a subsequent listener
	local midDispatchRanSecond = false
	local secondOnHandle: CombatTypes.DisconnectHandle? = nil
	local firstOnHandle = bus.OnParrySuccess:Subscribe(function(_ctx: CombatTypes.ParryContext)
		if secondOnHandle ~= nil then
			secondOnHandle:Disconnect()
		end
	end, 10)
	secondOnHandle = bus.OnParrySuccess:Subscribe(function(_ctx: CombatTypes.ParryContext)
		midDispatchRanSecond = true
	end, 20)

	local parryCtx: CombatTypes.ParryContext = {
		Defender = entity,
		Attacker = nil,
		IncomingPacket = nil,
		WindowSeconds = CombatConstants.Parry.WindowSeconds,
		PerfectWindowSeconds = CombatConstants.Parry.PerfectWindowSeconds,
		IsPerfect = true,
		ManaGain = CombatConstants.Mana.GainOnParry,
		ShieldGain = 0,
		CounterDamageMult = 1.0,
		ReflectPoiseDamage = CombatConstants.Parry.PoiseDamageOnParry,
		Succeeded = true,
		Cancelled = false,
		Presentation = { SfxKey = "Parry_Success" },
		Tags = {},
	}
	bus.OnParrySuccess:Emit(parryCtx)
	assert(not midDispatchRanSecond, "Disconnected subsequent listener must not run mid-dispatch")

	firstOnHandle:Disconnect()
	spiritLow:Disconnect()
	normalLate:Disconnect()
	normalEarlyA:Disconnect()
	normalEarlyB:Disconnect()
	assert(bus.ModifyDamageOutgoing:Count() == 0, "All ModifyDamageOutgoing listeners should be cleaned up")

	bus:ClearAll()
	EntityManager:RemoveEntity(entity.Id)
end

local function testStatCalculator(): ()
	local stats = StatCalculator.new({
		AttackPower = 100,
		MoveSpeed = 16,
	})

	-- (Base + Flat) * Mult: (100 + 25 - 5) * (1.5 * 0.5) = 120 * 0.75 = 90
	stats:AddModifier({ Id = "flat_1", Stat = "AttackPower", Layer = "Flat", Value = 25, Source = "RuneA" })
	stats:AddModifier({ Id = "flat_2", Stat = "AttackPower", Layer = "Flat", Value = -5, Source = "Debuff" })
	stats:AddModifier({ Id = "mult_1", Stat = "AttackPower", Layer = "Mult", Value = 1.5, Source = "RuneA" })
	stats:AddModifier({ Id = "mult_2", Stat = "AttackPower", Layer = "Mult", Value = 0.5, Source = "Debuff" })

	local computed = stats:Get("AttackPower", 100)
	assert(approxEqual(computed, 90), string.format("Expected AttackPower 90, got %s", tostring(computed)))

	-- Override layer takes precedence over (Base + Flat) * Mult, highest priority wins
	stats:AddModifier({
		Id = "ovr_low",
		Stat = "AttackPower",
		Layer = "Override",
		Value = 50,
		Priority = 10,
		ExpiresAt = 110,
	})
	stats:AddModifier({
		Id = "ovr_high",
		Stat = "AttackPower",
		Layer = "Override",
		Value = 999,
		Priority = 50,
		ExpiresAt = 105,
	})

	assert(approxEqual(stats:Get("AttackPower", 102), 999), "Highest-priority active override should win at t=102")
	assert(approxEqual(stats:Get("AttackPower", 106), 50), "Lower-priority override should win after high expires at t=106")
	assert(approxEqual(stats:Get("AttackPower", 110), 90), "Should revert to (Base + Flat) * Mult after all overrides expire at t=110")

	-- Source cleanup
	local removedCount = stats:RemoveBySource("RuneA")
	assert(removedCount == 2, "Expected 2 modifiers removed for source RuneA")
	-- Remaining: (100 - 5) * 0.5 = 47.5
	assert(approxEqual(stats:Get("AttackPower", 120), 47.5), "Expected AttackPower 47.5 after removing RuneA")
end

local function testCoreEntitiesRegistryAndPresentation(): ()
	EntityManager:ClearAll()
	ContentRegistry:Reset()
	PresentationBus:Reset()
	Services:Reset()

	PresentationBus:SetRemoteBroadcastEnabled(false)
	PresentationBus:SetCaptureEnabled(true)

	local observedEvent = ""
	local sub = PresentationBus:Subscribe(function(eventType: string, payload: { [string]: any })
		observedEvent = eventType .. ":" .. tostring(payload.AnimKey)
	end)

	PresentationBus:Emit("WeaponSwing", {
		AnimKey = "Sword_M1_1",
		VfxKey = "Slash_Arc_Base",
		SfxKey = "Swing_Light",
	})

	assert(observedEvent == "WeaponSwing:Sword_M1_1", "PresentationBus subscriber must receive event and AnimKey")
	local captured = PresentationBus:GetCaptured()
	assert(#captured == 1 and captured[1].EventType == "WeaponSwing", "PresentationBus should capture emitted event")
	sub:Disconnect()

	-- EntityManager player + monster checks (including negative Studio UserId & RuneTiers/ScrollTiers & SyncDerivedStats)
	local playerRef: ProfileTypes.PlayerRef = { UserId = -1, Name = "StudioPlayer1" }
	local playerEntity = EntityManager:CreatePlayerEntity(playerRef, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	})
	local monsterEntity = EntityManager:CreateMonsterEntity("ForestSlime", {
		MaxHP = 60,
		MaxPoise = 30,
	})

	assert(EntityManager:GetEntityByUserId(-1) == playerEntity, "GetEntityByUserId must support negative Studio UserId")
	assert(typeof(playerEntity.Equipped.RuneTiers) == "table", "Entity.Equipped.RuneTiers must be initialized")
	assert(typeof(playerEntity.Equipped.ScrollTiers) == "table", "Entity.Equipped.ScrollTiers must be initialized")
	assert(#EntityManager:GetEntitiesByTeam("Players") == 1, "Expected 1 player-team entity")
	assert(#EntityManager:GetEntitiesByTeam("Enemies") == 1, "Expected 1 enemy-team entity")
	assert(monsterEntity.HP == 60 and monsterEntity.Bus ~= playerEntity.Bus, "Each entity must own an isolated EventBus")

	-- Verify SyncDerivedStats keeps MaxHP/MaxMana/MaxPoise/CDR synced with Stats
	playerEntity.Stats:AddModifier({
		Id = "hp_bonus",
		Stat = "MaxHP",
		Layer = "Flat",
		Value = 50,
	})
	EntityManager:SyncDerivedStats(playerEntity)
	assert(playerEntity.MaxHP == CombatConstants.Defaults.MaxHP + 50, "SyncDerivedStats must update Entity.MaxHP from Stats")
	playerEntity.HP = playerEntity.MaxHP
	playerEntity.Stats:RemoveModifier("hp_bonus")
	EntityManager:SyncDerivedStats(playerEntity)
	assert(playerEntity.MaxHP == CombatConstants.Defaults.MaxHP and playerEntity.HP == playerEntity.MaxHP, "SyncDerivedStats must clamp HP when MaxHP drops")

	-- Services locator check
	Services.EntityManager = EntityManager
	Services.DataService = DataService
	Services.RunHandoffService = RunHandoffService
	Services.TeleportAdapter = TeleportAdapter
	Services.PackService = PackService
	Services.ContentRegistry = ContentRegistry
	Services.PresentationBus = PresentationBus
	Services:SetRunBus(EventBus.new())
	assert(Services:GetRunBus() ~= nil, "Services:GetRunBus should return registered RunBus")

	EntityManager:ClearAll()
	PresentationBus:Reset()
	Services:Reset()
end

local function testDataServiceLockReleaseReload(): ()
	DataService:SetMockMode(true)
	DataService:ResetForTests(true)
	DataService:SetRetryConfig(2, 0)

	local fakeNow = 1700000000
	DataService:SetClockOverride(function(): number
		return fakeNow
	end)

	local serverB = DataService.CreateIsolatedSession("GameServer_2")
	serverB:SetRetryConfig(2, 0)
	serverB:SetClockOverride(function(): number
		return fakeNow
	end)

	local player: ProfileTypes.PlayerRef = { UserId = 100101, Name = "HostPlayer" }

	-- 1. Primary server loads and locks profile + verifies all default starter unlocks
	local profileA, errA = DataService:LoadProfile(player)
	assert(profileA ~= nil and errA == nil, string.format("Primary LoadProfile failed: %s", tostring(errA)))
	assert(profileA.SessionLock ~= nil, "Loaded profile must hold an active SessionLock")
	assert(profileA.AetherShards == 0, "Fresh profile should start at 0 AetherShards")
	assert(profileA.UnlockedIds[ContentIds.Weapons.Sword] == true, "Sword must be unlocked by default")
	assert(profileA.UnlockedIds[ContentIds.Weapons.Staff] == true, "Staff must be unlocked by default")
	assert(profileA.UnlockedIds[ContentIds.Weapons.Knife] == true, "Knife must be unlocked by default")
	assert(profileA.UnlockedIds[ContentIds.Classes.AetherSpellcaster] == true, "AetherSpellcaster must be unlocked by default")
	assert(profileA.UnlockedIds[ContentIds.Classes.RuneWhisperer] == true, "RuneWhisperer must be unlocked by default")
	assert(profileA.UnlockedIds[ContentIds.Races.Vessel] == true, "Vessel must be unlocked by default")
	assert(profileA.UnlockedIds[ContentIds.Acts.Act1_Forest] == true, "Act1_Forest must be unlocked by default")

	-- 1b. RefreshSessionLocks advances SessionLock.UpdatedAt to prevent stale timeout on long runs
	fakeNow += 300
	local refreshedCount = DataService:RefreshSessionLocks()
	assert(refreshedCount == 1, "RefreshSessionLocks should refresh 1 active profile")
	local refreshedLock = profileA.SessionLock
	assert(refreshedLock ~= nil and refreshedLock.UpdatedAt == fakeNow, "RefreshSessionLocks must update SessionLock.UpdatedAt")

	-- 1c. Negative Studio local-server test UserId works cleanly (positive-only DataStore userIds metadata filter)
	local studioPlayer: ProfileTypes.PlayerRef = { UserId = -1, Name = "Player1" }
	local studioProfile, studioErr = DataService:LoadProfile(studioPlayer)
	assert(studioProfile ~= nil and studioErr == nil, string.format("Negative Studio UserId LoadProfile failed: %s", tostring(studioErr)))
	local studioReleasedOk, studioReleaseErr = DataService:SaveAndRelease(studioPlayer)
	assert(studioReleasedOk and studioReleaseErr == nil, string.format("Negative Studio UserId SaveAndRelease failed: %s", tostring(studioReleaseErr)))

	-- 2. Competing server must be blocked by active SessionLock
	local profileBBlocked, errBBlocked = serverB:LoadProfile(player)
	assert(profileBBlocked == nil and errBBlocked == "SessionLocked", "Second server must fail with SessionLocked while lock is active")

	-- 3. Primary mutates and releases lock
	local mutated = DataService:MutateProfile(player, function(p: ProfileTypes.PlayerProfile)
		p.AetherShards += 325
		p.Stats.TotalKills += 14
		p.SavedLoadout.StarterWeaponId = ContentIds.Weapons.Staff
	end)
	assert(mutated, "MutateProfile should succeed while profile is loaded")

	local releasedOk, releaseErr = DataService:SaveAndRelease(player)
	assert(releasedOk and releaseErr == nil, string.format("SaveAndRelease failed: %s", tostring(releaseErr)))
	assert(DataService:GetProfile(player) == nil, "Local profile cache must be cleared after SaveAndRelease")

	-- 4. Second server can now load persisted mutations with a fresh SessionLock
	local profileB, errB = serverB:LoadProfile(player)
	assert(profileB ~= nil and errB == nil, string.format("Reload on Server B failed: %s", tostring(errB)))
	assert(profileB.AetherShards == 325, "Reloaded profile must preserve AetherShards=325")
	assert(profileB.Stats.TotalKills == 14, "Reloaded profile must preserve TotalKills=14")
	assert(profileB.SavedLoadout.StarterWeaponId == ContentIds.Weapons.Staff, "Reloaded profile must preserve SavedLoadout")
	assert(profileB.SessionLock ~= nil, "Reloaded profile must hold a new SessionLock")

	local releasedBOk = serverB:SaveAndRelease(player)
	assert(releasedBOk, "Server B SaveAndRelease should succeed")
end

local function testRunHandoffAndTeleportAdapter(): ()
	DataService:SetMockMode(true)
	DataService:ResetForTests(true)
	DataService:SetRetryConfig(2, 0)
	RunHandoffService:SetRetryConfig(2, 0)
	TeleportAdapter:SetMockMode(true)
	TeleportAdapter:ClearMockHistory()

	local host: ProfileTypes.PlayerRef = { UserId = 2001, Name = "Host" }
	local guest: ProfileTypes.PlayerRef = { UserId = 2002, Name = "Guest" }
	local intruder: ProfileTypes.PlayerRef = { UserId = 9999, Name = "Intruder" }

	local ticketId = RunHandoffService:GenerateTicketId()
	assert(ticketId ~= "", "GenerateTicketId must return non-empty UUID string")

	local manifest: RunTypes.RunManifest = {
		TicketId = ticketId,
		Seed = 133742,
		HostUserId = host.UserId,
		CreatedAt = 1700000000,
		LobbyConfig = {
			ActId = ContentIds.Acts.Act1_Forest,
			EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
			MixMonsters = true,
			MixWeapons = false,
			MixEncounters = false,
			MaxPlayers = 4,
		},
		MemberUserIds = { host.UserId, guest.UserId },
		MemberLoadouts = {
			[tostring(host.UserId)] = {
				ClassId = ContentIds.Classes.AetherSpellcaster,
				RaceId = ContentIds.Races.Vessel,
				StarterWeaponId = ContentIds.Weapons.Staff,
			},
			[tostring(guest.UserId)] = {
				ClassId = ContentIds.Classes.RuneWhisperer,
				RaceId = ContentIds.Races.Cragborn,
				StarterWeaponId = ContentIds.Weapons.Knife,
			},
		},
	}

	-- WriteManifest returns (true, nil) on success, is idempotent on identical retry, and rejects colliding different manifests
	local wroteOk, writeErr = RunHandoffService:WriteManifest(manifest)
	assert(wroteOk and writeErr == nil, string.format("WriteManifest must return (true, nil) on fresh TicketId, got err=%s", tostring(writeErr)))

	local idempotentOk, idempotentErr = RunHandoffService:WriteManifest(manifest)
	assert(idempotentOk and idempotentErr == nil, "WriteManifest must succeed idempotently when retrying the exact same manifest")

	local collidingManifest: RunTypes.RunManifest = {
		TicketId = ticketId,
		Seed = 999999,
		HostUserId = guest.UserId,
		CreatedAt = 1700000999,
		LobbyConfig = manifest.LobbyConfig,
		MemberUserIds = { guest.UserId },
		MemberLoadouts = {
			[tostring(guest.UserId)] = manifest.MemberLoadouts[tostring(guest.UserId)],
		},
	}
	local dupOk, dupErr = RunHandoffService:WriteManifest(collidingManifest)
	assert(not dupOk and dupErr == "DuplicateTicketId", "WriteManifest must reject colliding different manifest on same TicketId")

	-- Negative Studio local-server test UserIds (-1, -2) must succeed in RunHandoffService + TeleportAdapter mock mode
	local studioHost: ProfileTypes.PlayerRef = { UserId = -1, Name = "StudioHost" }
	local studioGuest: ProfileTypes.PlayerRef = { UserId = -2, Name = "StudioGuest" }
	local studioTicket = RunHandoffService:GenerateTicketId()
	local studioManifest: RunTypes.RunManifest = {
		TicketId = studioTicket,
		Seed = 42,
		HostUserId = studioHost.UserId,
		CreatedAt = 1700000100,
		LobbyConfig = manifest.LobbyConfig,
		MemberUserIds = { studioHost.UserId, studioGuest.UserId },
		MemberLoadouts = {
			[tostring(studioHost.UserId)] = manifest.MemberLoadouts[tostring(host.UserId)],
			[tostring(studioGuest.UserId)] = manifest.MemberLoadouts[tostring(guest.UserId)],
		},
	}
	local studioWriteOk, studioWriteErr = RunHandoffService:WriteManifest(studioManifest)
	assert(studioWriteOk and studioWriteErr == nil, string.format("Negative Studio UserId WriteManifest failed: %s", tostring(studioWriteErr)))
	local studioRead, studioReadErr = RunHandoffService:ReadManifest(studioTicket)
	assert(studioRead ~= nil and studioReadErr == nil and studioRead.HostUserId == -1, "Negative Studio UserId ReadManifest failed")
	local studioMemberOk = RunHandoffService:ValidateMember(studioRead, studioGuest)
	assert(studioMemberOk, "Negative Studio UserId ValidateMember failed")
	local studioTpOk, studioTpErr = TeleportAdapter:TeleportPartyToGame(555, { studioHost, studioGuest }, RunHandoffService:BuildTeleportData(studioRead))
	assert(studioTpOk and studioTpErr == nil, string.format("Negative Studio UserId TeleportPartyToGame failed: %s", tostring(studioTpErr)))
	TeleportAdapter:ClearMockHistory()

	-- ReadManifest round-trip
	local readBack, readErr = RunHandoffService:ReadManifest(ticketId)
	assert(readBack ~= nil and readErr == nil, string.format("ReadManifest failed: %s", tostring(readErr)))
	assert(readBack.Seed == 133742, "Manifest Seed mismatch")
	assert(readBack.HostUserId == host.UserId, "Manifest HostUserId mismatch")

	-- Member validation
	local hostValid, hostLoadout = RunHandoffService:ValidateMember(readBack, host)
	assert(hostValid and hostLoadout ~= nil and hostLoadout.StarterWeaponId == ContentIds.Weapons.Staff, "Host validation failed")

	local guestValid, guestLoadout = RunHandoffService:ValidateMember(readBack, guest)
	assert(guestValid and guestLoadout ~= nil and guestLoadout.ClassId == ContentIds.Classes.RuneWhisperer, "Guest validation failed")

	local intruderValid, intruderLoadout, intruderErr = RunHandoffService:ValidateMember(readBack, intruder)
	assert(not intruderValid and intruderLoadout == nil and intruderErr == "UserNotInManifest", "Intruder must fail member validation")

	-- Hard Rule 5: TeleportData carries ONLY TicketId
	local teleportData = RunHandoffService:BuildTeleportData(readBack)
	assert(teleportData.TicketId == ticketId, "BuildTeleportData must carry manifest.TicketId")

	local keyCount = 0
	for key in pairs((teleportData :: unknown) :: { [string]: unknown }) do
		keyCount += 1
		assert(key == "TicketId", "TeleportData must not contain any key other than TicketId")
	end
	assert(keyCount == 1, "TeleportData must contain exactly 1 key (TicketId)")

	-- TeleportAdapter rejects polluted TeleportData
	local badPayload = ({ TicketId = ticketId, ExtraSecret = "forbidden" } :: unknown) :: RunTypes.TeleportDataPayload
	local badOk, badErr = TeleportAdapter:TeleportPartyToGame(555, { host, guest }, badPayload)
	assert(not badOk and badErr ~= nil, "TeleportAdapter must reject TeleportData with extra keys")

	-- Full DataStore-safe handoff order: SaveAndRelease before TeleportPartyToGame
	local loadedHost = DataService:LoadProfile(host)
	assert(loadedHost ~= nil, "Host profile load failed")
	local loadedGuest = DataService:LoadProfile(guest)
	assert(loadedGuest ~= nil, "Guest profile load failed")
	local releasedHost = DataService:SaveAndRelease(host)
	assert(releasedHost, "Host SaveAndRelease failed")
	local releasedGuest = DataService:SaveAndRelease(guest)
	assert(releasedGuest, "Guest SaveAndRelease failed")

	local tpOk, tpErr = TeleportAdapter:TeleportPartyToGame(555, { host, guest }, teleportData)
	assert(tpOk and tpErr == nil, string.format("Mock TeleportPartyToGame failed: %s", tostring(tpErr)))

	local history = TeleportAdapter:GetMockHistory()
	assert(#history == 2, "Expected ReserveServer + TeleportToGame entries in mock history")
	assert(history[1].Kind == "ReserveServer", "First mock call must be ReserveServer")
	assert(history[2].Kind == "TeleportToGame", "Second mock call must be TeleportToGame")
	local tpRecord = history[2]
	local recordedTeleportData = tpRecord.TeleportData
	assert(recordedTeleportData ~= nil and recordedTeleportData.TicketId == ticketId, "Teleport record must carry TicketId")
	assert(#tpRecord.PlayerUserIds == 2, "Teleport record must include both party members")
end

local function testPackServiceHostSharingAndPendingReconciliation(): ()
	DataService:SetMockMode(true)
	DataService:ResetForTests(true)
	DataService:SetRetryConfig(2, 0)
	ContentRegistry:Reset()
	PackService:ResetForTests()

	local baseHitbox: CombatTypes.HitboxSpec = {
		Shape = "Box",
		Size = Vector3.new(4, 4, 5),
	}
	local defaultUnlock: ContentTypes.UnlockMetadata = { Method = "Default" }
	local dlcUnlock: ContentTypes.UnlockMetadata = {
		Method = "PackOwned",
		RequiredPackId = ContentIds.Packs.DLC_TestPack,
	}

	-- Register synthetic Base + DLC_TestPack content (testing single-def and array-of-defs payloads)
	ContentRegistry:RegisterModulePayload("Acts", {
		Id = ContentIds.Acts.Act1_Forest,
		PackId = ContentIds.Packs.Base,
		Name = "Act 1: Forest",
		Description = "Base act",
		Unlock = defaultUnlock,
		ActOrder = 1,
		MonsterPoolIds = { "Base_Goblin" },
		ElitePoolIds = {},
		BossMonsterId = "Base_Goblin",
		EventPoolIds = { "Base_Shrine" },
		PuzzlePoolIds = { "Base_Runestones" },
		BaseShardReward = 50,
	}, "TestActs")

	-- Array-of-defs payload for Monsters (also tests default PackId -> "Base" when omitted)
	ContentRegistry:RegisterModulePayload("Monsters", {
		{
			Id = "Base_Goblin",
			PackId = "", -- should default to "Base"
			Name = "Forest Goblin",
			Description = "Base monster",
			Unlock = defaultUnlock,
			Tags = { "Forest", "Melee" },
			Tier = "Normal",
			MaxHP = 50,
			MaxPoise = 25,
			MoveSpeed = 14,
			ShardReward = 10,
			Attacks = {},
		},
		{
			Id = "DLC_VoidStalker",
			PackId = ContentIds.Packs.DLC_TestPack,
			Name = "Void Stalker",
			Description = "DLC monster",
			Unlock = dlcUnlock,
			Tags = { "Void", "Ambush" },
			Tier = "Normal",
			MaxHP = 80,
			MaxPoise = 40,
			MoveSpeed = 18,
			ShardReward = 20,
			Attacks = {},
		},
	}, "TestMonsters")

	-- Weapons (Base + DLC)
	ContentRegistry:RegisterModulePayload("Weapons", {
		{
			Id = ContentIds.Weapons.Sword,
			PackId = ContentIds.Packs.Base,
			Name = "Iron Sword",
			Description = "Starter sword",
			Unlock = defaultUnlock,
			ClassPool = { ContentIds.Classes.AetherSpellcaster, ContentIds.Classes.RuneWhisperer },
			BaseDamage = 15,
			ComboSteps = {},
			M2ManaCost = 20,
			M2Cooldown = 3,
			M2Hitbox = baseHitbox,
			M2Presentation = { AnimKey = "Sword_M2" },
			CriticalDamageMult = 2.0,
			CriticalCooldown = 6,
			CriticalHitbox = baseHitbox,
			CriticalPresentation = { AnimKey = "Sword_Crit" },
		},
		{
			Id = "DLC_EclipseBlade",
			PackId = ContentIds.Packs.DLC_TestPack,
			Name = "Eclipse Blade",
			Description = "DLC weapon",
			Unlock = dlcUnlock,
			Rarity = "Epic",
			Element = "Spirit",
			ClassPool = { ContentIds.Classes.RuneWhisperer },
			Tags = { "Blade", "DLC" },
			BaseDamage = 22,
			ComboSteps = {},
			M2ManaCost = 25,
			M2Cooldown = 4,
			M2Hitbox = baseHitbox,
			M2Presentation = { AnimKey = "Eclipse_M2" },
			CriticalDamageMult = 2.2,
			CriticalCooldown = 6,
			CriticalHitbox = baseHitbox,
			CriticalPresentation = { AnimKey = "Eclipse_Crit" },
		},
	}, "TestWeapons")

	-- Events & Puzzles & Runes
	ContentRegistry:RegisterModulePayload("Events", {
		{
			Id = "Base_Shrine",
			PackId = ContentIds.Packs.Base,
			Name = "Forest Shrine",
			Description = "Base event",
			Unlock = defaultUnlock,
			Rarity = "Common",
			Choices = {},
		},
		{
			Id = "DLC_RiftAltar",
			PackId = ContentIds.Packs.DLC_TestPack,
			Name = "Rift Altar",
			Description = "DLC event",
			Unlock = dlcUnlock,
			Rarity = "Rare",
			Choices = {},
		},
	}, "TestEvents")

	ContentRegistry:RegisterModulePayload("Puzzles", {
		{
			Id = "Base_Runestones",
			PackId = ContentIds.Packs.Base,
			Name = "Forest Runestones",
			Description = "Base puzzle",
			Unlock = defaultUnlock,
			Rarity = "Common",
			PuzzleKind = "Sequence",
			SuccessShardReward = 25,
		},
		{
			Id = "DLC_MirrorVault",
			PackId = ContentIds.Packs.DLC_TestPack,
			Name = "Mirror Vault",
			Description = "DLC puzzle",
			Unlock = dlcUnlock,
			Rarity = "Rare",
			PuzzleKind = "Reflection",
			SuccessShardReward = 45,
		},
	}, "TestPuzzles")

	ContentRegistry:RegisterModulePayload("Runes", {
		{
			Id = ContentIds.Runes.Fire_CinderFinale,
			PackId = ContentIds.Packs.Base,
			Name = "Cinder Finale",
			Description = "Base fire rune",
			Unlock = defaultUnlock,
			Element = "Fire",
			Rarity = "Rare",
			Tags = { "Finisher" },
		},
		{
			Id = ContentIds.Runes.Spirit_FracturedCadence,
			PackId = ContentIds.Packs.DLC_TestPack,
			Name = "Fractured Cadence",
			Description = "DLC spirit rune",
			Unlock = dlcUnlock,
			Element = "Spirit",
			Rarity = "Legendary",
			IsSpiritOverride = true,
			Tags = { "SpiritOverride" },
		},
	}, "TestRunes")

	-- Verify ContentRegistry secondary indexes and malformed payload rejection
	assert(ContentRegistry:GetPackId("Base_Goblin") == ContentIds.Packs.Base, "Omitted PackId must default to Base")
	assert(#ContentRegistry:GetByElement("Spirit") == 2, "Expected 2 Spirit-indexed items")
	assert(#ContentRegistry:GetByClassPool(ContentIds.Classes.RuneWhisperer) == 2, "Expected 2 RuneWhisperer weapons")
	assert(#ContentRegistry:GetByRarity("Legendary") == 1, "Expected 1 Legendary item")
	assert(#ContentRegistry:GetByTag("Void") == 1, "Expected 1 Void-tagged item")

	local badRegOk = pcall(function()
		ContentRegistry:RegisterModulePayload("Weapons", { Name = "MissingIdWeapon" }, "BadModule")
	end)
	assert(not badRegOk, "ContentRegistry must reject non-empty dictionaries missing a valid string Id")

	-- Add a Shards-locked weapon to verify BuildRunContentPool(..., unlockedIds) filtering
	local shardHalberd: ContentTypes.WeaponDef = {
		Id = "Base_ShardHalberd",
		PackId = ContentIds.Packs.Base,
		Name = "Shard Halberd",
		Description = "Unlocked via Aether Shards in MetaShop",
		Unlock = { Method = "Shards", ShardCost = 100 },
		BaseDamage = 20,
		ComboSteps = {},
		M2ManaCost = 20,
		M2Cooldown = 3,
		M2Hitbox = baseHitbox,
		M2Presentation = { AnimKey = "Halberd_M2" },
		CriticalDamageMult = 2.0,
		CriticalHitbox = baseHitbox,
		CriticalPresentation = { AnimKey = "Halberd_Crit" },
	}
	ContentRegistry:Register("Weapons", shardHalberd)

	-- Verify PackService NEVER caches failed MarketplaceService lookups
	PackService:RegisterPack({
		Id = "DLC_TransientTest",
		Name = "Transient API Test Pack",
		Description = "Tests transient MarketplaceService error non-caching",
		IsBase = false,
		GamePassId = 987654,
		Unlock = { Method = "PackOwned", RequiredPackId = "DLC_TransientTest" },
	})
	local apiCalls = 0
	PackService:SetGamePassCheckerForTests(function(_userId: number, _gamePassId: number): boolean
		apiCalls += 1
		if apiCalls == 1 then
			error("HTTP 503 Service Unavailable")
		end
		return true
	end)
	local payingUser: ProfileTypes.PlayerRef = { UserId = 7777, Name = "PayingOwner" }
	assert(not PackService:PlayerOwnsPack(payingUser, "DLC_TransientTest"), "Transient MarketplaceService failure must return false")
	assert(apiCalls == 1, "Expected 1 API call after transient failure")
	assert(PackService:PlayerOwnsPack(payingUser, "DLC_TransientTest"), "Retry after transient failure must NOT be poisoned by cache")
	assert(apiCalls == 2, "Expected 2nd API call because failed lookup was not cached")
	assert(PackService:PlayerOwnsPack(payingUser, "DLC_TransientTest"), "Successful lookup should return true from cache")
	assert(apiCalls == 2, "Successful lookup must be cached so no 3rd API call is made")
	PackService:SetGamePassCheckerForTests(nil)

	local host: ProfileTypes.PlayerRef = { UserId = 3001, Name = "DLCHost" }
	local guest: ProfileTypes.PlayerRef = { UserId = 3002, Name = "BaseGuest" }

	PackService:SetMockOwnedPacks(host.UserId, { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack })
	PackService:SetMockOwnedPacks(guest.UserId, { ContentIds.Packs.Base })

	-- Unowned pack must be stripped when non-owner tries to host it
	local guestValidated = PackService:ValidateHostPacks(guest, { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack })
	assert(#guestValidated == 1 and guestValidated[1] == ContentIds.Packs.Base, "Guest must not validate unowned DLC pack")

	-- Host shares DLC_TestPack with selective mix-and-match toggles
	local partialConfig: RunTypes.LobbyConfig = {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
		MixMonsters = true,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = 4,
	}
	local partialMixPool = PackService:BuildRunContentPool(host, partialConfig)

	assert(containsString(partialMixPool.AllowedMonsterIds, "Base_Goblin"), "Pool must contain Base monster")
	assert(containsString(partialMixPool.AllowedMonsterIds, "DLC_VoidStalker"), "MixMonsters=true must include DLC monster")
	assert(containsString(partialMixPool.AllowedWeaponIds, ContentIds.Weapons.Sword), "Pool must contain Base weapon")
	assert(not containsString(partialMixPool.AllowedWeaponIds, "DLC_EclipseBlade"), "MixWeapons=false must exclude DLC weapon")
	assert(containsString(partialMixPool.AllowedEventIds, "Base_Shrine"), "Pool must contain Base event")
	assert(not containsString(partialMixPool.AllowedEventIds, "DLC_RiftAltar"), "MixEncounters=false must exclude DLC event")
	assert(not containsString(partialMixPool.AllowedPuzzleIds, "DLC_MirrorVault"), "MixEncounters=false must exclude DLC puzzle")
	assert(containsString(partialMixPool.AllowedRuneIds, ContentIds.Runes.Spirit_FracturedCadence), "Host-shared DLC runes must be active")

	-- Full mix toggles ON
	local fullConfig: RunTypes.LobbyConfig = {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
		MixMonsters = true,
		MixWeapons = true,
		MixEncounters = true,
		MaxPlayers = 4,
	}
	local fullMixPool = PackService:BuildRunContentPool(host, fullConfig)
	assert(containsString(fullMixPool.AllowedWeaponIds, "DLC_EclipseBlade"), "MixWeapons=true must include DLC weapon")
	assert(containsString(fullMixPool.AllowedWeaponIds, "Base_ShardHalberd"), "Without unlockedIds filter, Shard weapon is included")
	assert(containsString(fullMixPool.AllowedEventIds, "DLC_RiftAltar"), "MixEncounters=true must include DLC event")
	assert(containsString(fullMixPool.AllowedPuzzleIds, "DLC_MirrorVault"), "MixEncounters=true must include DLC puzzle")

	-- unlockedIds filtering: exclude Shards/Achievement content unless unlocked, while keeping Default and PackOwned content
	local filteredLockedPool = PackService:BuildRunContentPool(host, fullConfig, {
		[ContentIds.Weapons.Sword] = true,
	})
	assert(containsString(filteredLockedPool.AllowedWeaponIds, ContentIds.Weapons.Sword), "Default content must remain allowed")
	assert(containsString(filteredLockedPool.AllowedWeaponIds, "DLC_EclipseBlade"), "PackOwned DLC content must remain allowed when host owns pack")
	assert(not containsString(filteredLockedPool.AllowedWeaponIds, "Base_ShardHalberd"), "Locked Shards content must be excluded when missing from unlockedIds")

	local filteredUnlockedPool = PackService:BuildRunContentPool(host, fullConfig, {
		[ContentIds.Weapons.Sword] = true,
		["Base_ShardHalberd"] = true,
	})
	assert(containsString(filteredUnlockedPool.AllowedWeaponIds, "Base_ShardHalberd"), "Unlocked Shards content must be included when present in unlockedIds")

	-- Guest earns DLC unlock during Host's run -> goes into PendingPackUnlocks[PackId]
	local guestProfile = DataService:LoadProfile(guest)
	assert(guestProfile ~= nil, "Guest LoadProfile failed")

	local dlcGrantStatus = PackService:GrantUnlock(guest, "DLC_EclipseBlade")
	assert(dlcGrantStatus == "Pending", "Guest earning DLC unlock must be stored as Pending")
	assert(guestProfile.UnlockedIds["DLC_EclipseBlade"] == nil, "Guest must not immediately unlock unowned DLC item")
	assert(
		guestProfile.PendingPackUnlocks[ContentIds.Packs.DLC_TestPack] ~= nil
			and guestProfile.PendingPackUnlocks[ContentIds.Packs.DLC_TestPack]["DLC_EclipseBlade"] == true,
		"DLC unlock must be recorded in PendingPackUnlocks[DLC_TestPack]"
	)

	-- Base unlock grants immediately to guest
	local baseGrantStatus = PackService:GrantUnlock(guest, ContentIds.Runes.Fire_CinderFinale)
	assert(baseGrantStatus == "Unlocked", "Base content unlock must apply immediately")
	assert(guestProfile.UnlockedIds[ContentIds.Runes.Fire_CinderFinale] == true, "Base unlock must exist in UnlockedIds")

	-- Persist guest profile, release, purchase pack, rejoin, and auto-reconcile
	local guestSaved1 = DataService:SaveAndRelease(guest)
	assert(guestSaved1, "Guest SaveAndRelease failed")

	PackService:GrantMockPackOwnership(guest.UserId, ContentIds.Packs.DLC_TestPack)

	local rejoinedProfile = DataService:LoadProfile(guest)
	assert(rejoinedProfile ~= nil, "Guest rejoin LoadProfile failed")

	local reconciled = PackService:ReconcilePendingUnlocks(guest)
	assert(#reconciled == 1 and reconciled[1] == "DLC_EclipseBlade", "ReconcilePendingUnlocks must unlock DLC_EclipseBlade on join")
	assert(rejoinedProfile.UnlockedIds["DLC_EclipseBlade"] == true, "DLC_EclipseBlade must now be in UnlockedIds")
	assert(rejoinedProfile.PendingPackUnlocks[ContentIds.Packs.DLC_TestPack] == nil, "PendingPackUnlocks[DLC_TestPack] must be cleared after reconciliation")

	local guestSaved2 = DataService:SaveAndRelease(guest)
	assert(guestSaved2, "Final Guest SaveAndRelease failed")
end

return function(): ()
	local ok, err = pcall(function()
		testEventBus()
		testStatCalculator()
		testCoreEntitiesRegistryAndPresentation()
		testDataServiceLockReleaseReload()
		testRunHandoffAndTeleportAdapter()
		testPackServiceHostSharingAndPendingReconciliation()
	end)

	-- Always clean up test state even if an assertion failed.
	EntityManager:ClearAll()
	ContentRegistry:Reset()
	PresentationBus:Reset()
	Services:Reset()
	PackService:ResetForTests()
	TeleportAdapter:ClearMockHistory()
	DataService:ResetForTests(true)

	if not ok then
		error(err, 0)
	end
end
