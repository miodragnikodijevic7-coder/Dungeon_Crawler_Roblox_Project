--!strict

-- Stage 2 Track B verification suite (Hard Rule 6: returns function(): () using assert()).
-- Verifies:
--   1. All 5 PoC Runes (Earth_BastionParry, Water_TidalFlow, Fire_CinderFinale,
--      Air_GaleBlink, Spirit_FracturedCadence) + UpgradeRune hook disconnect & tier scaling.
--   2. Cragborn Race passive (30% MaxHP -> regenerating between-room Shield + MoveSpeed tradeoff) & Vessel swap cleanup.
--   3. ScrollService seeded Roll, Learn (MaxScrollSlots = 2, replace), Burn (UpgradeScroll & StatBoost), and CastScroll.
--   4. AetherSpellcaster cross-class Scroll learning + 1.4x Mana cost on non-native casts.
--   5. RuneWhisperer Campfire UpgradeRune option (no HP heal), Dual-Dispatch Rule (entity.Bus + RunBus),
--      and strict 1-choice-per-visit enforcement.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local EventBus = require(ServerScriptService.Shared.EventBus)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local CampfireService = require(script.Parent.Parent.Systems.CampfireService)
local ClassService = require(script.Parent.Parent.Systems.ClassService)
local RaceService = require(script.Parent.Parent.Systems.RaceService)
local RuneService = require(script.Parent.Parent.Systems.RuneService)
local ScrollService = require(script.Parent.Parent.Systems.ScrollService)

type ShieldRecord = {
	EntityId: string,
	Amount: number,
	Duration: number?,
}

type MockCombatHarness = {
	API: CombatTypes.CombatAPI,
	DamageLog: { CombatTypes.DamagePacket },
	ShieldLog: { ShieldRecord },
	TempModLog: { CombatTypes.TempStatModSpec },
	TrimCalls: { { Prefix: string?, Seconds: number } },
	SetNow: (now: number) -> (),
	GetNow: () -> number,
	ClearLogs: () -> (),
}

local function approxEqual(a: number, b: number, eps: number?): boolean
	return math.abs(a - b) <= (eps or 1e-5)
end

local function hasOptionId(options: { RunTypes.CampfireOption }, optionId: string): boolean
	for _, option in ipairs(options) do
		if option.OptionId == optionId then
			return true
		end
	end
	return false
end

local function createMockCombatHarness(): MockCombatHarness
	local damageLog: { CombatTypes.DamagePacket } = {}
	local shieldLog: { ShieldRecord } = {}
	local tempModLog: { CombatTypes.TempStatModSpec } = {}
	local trimCalls: { { Prefix: string?, Seconds: number } } = {}
	local currentNow = os.clock()
	local tempModSeq = 0

	local function getNow(): number
		return currentNow
	end

	local api: CombatTypes.CombatAPI = {
		ApplyDamage = function(_self: CombatTypes.CombatAPI, packet: CombatTypes.DamagePacket): CombatTypes.DamageResult
			table.insert(damageLog, packet)
			if packet.Cancelled then
				return {
					Applied = false,
					FinalDamage = 0,
					ShieldAbsorbed = 0,
					HpDamage = 0,
					ShieldBroken = false,
					WasParried = false,
					WasDodged = false,
					TargetKilled = false,
				}
			end

			local target = packet.Target
			local remaining = math.max(0, packet.Amount)
			local shieldAbsorbed = 0
			local shieldBroken = false

			if not packet.IgnoreShield and target.Shield > 0 then
				shieldAbsorbed = math.min(target.Shield, remaining)
				target.Shield -= shieldAbsorbed
				remaining -= shieldAbsorbed
				if target.Shield <= 0 then
					target.Shield = 0
					shieldBroken = true
				end
			end

			local hpDamage = math.min(target.HP, remaining)
			target.HP = math.max(0, target.HP - hpDamage)
			local killed = target.HP <= 0
			if killed then
				target.CombatState = "Dead"
			end

			return {
				Applied = true,
				FinalDamage = shieldAbsorbed + hpDamage,
				ShieldAbsorbed = shieldAbsorbed,
				HpDamage = hpDamage,
				ShieldBroken = shieldBroken,
				WasParried = false,
				WasDodged = false,
				TargetKilled = killed,
			}
		end,

		QueryHitbox = function(
			_self: CombatTypes.CombatAPI,
			source: CombatTypes.Entity,
			spec: CombatTypes.HitboxSpec,
			origin: CFrame?
		): { CombatTypes.Entity }
			local center = if origin ~= nil then origin.Position else source.CFrame.Position
			local maxDist = spec.Range or spec.Radius or 20
			local includeAllies = spec.IncludeAllies == true
			local results: { CombatTypes.Entity } = {}

			for _, candidate in ipairs(EntityManager:GetAllEntities()) do
				if candidate ~= source and candidate.CombatState ~= "Dead" and candidate.HP > 0 then
					local teamOk = includeAllies or candidate.Team ~= source.Team
					if teamOk then
						local dist = (candidate.CFrame.Position - center).Magnitude
						if dist <= maxDist then
							table.insert(results, candidate)
						end
					end
				end
			end

			table.sort(results, function(a: CombatTypes.Entity, b: CombatTypes.Entity): boolean
				local distA = (a.CFrame.Position - center).Magnitude
				local distB = (b.CFrame.Position - center).Magnitude
				if distA ~= distB then
					return distA < distB
				end
				return a.Id < b.Id
			end)

			local maxTargets = spec.MaxTargets
			if maxTargets ~= nil and #results > maxTargets then
				local trimmed: { CombatTypes.Entity } = {}
				for i = 1, maxTargets do
					table.insert(trimmed, results[i])
				end
				return trimmed
			end

			return results
		end,

		SpendMana = function(_self: CombatTypes.CombatAPI, entity: CombatTypes.Entity, amount: number): boolean
			if amount <= 0 then
				return true
			end
			if entity.Mana + 1e-6 < amount then
				return false
			end
			entity.Mana = math.max(0, entity.Mana - amount)
			return true
		end,

		AddMana = function(_self: CombatTypes.CombatAPI, entity: CombatTypes.Entity, amount: number): number
			if amount <= 0 then
				return 0
			end
			local before = entity.Mana
			entity.Mana = math.min(entity.MaxMana, entity.Mana + amount)
			return entity.Mana - before
		end,

		AddShield = function(
			_self: CombatTypes.CombatAPI,
			entity: CombatTypes.Entity,
			amount: number,
			duration: number?
		): number
			if amount > 0 then
				entity.Shield += amount
				table.insert(shieldLog, {
					EntityId = entity.Id,
					Amount = amount,
					Duration = duration,
				})
			end
			return entity.Shield
		end,

		Heal = function(_self: CombatTypes.CombatAPI, entity: CombatTypes.Entity, amount: number): (number, number)
			if amount <= 0 then
				return 0, 0
			end
			local missing = math.max(0, entity.MaxHP - entity.HP)
			local healed = math.min(missing, amount)
			local overheal = math.max(0, amount - healed)
			entity.HP += healed
			return healed, overheal
		end,

		SetCooldownReduction = function(_self: CombatTypes.CombatAPI, entity: CombatTypes.Entity, cdr: number): ()
			entity.CooldownReduction = math.clamp(cdr, 0, 0.80)
		end,

		TrimCooldowns = function(
			_self: CombatTypes.CombatAPI,
			entity: CombatTypes.Entity,
			prefix: string?,
			seconds: number
		): ()
			table.insert(trimCalls, {
				Prefix = prefix,
				Seconds = seconds,
			})
			if seconds <= 0 then
				return
			end
			local now = getNow()
			for key, expiresAt in pairs(entity.Cooldowns) do
				if expiresAt > now then
					if prefix == nil or string.sub(key, 1, #prefix) == prefix then
						entity.Cooldowns[key] = math.max(now, expiresAt - seconds)
					end
				end
			end
		end,

		ApplyTempStatMod = function(
			_self: CombatTypes.CombatAPI,
			entity: CombatTypes.Entity,
			mod: CombatTypes.TempStatModSpec
		): string
			table.insert(tempModLog, mod)
			tempModSeq += 1
			local modId = if mod.Id ~= nil and mod.Id ~= "" then mod.Id else string.format("TempMod_%d", tempModSeq)
			entity.Stats:AddModifier({
				Id = modId,
				Stat = mod.Stat,
				Layer = mod.Layer,
				Value = mod.Value,
				Priority = mod.Priority,
				ExpiresAt = getNow() + mod.Duration,
				Source = mod.Source,
			})
			return modId
		end,
	}

	return {
		API = api,
		DamageLog = damageLog,
		ShieldLog = shieldLog,
		TempModLog = tempModLog,
		TrimCalls = trimCalls,
		SetNow = function(now: number): ()
			currentNow = now
		end,
		GetNow = getNow,
		ClearLogs = function(): ()
			table.clear(damageLog)
			table.clear(shieldLog)
			table.clear(tempModLog)
			table.clear(trimCalls)
		end,
	}
end

local function createTestPlayer(userId: number, name: string, pos: Vector3?): CombatTypes.Entity
	local playerRef: ProfileTypes.PlayerRef = { UserId = userId, Name = name }
	return EntityManager:CreatePlayerEntity(playerRef, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	}, if pos ~= nil then CFrame.new(pos) else CFrame.identity)
end

local function testAllFiveRunesAndUpgrade(harness: MockCombatHarness): ()
	local player = createTestPlayer(5001, "RuneTester", Vector3.new(0, 0, 0))
	local enemy = EntityManager:CreateMonsterEntity("TestSlime", {
		MaxHP = 500,
		MaxPoise = 100,
		CFrame = CFrame.new(6, 0, 0),
	})

	-- 1. Earth_BastionParry: OnParrySuccess -> Shield + Earth AoE shockwave + UpgradeRune T1 -> T2
	local eqOk, eqErr = RuneService:Equip(player, ContentIds.Runes.Earth_BastionParry, 1)
	assert(eqOk and eqErr == nil, string.format("Equip Earth_BastionParry failed: %s", tostring(eqErr)))
	assert(RuneService:GetRuneTier(player, ContentIds.Runes.Earth_BastionParry) == 1, "Expected Earth_BastionParry tier 1")
	assert(player.Bus.OnParrySuccess:Count() == 1, "Expected exactly 1 OnParrySuccess listener at Tier 1")

	local parryCtx: CombatTypes.ParryContext = {
		Defender = player,
		Attacker = enemy,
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
		Presentation = {},
		Tags = {},
	}
	player.Bus.OnParrySuccess:Emit(parryCtx)
	assert(approxEqual(player.Shield, 20), string.format("Earth_BastionParry T1 must grant 20 Shield, got %s", tostring(player.Shield)))
	assert(#harness.DamageLog == 1, "Earth_BastionParry T1 must deal 1 AoE shockwave hit")
	assert(harness.DamageLog[1].DamageType == "Earth", "Earth_BastionParry shockwave must deal Earth damage")
	assert(approxEqual(harness.DamageLog[1].Amount, 15), "Earth_BastionParry T1 shockwave damage must be 15")

	-- Upgrade T1 -> T2: old hook must disconnect cleanly (still 1 listener) and apply T2 scaling (Shield 30, Damage 23)
	harness.ClearLogs()
	player.Shield = 0
	local upOk, newTier, upErr = RuneService:UpgradeRune(player, ContentIds.Runes.Earth_BastionParry)
	assert(upOk and newTier == 2 and upErr == nil, string.format("UpgradeRune Earth_BastionParry failed: %s", tostring(upErr)))
	assert(player.Bus.OnParrySuccess:Count() == 1, "UpgradeRune must disconnect old T1 hook so only 1 listener remains")

	player.Bus.OnParrySuccess:Emit(parryCtx)
	assert(approxEqual(player.Shield, 30), string.format("Earth_BastionParry T2 must grant 30 Shield (no T1 leak), got %s", tostring(player.Shield)))
	assert(#harness.DamageLog == 1 and approxEqual(harness.DamageLog[1].Amount, 23), "Earth_BastionParry T2 shockwave must deal 23 damage once")

	-- 2. Water_TidalFlow: M2 OnHit trims active "Scroll:" cooldowns (not M1 hits, not non-Scroll cooldowns)
	harness.ClearLogs()
	local t0 = 1000.0
	harness.SetNow(t0)
	local waterOk = RuneService:Equip(player, ContentIds.Runes.Water_TidalFlow, 1)
	assert(waterOk, "Equip Water_TidalFlow failed")

	player.Cooldowns["Scroll:Aether_ArcaneLance"] = t0 + 6.0
	player.Cooldowns["Dash"] = t0 + 3.0

	local m1Packet: CombatTypes.DamagePacket = {
		Source = player,
		Target = enemy,
		Amount = 10,
		DamageType = "Physical",
		PoiseDamage = 5,
		IsCritical = false,
		CanParry = true,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "M1",
		SourceId = ContentIds.Weapons.Sword,
		Presentation = {},
		Tags = {},
	}
	local appliedResult: CombatTypes.DamageResult = {
		Applied = true,
		FinalDamage = 10,
		ShieldAbsorbed = 0,
		HpDamage = 10,
		ShieldBroken = false,
		WasParried = false,
		WasDodged = false,
		TargetKilled = false,
	}
	player.Bus.OnHit:Emit({
		Source = player,
		Target = enemy,
		Packet = m1Packet,
		Result = appliedResult,
	})
	assert(approxEqual(player.Cooldowns["Scroll:Aether_ArcaneLance"] or 0, t0 + 6.0), "M1 hit must NOT trigger Water_TidalFlow")

	local m2Packet = table.clone(m1Packet)
	m2Packet.ActionKind = "M2"
	player.Bus.OnHit:Emit({
		Source = player,
		Target = enemy,
		Packet = m2Packet,
		Result = appliedResult,
	})
	local cdAfterT1 = player.Cooldowns["Scroll:Aether_ArcaneLance"] or 0
	assert(
		approxEqual(cdAfterT1, t0 + 5.0),
		string.format("Water_TidalFlow T1 must trim Scroll cooldown by 1.0s, got remaining %s", tostring(cdAfterT1 - t0))
	)
	assert(approxEqual(player.Cooldowns["Dash"] or 0, t0 + 3.0), "Water_TidalFlow must not trim non-Scroll cooldowns")

	local waterUpOk, waterTier = RuneService:UpgradeRune(player, ContentIds.Runes.Water_TidalFlow)
	assert(waterUpOk and waterTier == 2, "Water_TidalFlow upgrade to T2 failed")
	player.Bus.OnHit:Emit({
		Source = player,
		Target = enemy,
		Packet = m2Packet,
		Result = appliedResult,
	})
	assert(
		approxEqual(player.Cooldowns["Scroll:Aether_ArcaneLance"] or 0, t0 + 3.5),
		"Water_TidalFlow T2 must trim Scroll cooldown by 1.5s without old T1 leak"
	)

	-- 3. Fire_CinderFinale: OnCritical triggers AoE Fire burst
	harness.ClearLogs()
	local fireOk = RuneService:Equip(player, ContentIds.Runes.Fire_CinderFinale, 1)
	assert(fireOk, "Equip Fire_CinderFinale failed")

	local critAction: CombatTypes.ActionContext = {
		Source = player,
		ActionKind = "Critical",
		WeaponId = ContentIds.Weapons.Sword,
		ComboStep = 3,
		RequiredComboSteps = 3,
		DamageMult = 2.0,
		PoiseDamage = 25,
		IsCritical = true,
		ManaCost = 0,
		Cooldown = 0,
		WindupSeconds = 0.2,
		Hitbox = nil,
		ExtraHits = 0,
		Cancelled = false,
		Presentation = {},
		Tags = {},
	}
	player.Bus.OnCritical:Emit(critAction)
	assert(#harness.DamageLog == 1, "Fire_CinderFinale T1 must deal 1 AoE Fire burst hit")
	assert(harness.DamageLog[1].DamageType == "Fire", "Fire_CinderFinale burst must deal Fire damage")
	assert(approxEqual(harness.DamageLog[1].Amount, 25), "Fire_CinderFinale T1 burst must deal 25 Fire damage")
	assert(harness.DamageLog[1].Tags.Burn == true, "Fire_CinderFinale packet must tag Burn")

	harness.ClearLogs()
	local fireUpOk, fireTier = RuneService:UpgradeRune(player, ContentIds.Runes.Fire_CinderFinale)
	assert(fireUpOk and fireTier == 2, "Fire_CinderFinale upgrade to T2 failed")
	player.Bus.OnCritical:Emit(critAction)
	assert(#harness.DamageLog == 1 and approxEqual(harness.DamageLog[1].Amount, 35), "Fire_CinderFinale T2 burst must deal 35 damage once")

	-- 4. Air_GaleBlink: ModifyDash -> PhaseBlink + IsBlink + Distance; OnDashStart/End -> AttackSpeed temp stat mod
	harness.ClearLogs()
	local airOk = RuneService:Equip(player, ContentIds.Runes.Air_GaleBlink, 1)
	assert(airOk, "Equip Air_GaleBlink failed")

	local dashCtx: CombatTypes.DashContext = {
		Entity = player,
		Direction = Vector3.new(0, 0, -1),
		Distance = CombatConstants.Dash.Distance,
		IFrameSeconds = CombatConstants.Dash.IFrameSeconds,
		Cooldown = CombatConstants.Dash.CooldownSeconds,
		ManaCost = 0,
		IsBlink = false,
		DashMode = nil,
		Cancelled = false,
		Presentation = {},
		Tags = {},
	}
	player.Bus.ModifyDash:Run(dashCtx)
	assert(dashCtx.DashMode == "PhaseBlink", "Air_GaleBlink must set DashMode = 'PhaseBlink'")
	assert(dashCtx.IsBlink == true, "Air_GaleBlink must set IsBlink = true")
	assert(approxEqual(dashCtx.Distance, CombatConstants.Dash.Distance + 4), "Air_GaleBlink T1 must increase Distance by +4")

	player.Bus.OnDashEnd:Emit(dashCtx)
	assert(approxEqual(player.Stats:Get("AttackSpeed", t0 + 0.5), 1.15), "Air_GaleBlink T1 must grant 1.15x AttackSpeed surge")
	assert(approxEqual(player.Stats:Get("AttackSpeed", t0 + 5.0), 1.0), "Air_GaleBlink AttackSpeed surge must expire after duration")

	local airUpOk, airTier = RuneService:UpgradeRune(player, ContentIds.Runes.Air_GaleBlink)
	assert(airUpOk and airTier == 2, "Air_GaleBlink upgrade to T2 failed")
	dashCtx.Distance = CombatConstants.Dash.Distance
	player.Bus.ModifyDash:Run(dashCtx)
	assert(approxEqual(dashCtx.Distance, CombatConstants.Dash.Distance + 6), "Air_GaleBlink T2 must increase Distance by +6 without T1 stacking")
	player.Bus.OnDashStart:Emit(dashCtx)
	assert(approxEqual(player.Stats:Get("AttackSpeed", t0 + 0.5), 1.20), "Air_GaleBlink T2 must grant 1.20x AttackSpeed surge")

	-- 5. Spirit_FracturedCadence: Spirit override runs last, reduces RequiredComboSteps by 1 (min 2), scales Crit DamageMult by tier
	local spiritOk = RuneService:Equip(player, ContentIds.Runes.Spirit_FracturedCadence, 1)
	assert(spiritOk, "Equip Spirit_FracturedCadence failed")

	local orderLog: { string } = {}
	local lateNormalM1 = player.Bus.ModifyM1:Subscribe(function(ctx: CombatTypes.ActionContext)
		table.insert(orderLog, "NormalLate")
		ctx.RequiredComboSteps = 4
	end, 500, false)
	local lateNormalCrit = player.Bus.ModifyCritical:Subscribe(function(ctx: CombatTypes.ActionContext)
		table.insert(orderLog, "NormalLateCrit")
		ctx.DamageMult = 2.0
	end, 500, false)

	local m1Ctx: CombatTypes.ActionContext = {
		Source = player,
		ActionKind = "M1",
		WeaponId = ContentIds.Weapons.Sword,
		ComboStep = 1,
		RequiredComboSteps = 3,
		DamageMult = 1.0,
		PoiseDamage = 10,
		IsCritical = false,
		ManaCost = 0,
		Cooldown = 0,
		WindupSeconds = 0.1,
		Hitbox = nil,
		ExtraHits = 0,
		Cancelled = false,
		Presentation = {},
		Tags = {},
	}
	player.Bus.ModifyM1:Run(m1Ctx)
	-- NormalLate sets RequiredComboSteps=4 first, then Spirit override runs AFTER and decrements 4 -> 3!
	assert(m1Ctx.RequiredComboSteps == 3, string.format("Spirit override must run after Normal P500 (4 -> 3), got %s", tostring(m1Ctx.RequiredComboSteps)))
	lateNormalM1:Disconnect()

	-- Minimum clamp check: RequiredComboSteps = 2 must remain 2 (min 2)
	m1Ctx.RequiredComboSteps = 2
	player.Bus.ModifyM1:Run(m1Ctx)
	assert(m1Ctx.RequiredComboSteps == 2, "Spirit_FracturedCadence must clamp RequiredComboSteps at min 2")

	-- ModifyCritical scaling: NormalLateCrit sets 2.0, Spirit override scales by 1.10x -> 2.20
	critAction.DamageMult = 1.0
	player.Bus.ModifyCritical:Run(critAction)
	assert(approxEqual(critAction.DamageMult, 2.20), string.format("Spirit_FracturedCadence T1 must scale Crit mult to 2.20, got %s", tostring(critAction.DamageMult)))

	-- Upgrade T1 -> T2 -> ... -> T6 (MaxTier), verify T2 scaling (2.0 * 1.20 = 2.40) and cap at MaxTier=6
	local spiritUpOk, spiritTier2 = RuneService:UpgradeRune(player, ContentIds.Runes.Spirit_FracturedCadence)
	assert(spiritUpOk and spiritTier2 == 2, "Spirit_FracturedCadence T2 upgrade failed")
	critAction.DamageMult = 1.0
	player.Bus.ModifyCritical:Run(critAction)
	assert(approxEqual(critAction.DamageMult, 2.40), "Spirit_FracturedCadence T2 must scale Crit mult to 2.40 without old T1 hook")

	for expectedTier = 3, 6 do
		local okTier, reachedTier = RuneService:UpgradeRune(player, ContentIds.Runes.Spirit_FracturedCadence)
		assert(okTier and reachedTier == expectedTier, string.format("Expected upgrade to tier %d", expectedTier))
	end
	local overMaxOk, overMaxTier, overMaxErr = RuneService:UpgradeRune(player, ContentIds.Runes.Spirit_FracturedCadence)
	assert(not overMaxOk and overMaxTier == 6 and overMaxErr == "RuneAtMaxTier", "UpgradeRune must reject upgrading past MaxTier 6")

	lateNormalCrit:Disconnect()
	RuneService:ClearEntity(player)
	assert(#player.Equipped.RuneIds == 0, "ClearEntity must clear all equipped runes")
	assert(player.Bus.OnParrySuccess:Count() == 0, "ClearEntity must disconnect Earth rune hook")
	assert(player.Bus.OnHit:Count() == 0, "ClearEntity must disconnect Water rune hook")
	assert(player.Bus.OnCritical:Count() == 0, "ClearEntity must disconnect Fire rune hook")
	assert(player.Bus.ModifyDash:Count() == 0, "ClearEntity must disconnect Air rune hook")
	assert(player.Bus.ModifyM1:Count() == 0 and player.Bus.ModifyCritical:Count() == 0, "ClearEntity must disconnect Spirit rune hooks")

	EntityManager:RemoveEntity(player.Id)
	EntityManager:RemoveEntity(enemy.Id)
end

local function testCragbornAndVesselRaces(harness: MockCombatHarness): ()
	local player = createTestPlayer(5002, "RaceTester")
	local runBus = Services:GetRunBus()

	-- Default Vessel baseline
	local vesselOk, vesselErr = RaceService:ApplyRace(player, ContentIds.Races.Vessel)
	assert(vesselOk and vesselErr == nil, string.format("ApplyRace Vessel failed: %s", tostring(vesselErr)))
	assert(approxEqual(player.MaxHP, 100), "Vessel baseline MaxHP must be 100")
	assert(approxEqual(player.Stats:Get("MoveSpeed"), 16), "Vessel baseline MoveSpeed must be 16")
	assert(approxEqual(player.Shield, 0), "Vessel baseline Shield must be 0")

	-- Apply Cragborn: converts 30% of MaxHP (100 -> 70) into 30 Shield + MoveSpeed tradeoff (16 -> 14)
	harness.ClearLogs()
	local cragOk, cragErr = RaceService:ApplyRace(player, ContentIds.Races.Cragborn)
	assert(cragOk and cragErr == nil, string.format("ApplyRace Cragborn failed: %s", tostring(cragErr)))
	assert(approxEqual(player.MaxHP, 70), string.format("Cragborn must reduce MaxHP by 30%% (100 -> 70), got %s", tostring(player.MaxHP)))
	assert(approxEqual(player.HP, 70), "Cragborn HP must clamp to reduced MaxHP (70)")
	assert(approxEqual(player.Shield, 30), string.format("Cragborn must grant 30 converted Shield, got %s", tostring(player.Shield)))
	assert(player.Stats:Get("MoveSpeed") < 16, "Cragborn must apply a MoveSpeed tradeoff (< 16)")
	assert(approxEqual(player.Stats:Get("MoveSpeed"), 14), "Cragborn MoveSpeed must be 14 (-2 tradeoff)")

	-- Deplete Shield in combat, then emit RunBus.OnEncounterClear -> Shield regenerates back to 30
	player.Shield = 0
	local clearEvent: CombatTypes.EncounterEvent = {
		EncounterId = "Enc_Room1",
		ActId = ContentIds.Acts.Act1_Forest,
		NodeId = "Node_1",
		PlaceType = "Combat",
		ParticipantUserIds = { 5002 },
	}
	runBus.OnEncounterClear:Emit(clearEvent)
	assert(approxEqual(player.Shield, 30), string.format("Cragborn Shield must regenerate to 30 on OnEncounterClear, got %s", tostring(player.Shield)))

	-- Partially chip Shield, then emit RunBus.OnEncounterStart -> tops back up to 30 without over-stacking
	player.Shield = 12
	runBus.OnEncounterStart:Emit(clearEvent)
	assert(approxEqual(player.Shield, 30), string.format("Cragborn Shield must top up to 30 on OnEncounterStart, got %s", tostring(player.Shield)))

	-- Swap back to Vessel -> cleans up hooks & stat mods cleanly
	local swapOk = RaceService:ApplyRace(player, ContentIds.Races.Vessel)
	assert(swapOk, "Swap back to Vessel failed")
	assert(approxEqual(player.MaxHP, 100), "Swapping off Cragborn must restore MaxHP to 100")
	assert(approxEqual(player.Stats:Get("MoveSpeed"), 16), "Swapping off Cragborn must restore MoveSpeed to 16")
	player.Shield = 0
	runBus.OnEncounterClear:Emit(clearEvent)
	assert(approxEqual(player.Shield, 0), "After removing Cragborn, OnEncounterClear must no longer grant Shield")

	RaceService:ClearEntity(player)
	EntityManager:RemoveEntity(player.Id)
end

local function testScrollsAndAetherSpellcaster(harness: MockCombatHarness): ()
	local player = createTestPlayer(5003, "ScrollTester", Vector3.new(0, 0, 0))
	local enemy = EntityManager:CreateMonsterEntity("TargetDummy", {
		MaxHP = 300,
		MaxPoise = 100,
		CFrame = CFrame.new(5, 0, 0),
	})

	-- Seeded Roll from RunContentPool filtered by ClassPool and Rarity
	local pool: RunTypes.RunContentPool = {
		HostUserId = 5003,
		SelectedActId = ContentIds.Acts.Act1_Forest,
		SelectedActPackId = ContentIds.Packs.Base,
		ActivePackIds = { ContentIds.Packs.Base },
		MonsterPackIds = { ContentIds.Packs.Base },
		WeaponPackIds = { ContentIds.Packs.Base },
		EncounterPackIds = { ContentIds.Packs.Base },
		AllowedMonsterIds = {},
		AllowedWeaponIds = {},
		AllowedEventIds = {},
		AllowedPuzzleIds = {},
		AllowedRuneIds = {},
		AllowedScrollIds = {
			"Aether_ArcaneLance",
			"Aether_VoidNova",
			"Whisper_RunicWard",
			"Whisper_GlyphDetonation",
		},
		AllowedActIds = { ContentIds.Acts.Act1_Forest },
	}

	local rolledAetherRare = ScrollService:RollScrolls(pool, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		Rarity = "Rare",
		Count = 1,
		Rng = Random.new(42),
	})
	assert(#rolledAetherRare == 1 and rolledAetherRare[1] == "Aether_VoidNova", "Filtered roll must return Aether_VoidNova")

	local rolledWhisperDet1 = ScrollService:RollScrolls(pool, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		Count = 2,
		Rng = Random.new(99),
	})
	local rolledWhisperDet2 = ScrollService:RollScrolls(pool, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		Count = 2,
		Rng = Random.new(99),
	})
	assert(
		#rolledWhisperDet1 == 2
			and rolledWhisperDet1[1] == rolledWhisperDet2[1]
			and rolledWhisperDet1[2] == rolledWhisperDet2[2],
		"Seeded RollScrolls must be deterministic"
	)

	-- RuneWhisperer cannot learn off-class AetherSpellcaster scrolls
	local rwOk = ClassService:ApplyClass(player, ContentIds.Classes.RuneWhisperer)
	assert(rwOk, "ApplyClass RuneWhisperer failed")
	local canLearnOffAsRW, rwReason = ScrollService:CanLearnScroll(player, "Aether_ArcaneLance")
	assert(not canLearnOffAsRW and rwReason == "ScrollNotInClassPool", "RuneWhisperer must be blocked from learning AetherSpellcaster scrolls")

	-- Apply AetherSpellcaster: can learn scrolls from ANY class pool, pays 1.4x Mana for non-native casts
	local asOk, asErr = ClassService:ApplyClass(player, ContentIds.Classes.AetherSpellcaster)
	assert(asOk and asErr == nil, string.format("ApplyClass AetherSpellcaster failed: %s", tostring(asErr)))
	assert(approxEqual(player.MaxMana, 130) and approxEqual(player.Mana, 130), "AetherSpellcaster must set BaseStats MaxMana = 130")

	local canLearnOffAsAether = ScrollService:CanLearnScroll(player, "Whisper_RunicWard")
	assert(canLearnOffAsAether, "AetherSpellcaster ModifyCanLearnScroll must permit learning off-class RuneWhisperer scrolls")

	local learnNativeOk, nativeSlot = ScrollService:LearnScroll(player, "Aether_ArcaneLance")
	assert(learnNativeOk and nativeSlot == 1, "Learning native Aether_ArcaneLance into slot 1 must succeed")

	local learnOffOk, offSlot = ScrollService:LearnScroll(player, "Whisper_RunicWard")
	assert(learnOffOk and offSlot == 2, "AetherSpellcaster learning off-class Whisper_RunicWard into slot 2 must succeed")

	-- MaxScrollSlots = 2 enforcement + explicit slot replacement
	local overflowOk, _, overflowErr = ScrollService:LearnScroll(player, "Aether_VoidNova")
	assert(not overflowOk and overflowErr == "ScrollSlotsFull", "Learning a 3rd scroll without replaceSlotIndex must fail with ScrollSlotsFull")

	-- Cast native scroll (base ManaCost = 25): pays exact 25 Mana
	local castTime = 2000.0
	harness.SetNow(castTime)
	harness.ClearLogs()
	PresentationBus:ClearCaptured()

	local onScrollCastCount = 0
	local scrollSub = player.Bus.OnScrollCast:Subscribe(function(_ctx: CombatTypes.ScrollCastContext)
		onScrollCastCount += 1
	end)

	local castNativeOk, castNativeErr, nativeCtx = ScrollService:CastScroll(player, 1, enemy.CFrame.Position, castTime)
	assert(castNativeOk and castNativeErr == nil, string.format("Native scroll cast failed: %s", tostring(castNativeErr)))
	assert(nativeCtx ~= nil, "Native scroll cast must return ScrollCastContext")
	assert(approxEqual(nativeCtx.ManaCost, 25), "Native scroll cast must pay base 25 Mana")
	assert(approxEqual(player.Mana, 105), string.format("Expected 105 Mana after 25 native cast, got %s", tostring(player.Mana)))
	assert(approxEqual(player.LastCombatTime, castTime), "ScrollService:CastScroll must mark entity.LastCombatTime")
	assert(approxEqual(player.Cooldowns["Scroll:Aether_ArcaneLance"] or 0, castTime + 5.0), "Native scroll cast must set Scroll: cooldown timestamp")
	assert(#harness.DamageLog == 1 and harness.DamageLog[1].DamageType == "Aether", "Aether_ArcaneLance OnCast must deal Aether damage")

	-- Cooldown rejection
	local cdOk, cdErr = ScrollService:CastScroll(player, 1, enemy.CFrame.Position, castTime + 1.0)
	assert(not cdOk and cdErr == "OnCooldown", "Casting scroll on active cooldown must return OnCooldown")

	-- Cast off-class scroll Whisper_RunicWard (base ManaCost = 20 -> 1.4x = 28 Mana!)
	local manaBeforeOffCast = player.Mana
	local castOffOk, castOffErr, offCtx = ScrollService:CastScroll(player, 2, nil, castTime)
	assert(castOffOk and castOffErr == nil, string.format("Off-class scroll cast failed: %s", tostring(castOffErr)))
	assert(offCtx ~= nil, "Off-class scroll cast must return ScrollCastContext")
	assert(approxEqual(offCtx.ManaCost, 28), string.format("AetherSpellcaster must pay 1.4x Mana (28) for non-native scroll, got %s", tostring(offCtx.ManaCost)))
	assert(offCtx.Tags.NonNativeScroll == true, "Non-native cast must tag NonNativeScroll")
	assert(approxEqual(player.Mana, manaBeforeOffCast - 28), "Mana spent must equal 1.4x cost (28)")
	assert(approxEqual(player.Shield, 30), "Whisper_RunicWard OnCast must grant 30 Shield")
	assert(onScrollCastCount == 2, "OnScrollCast must fire for both scroll casts")

	local captured = PresentationBus:GetCaptured()
	local scrollCastEvents = 0
	for _, ev in ipairs(captured) do
		if ev.EventType == "ScrollCast" then
			scrollCastEvents += 1
		end
	end
	assert(scrollCastEvents == 2, "PresentationBus must emit ScrollCast presentation events")

	-- BurnScroll mode 1: UpgradeScroll (+1 tier on equipped slot 1)
	local burnUpOk, burnUpRes, burnUpErr = ScrollService:BurnScroll(player, "Aether_VoidNova", {
		Mode = "UpgradeScroll",
		TargetSlotIndex = 1,
	})
	assert(burnUpOk and burnUpErr == nil, string.format("BurnScroll UpgradeScroll failed: %s", tostring(burnUpErr)))
	assert(burnUpRes ~= nil, "BurnScroll UpgradeScroll must return result")
	assert(burnUpRes.UpgradedScrollId == "Aether_ArcaneLance" and burnUpRes.NewTier == 2, "BurnScroll must upgrade slot 1 to Tier 2")
	assert(ScrollService:GetScrollTier(player, "Aether_ArcaneLance") == 2, "ScrollTiers must reflect upgraded Tier 2")

	-- BurnScroll mode 2: StatBoost (permanent flat modifier via entity.Stats:AddModifier)
	local apBeforeBurn = player.Stats:Get("AttackPower")
	local burnStatOk, burnStatRes, burnStatErr = ScrollService:BurnScroll(player, "Whisper_GlyphDetonation", {
		Mode = "StatBoost",
		StatName = "AttackPower",
	})
	assert(burnStatOk and burnStatErr == nil, string.format("BurnScroll StatBoost failed: %s", tostring(burnStatErr)))
	assert(burnStatRes ~= nil, "BurnScroll StatBoost must return result")
	assert(burnStatRes.StatName == "AttackPower" and burnStatRes.StatBonus == 3, "Default AttackPower BurnScroll boost must be +3")
	assert(approxEqual(player.Stats:Get("AttackPower"), apBeforeBurn + 3), "BurnScroll StatBoost must permanently raise AttackPower via StatCalculator")

	-- Slot replacement check
	local replaceOk, replacedSlot = ScrollService:LearnScroll(player, "Aether_VoidNova", 2)
	assert(replaceOk and replacedSlot == 2 and player.Equipped.ScrollIds[2] == "Aether_VoidNova", "Replacing slot 2 must equip Aether_VoidNova")

	-- Swapping off AetherSpellcaster cleanly disconnects ModifyCanLearnScroll / ModifyScrollCast
	ClassService:ClearEntity(player)
	assert(player.Bus.ModifyCanLearnScroll:Count() == 0 and player.Bus.ModifyScrollCast:Count() == 0, "ClassService:ClearEntity must disconnect class hooks")

	scrollSub:Disconnect()
	ScrollService:ClearEntity(player)
	EntityManager:RemoveEntity(player.Id)
	EntityManager:RemoveEntity(enemy.Id)
end

local function testRuneWhispererCampfireAndDualDispatch(_harness: MockCombatHarness): ()
	local whisperer = createTestPlayer(5004, "WhispererPlayer")
	local ally = createTestPlayer(5005, "AetherAlly")
	local runBus = Services:GetRunBus()

	assert(ClassService:ApplyClass(whisperer, ContentIds.Classes.RuneWhisperer), "ApplyClass RuneWhisperer failed")
	assert(ClassService:ApplyClass(ally, ContentIds.Classes.AetherSpellcaster), "ApplyClass AetherSpellcaster on ally failed")
	assert(RuneService:Equip(whisperer, ContentIds.Runes.Earth_BastionParry, 1), "Equip rune on RuneWhisperer failed")

	-- Injure both players so we verify UpgradeRune does NOT heal while Rest DOES heal
	whisperer.HP = 50
	ally.HP = 50

	-- Verify Dual-Dispatch Rule (both entity.Bus.ModifyCampfireOptions AND RunBus.ModifyCampfireOptions run)
	local runBusModifyCalls = 0
	local runBusModifyHandle = runBus.ModifyCampfireOptions:Subscribe(function(ctx: CombatTypes.CampfireOptionsContext)
		runBusModifyCalls += 1
		assert(ctx.Entity ~= nil, "CampfireOptionsContext.Entity must be populated during Dual-Dispatch")
		table.insert(ctx.Options, {
			OptionId = "GlobalRunBlessing",
			Kind = "GlobalRunBlessing",
			Title = "Global Blessing (Test)",
			Description = "Injected via RunBus.ModifyCampfireOptions",
			Enabled = false,
		})
	end, 100, false)

	local campfireEnterReceived = false
	local enterHandle = runBus.OnCampfireEnter:Subscribe(function(event: CombatTypes.CampfireEnterEvent)
		campfireEnterReceived = event.ActIndex == 1 and event.CampfireIndex == 1 and event.NodeId == "Campfire_1"
	end, 100)

	PresentationBus:ClearCaptured()

	local session = CampfireService:EnterCampfire({
		ActIndex = 1,
		CampfireIndex = 1,
		NodeId = "Campfire_1",
		Entities = { whisperer, ally },
		RestHealPercent = 0.40,
	})

	assert(campfireEnterReceived, "CampfireService:EnterCampfire must emit OnCampfireEnter on RunBus")
	assert(runBusModifyCalls == 2, string.format("Dual-Dispatch must invoke RunBus.ModifyCampfireOptions for each entity (2), got %d", runBusModifyCalls))

	local whispererOpts = CampfireService:GetOptions(session.VisitId, whisperer)
	local allyOpts = CampfireService:GetOptions(session.VisitId, ally)

	assert(hasOptionId(whispererOpts, "Rest"), "Campfire options must include Rest")
	assert(hasOptionId(whispererOpts, "BurnScroll"), "Campfire options must include BurnScroll")
	assert(hasOptionId(whispererOpts, "UpgradeRune"), "RuneWhisperer must inject UpgradeRune via entity.Bus.ModifyCampfireOptions")
	assert(hasOptionId(whispererOpts, "GlobalRunBlessing"), "Campfire must include RunBus.ModifyCampfireOptions mutations")

	assert(not hasOptionId(allyOpts, "UpgradeRune"), "Non-RuneWhisperer ally must NOT receive UpgradeRune option")
	assert(hasOptionId(allyOpts, "GlobalRunBlessing"), "Ally must still receive RunBus.ModifyCampfireOptions mutations")

	-- RuneWhisperer chooses UpgradeRune: upgrades rune T1 -> T2 and does NOT heal HP
	local upOk, upRes, upErr = CampfireService:SubmitChoice(session.VisitId, whisperer, {
		OptionId = "UpgradeRune",
		RuneId = ContentIds.Runes.Earth_BastionParry,
	})
	assert(upOk and upErr == nil, string.format("RuneWhisperer UpgradeRune campfire choice failed: %s", tostring(upErr)))
	assert(upRes ~= nil, "UpgradeRune choice must return CampfireChoiceResult")
	assert(upRes.UpgradedRuneId == ContentIds.Runes.Earth_BastionParry and upRes.NewRuneTier == 2, "UpgradeRune choice must raise rune to Tier 2")
	assert(RuneService:GetRuneTier(whisperer, ContentIds.Runes.Earth_BastionParry) == 2, "Entity RuneTiers must be Tier 2 after campfire upgrade")
	assert(whisperer.HP == 50, string.format("UpgradeRune must NOT heal HP (consumes Rest turn), got HP=%s", tostring(whisperer.HP)))
	assert(CampfireService:HasChosen(session.VisitId, whisperer), "HasChosen must report true after choice")

	-- Strictly 1 choice per campfire visit: 2nd choice (Rest) must be rejected!
	local secondOk, _, secondErr = CampfireService:SubmitChoice(session.VisitId, whisperer, {
		OptionId = "Rest",
	})
	assert(not secondOk and secondErr == "ChoiceAlreadyMade", "Second campfire choice on same visit must be rejected with ChoiceAlreadyMade")
	assert(whisperer.HP == 50, "Rejected 2nd campfire choice must not heal entity")

	-- Ally chooses Rest: heals 40% of MaxHP (95 * 0.40 = 38 -> HP 50 + 38 = 88) and blocks 2nd choice
	local restOk, restRes, restErr = CampfireService:SubmitChoice(session.VisitId, ally, {
		OptionId = "Rest",
	})
	assert(restOk and restErr == nil, string.format("Ally Rest choice failed: %s", tostring(restErr)))
	assert(restRes ~= nil, "Rest choice must return CampfireChoiceResult")
	assert(restRes.HealedAmount == 38 and ally.HP == 88, string.format("Expected ally Rest heal +38 to 88 HP, got HP=%s", tostring(ally.HP)))

	local allySecondOk, _, allySecondErr = CampfireService:SubmitChoice(session.VisitId, ally, {
		OptionId = "BurnScroll",
		BurnedScrollId = "Aether_ArcaneLance",
	})
	assert(not allySecondOk and allySecondErr == "ChoiceAlreadyMade", "Ally 2nd campfire choice must also be rejected")

	-- Fresh campfire visit: verify BurnScroll option resolves cleanly via ScrollService
	local session2 = CampfireService:EnterCampfire({
		ActIndex = 1,
		CampfireIndex = 2,
		NodeId = "Campfire_2",
		Entities = { ally },
	})
	local apBefore = ally.Stats:Get("AttackPower")
	local burnChoiceOk, burnChoiceRes, burnChoiceErr = CampfireService:SubmitChoice(session2.VisitId, ally, {
		OptionId = "BurnScroll",
		BurnedScrollId = "Aether_ArcaneLance",
		BurnOptions = {
			Mode = "StatBoost",
			StatName = "AttackPower",
		},
	})
	assert(burnChoiceOk and burnChoiceRes ~= nil and burnChoiceErr == nil, string.format("Campfire BurnScroll failed: %s", tostring(burnChoiceErr)))
	assert(approxEqual(ally.Stats:Get("AttackPower"), apBefore + 3), "Campfire BurnScroll must apply StatBoost via ScrollService")

	runBusModifyHandle:Disconnect()
	enterHandle:Disconnect()
	CampfireService:CloseSession(session.VisitId)
	CampfireService:CloseSession(session2.VisitId)
	RuneService:ClearEntity(whisperer)
	ClassService:ClearEntity(whisperer)
	ClassService:ClearEntity(ally)
	ScrollService:ClearEntity(ally)
	EntityManager:RemoveEntity(whisperer.Id)
	EntityManager:RemoveEntity(ally.Id)
end

return function(): ()
	local previousCombatAPI = Services.CombatAPI
	local previousRunBus = Services.RunBus

	local ok, err = pcall(function()
		EntityManager:ClearAll()
		PresentationBus:Reset()
		PresentationBus:SetRemoteBroadcastEnabled(false)
		PresentationBus:SetCaptureEnabled(true)

		ContentRegistry:Reset()
		ContentRegistry:Init()

		-- Sanity check that all Track B content auto-indexed cleanly
		assert(ContentRegistry:GetById(ContentIds.Runes.Earth_BastionParry) ~= nil, "Earth_BastionParry missing from ContentRegistry")
		assert(ContentRegistry:GetById(ContentIds.Runes.Water_TidalFlow) ~= nil, "Water_TidalFlow missing from ContentRegistry")
		assert(ContentRegistry:GetById(ContentIds.Runes.Fire_CinderFinale) ~= nil, "Fire_CinderFinale missing from ContentRegistry")
		assert(ContentRegistry:GetById(ContentIds.Runes.Air_GaleBlink) ~= nil, "Air_GaleBlink missing from ContentRegistry")
		assert(ContentRegistry:GetById(ContentIds.Runes.Spirit_FracturedCadence) ~= nil, "Spirit_FracturedCadence missing from ContentRegistry")
		assert(#ContentRegistry:GetByCategory("Scrolls") >= 4, "Expected at least 4 Sample Scrolls in ContentRegistry")
		assert(ContentRegistry:GetById(ContentIds.Classes.AetherSpellcaster) ~= nil, "AetherSpellcaster missing from ContentRegistry")
		assert(ContentRegistry:GetById(ContentIds.Classes.RuneWhisperer) ~= nil, "RuneWhisperer missing from ContentRegistry")
		assert(ContentRegistry:GetById(ContentIds.Races.Vessel) ~= nil, "Vessel missing from ContentRegistry")
		assert(ContentRegistry:GetById(ContentIds.Races.Cragborn) ~= nil, "Cragborn missing from ContentRegistry")

		local harness = createMockCombatHarness()
		local runBus = EventBus.new()
		Services:SetCombatAPI(harness.API)
		Services:SetRunBus(runBus)

		testAllFiveRunesAndUpgrade(harness)
		testCragbornAndVesselRaces(harness)
		testScrollsAndAetherSpellcaster(harness)
		testRuneWhispererCampfireAndDualDispatch(harness)
	end)

	-- Always clean up test state even if an assertion failed.
	CampfireService:Reset()
	RuneService:Reset()
	ScrollService:Reset()
	ClassService:Reset()
	RaceService:Reset()
	EntityManager:ClearAll()
	PresentationBus:Reset()
	ContentRegistry:Reset()
	Services:Reset()
	if previousCombatAPI ~= nil then
		Services:SetCombatAPI(previousCombatAPI)
	end
	if previousRunBus ~= nil then
		Services:SetRunBus(previousRunBus)
	end

	if not ok then
		error(err, 0)
	end
end
