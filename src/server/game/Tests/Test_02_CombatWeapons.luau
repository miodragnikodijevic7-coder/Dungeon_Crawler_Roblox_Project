--!strict

-- Stage 2 Track A verification suite (Hard Rule 6: returns function(): () using assert()).
-- Verifies:
--   1. Starter weapons (Sword, Staff, Knife) auto-indexing, Base pack metadata, and universal class equip.
--   2. Sword 3-hit Full-Combo Critical, M2 guard-break poise shatter, and finisher shatter passive.
--   3. Knife 5-hit Full-Combo Critical, M2 lunge/backstep, and recovery reduction passive.
--   4. Staff 3-hit ranged bolts, slow Aether Orb M2 (ProjectileSpeed), and bonus Mana on hit passive.
--   5. Combo idle timeout reset (CombatConstants.Combo.ResetTimeoutSeconds) & RequiredComboSteps Rune override.
--   6. Parry Windup -> Active -> Recovery (FailLockout), Perfect window, Mana gain, ShieldGain, and Poise shatter.
--   7. Out-of-combat Mana regen delay + immediate trigger on OnEncounterClear.
--   8. Dash, i-frame dodge (WasDodged = true), cooldown timestamps, and PhaseBlink mutation via ModifyDash.
--   9. Clean passive hook disconnect on weapon swap and entity cleanup.
--  10. DamagePipeline order, HitboxService 5 shapes, AnimationTimingProvider hooks, Scroll1/2, and full CombatAPI.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local EventBus = require(ServerScriptService.Shared.EventBus)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local AnimationTimingProvider = require(script.Parent.Parent.Combat.AnimationTimingProvider)
local CombatController = require(script.Parent.Parent.Combat.CombatController)
local DamagePipeline = require(script.Parent.Parent.Combat.DamagePipeline)
local DefenseService = require(script.Parent.Parent.Combat.DefenseService)
local _HitboxService = require(script.Parent.Parent.Combat.HitboxService)
local ManaService = require(script.Parent.Parent.Combat.ManaService)
local MotionService = require(script.Parent.Parent.Combat.MotionService)
local StatusEffectService = require(script.Parent.Parent.Combat.StatusEffectService)
local WeaponComboEngine = require(script.Parent.Parent.Combat.WeaponComboEngine)

local function approxEqual(a: number, b: number, eps: number?): boolean
	return math.abs(a - b) <= (eps or 1e-4)
end

local function resetEnvironment(): ()
	CombatController:Reset()
	EntityManager:ClearAll()
	ContentRegistry:Reset()
	PresentationBus:Reset()
	Services:Reset()
end

local function setupCombatEnvironment(): (CombatTypes.CombatAPI, CombatTypes.EventBus)
	resetEnvironment()
	PresentationBus:SetRemoteBroadcastEnabled(false)
	PresentationBus:SetCaptureEnabled(true)
	ContentRegistry:Init()

	local runBus = EventBus.new()
	Services:SetRunBus(runBus)
	local api = CombatController:Init({
		BindRemote = false,
		RunBus = runBus,
	})
	return api, runBus
end

local function testStarterWeaponsAndAnyClassEquip(): ()
	setupCombatEnvironment()

	local swordDef = WeaponComboEngine:GetWeaponDef(ContentIds.Weapons.Sword)
	local staffDef = WeaponComboEngine:GetWeaponDef(ContentIds.Weapons.Staff)
	local knifeDef = WeaponComboEngine:GetWeaponDef(ContentIds.Weapons.Knife)

	assert(swordDef ~= nil, "Sword must be registered in ContentRegistry")
	assert(staffDef ~= nil, "Staff must be registered in ContentRegistry")
	assert(knifeDef ~= nil, "Knife must be registered in ContentRegistry")

	assert(swordDef.PackId == ContentIds.Packs.Base and swordDef.IsStarter == true and swordDef.Unlock.Method == "Default", "Sword starter metadata invalid")
	assert(staffDef.PackId == ContentIds.Packs.Base and staffDef.IsStarter == true and staffDef.Unlock.Method == "Default", "Staff starter metadata invalid")
	assert(knifeDef.PackId == ContentIds.Packs.Base and knifeDef.IsStarter == true and knifeDef.Unlock.Method == "Default", "Knife starter metadata invalid")

	assert(#swordDef.ComboSteps == 3, "Sword must have 3 combo steps")
	assert(#staffDef.ComboSteps == 3, "Staff must have 3 combo steps")
	assert(#knifeDef.ComboSteps == 5, "Knife must have 5 combo steps")
	assert(
		staffDef.M2Hitbox.Shape == "Projectile"
			and staffDef.M2Hitbox.ProjectileSpeed ~= nil
			and staffDef.M2Hitbox.ProjectileSpeed < 40,
		"Staff M2 must be a slow Projectile Aether Orb"
	)

	-- Any class can equip any starter weapon
	local classes = { ContentIds.Classes.AetherSpellcaster, ContentIds.Classes.RuneWhisperer }
	local starterWeapons = { ContentIds.Weapons.Sword, ContentIds.Weapons.Staff, ContentIds.Weapons.Knife }
	for classIndex, classId in ipairs(classes) do
		local player = EntityManager:CreatePlayerEntity({ UserId = 500 + classIndex }, {
			ClassId = classId,
			RaceId = ContentIds.Races.Vessel,
			StarterWeaponId = ContentIds.Weapons.Sword,
		})
		CombatController:RegisterEntity(player)
		for _, weaponId in ipairs(starterWeapons) do
			local ok, err = CombatController:EquipWeapon(player, weaponId)
			assert(ok and err == nil, string.format("Class %s must be able to equip starter weapon %s", classId, weaponId))
			assert(player.Equipped.WeaponId == weaponId, "Equipped.WeaponId must update")
		end
		CombatController:UnregisterEntity(player)
	end
end

local function testSword3HitCritAndGuardBreak(): ()
	setupCombatEnvironment()

	local player = EntityManager:CreatePlayerEntity({ UserId = 1001 }, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	}, CFrame.new(0, 0, 0))
	CombatController:RegisterEntity(player)

	local dummy = EntityManager:CreateMonsterEntity("TestDummy_Sword", {
		MaxHP = 500,
		MaxPoise = 80,
		CFrame = CFrame.new(0, 0, -4),
	})

	local critEvents = 0
	player.Bus.OnCritical:Subscribe(function(ctx: CombatTypes.ActionContext)
		critEvents += 1
		assert(ctx.IsCritical == true, "OnCritical must receive IsCritical = true")
		assert(ctx.Tags["SwordFinisherShatter"] == true, "Sword passive must tag finisher shatter")
	end)

	local t = 10.0
	local r1 = WeaponComboEngine:ExecuteM1(player, nil, t)
	assert(r1.Success and not r1.IsCritical and r1.ComboStepExecuted == 1 and player.ComboStep == 1, "Sword M1 #1 failed")
	assert(#r1.DamageResults == 1 and approxEqual(r1.DamageResults[1].FinalDamage, 18.0), "Sword M1 #1 expected 18 dmg")

	local r2 = WeaponComboEngine:ExecuteM1(player, nil, t + 0.4)
	assert(r2.Success and not r2.IsCritical and r2.ComboStepExecuted == 2 and player.ComboStep == 2, "Sword M1 #2 failed")
	assert(#r2.DamageResults == 1 and approxEqual(r2.DamageResults[1].FinalDamage, 18.0 * 1.15), "Sword M1 #2 expected 20.7 dmg")

	-- Reset dummy poise before finisher to confirm Sword finisher shatter passive breaks 80 poise
	dummy.Poise = 70
	local r3 = WeaponComboEngine:ExecuteM1(player, nil, t + 0.8)
	assert(r3.Success and r3.IsCritical and r3.ComboStepExecuted == 3 and player.ComboStep == 0, "Sword 3rd hit must trigger Critical and reset ComboStep to 0")
	assert(critEvents == 1, "OnCritical must fire once on Sword 3-hit Crit")
	assert(#r3.DamageResults == 1 and approxEqual(r3.DamageResults[1].FinalDamage, 18.0 * 2.1), "Sword Crit expected 37.8 dmg")
	assert(dummy.CombatState == "Staggered" and dummy.Poise == 0, "Sword finisher shatter passive must shatter dummy poise")

	-- Recover dummy and test Sword M2 guard-break
	DefenseService:AdvanceState(dummy, t + 2.5)
	assert(dummy.CombatState == "Idle" and dummy.Poise == 80, "Dummy should recover from stagger")
	dummy.Poise = 50
	player.Mana = 50
	local m2Intent = CombatController:HandleIntent(player, "M2", nil, t + 2.6)
	assert(m2Intent.Accepted, "Sword M2 intent should succeed")
	assert(approxEqual(player.Mana, 30), "Sword M2 must spend 20 Mana (after M2 hit mana gain check)")
	assert(dummy.CombatState == "Staggered" and dummy.Poise == 0, "Sword M2 guard-break must shatter 50 poise")
	assert((player.Cooldowns["M2"] or 0) > t + 2.6, "Sword M2 must write absolute os.clock expiration timestamp")
end

local function testKnife5HitCritLungeAndRecoveryPassive(): ()
	setupCombatEnvironment()

	local player = EntityManager:CreatePlayerEntity({ UserId = 1002 }, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Knife,
	}, CFrame.new(0, 0, 0))
	CombatController:RegisterEntity(player)

	assert(approxEqual(player.Stats:Get("RecoveryReduction"), 0.25), "Knife passive must grant +0.25 RecoveryReduction")

	local dummy = EntityManager:CreateMonsterEntity("TestDummy_Knife", {
		MaxHP = 500,
		MaxPoise = 200,
		CFrame = CFrame.new(0, 0, -4),
	})

	local t = 20.0
	for step = 1, 4 do
		local res = WeaponComboEngine:ExecuteM1(player, nil, t + step * 0.2)
		assert(
			res.Success and not res.IsCritical and res.ComboStepExecuted == step and player.ComboStep == step,
			string.format("Knife M1 step %d must not crit yet", step)
		)
		assert(res.Timing ~= nil and res.Timing.RecoverySeconds < 0.10, "Knife passive must reduce step recovery timing")
	end

	local r5 = WeaponComboEngine:ExecuteM1(player, nil, t + 1.0)
	assert(r5.Success and r5.IsCritical and r5.ComboStepExecuted == 5 and player.ComboStep == 0, "Knife 5th hit must trigger Critical and reset ComboStep to 0")
	assert(#r5.DamageResults == 1 and approxEqual(r5.DamageResults[1].FinalDamage, 11.0 * 2.8), "Knife Crit expected 30.8 dmg")

	-- Knife OnHit passive trims active Dash cooldown
	player.Cooldowns["Dash"] = (t + 1.1) + 1.0
	local trimHit = CombatController:HandleIntent(player, "M1", nil, t + 1.1)
	assert(trimHit.Accepted, "Knife M1 for cooldown trim test should succeed")
	assert(approxEqual(player.Cooldowns["Dash"], (t + 1.1) + 0.85), "Knife passive must trim active Dash cooldown on M1 hit")

	-- Knife M2 forward lunge (moves -Z by 8 studs)
	local startZ = player.CFrame.Position.Z
	local m2Forward = CombatController:HandleIntent(player, "M2", nil, t + 1.2)
	assert(m2Forward.Accepted, "Knife M2 forward lunge should succeed")
	assert(approxEqual(player.CFrame.Position.Z, startZ - 8.0), "Knife M2 lunge must move 8 studs forward")
	assert(dummy.HP < dummy.MaxHP, "Knife M2 lunge must damage target along path")

	-- Knife M2 backstep via ModifyM2 tag
	local backstepHandle = player.Bus.ModifyM2:Subscribe(function(ctx: CombatTypes.ActionContext)
		ctx.Tags["Backstep"] = true
	end)
	local afterForwardZ = player.CFrame.Position.Z
	local m2Backstep = CombatController:HandleIntent(player, "M2", nil, t + 5.0)
	assert(m2Backstep.Accepted, "Knife M2 backstep should succeed after cooldown")
	assert(approxEqual(player.CFrame.Position.Z, afterForwardZ + 8.0), "Knife M2 backstep must move 8 studs backward")
	backstepHandle:Disconnect()
end

local function testStaffRangedBoltsOrbAndBonusManaPassive(): ()
	setupCombatEnvironment()

	local player = EntityManager:CreatePlayerEntity({ UserId = 1003 }, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Staff,
	}, CFrame.new(0, 0, 0))
	CombatController:RegisterEntity(player)
	player.Mana = 10

	local rangedTarget = EntityManager:CreateMonsterEntity("TestDummy_Staff", {
		MaxHP = 500,
		MaxPoise = 50,
		CFrame = CFrame.new(0, 0, -20),
	})

	local t = 30.0
	local s1 = WeaponComboEngine:ExecuteM1(player, nil, t)
	assert(s1.Success and not s1.IsCritical and #s1.TargetsHit == 1, "Staff ranged bolt #1 must hit target at 20 studs")
	-- ManaService GainOnHit (12) + Staff passive bonus (6) = 18
	assert(approxEqual(player.Mana, 10 + CombatConstants.Mana.GainOnHit + 6), "Staff hit must grant base + passive bonus Mana")

	local s2 = WeaponComboEngine:ExecuteM1(player, nil, t + 0.3)
	assert(s2.Success and not s2.IsCritical and player.ComboStep == 2, "Staff bolt #2 failed")

	local s3 = WeaponComboEngine:ExecuteM1(player, nil, t + 0.6)
	assert(s3.Success and s3.IsCritical and player.ComboStep == 0, "Staff 3rd hit must trigger Critical")

	-- Staff M2 slow high-shatter Aether Orb
	rangedTarget.Poise = 45
	local m2Res = CombatController:HandleIntent(player, "M2", nil, t + 1.0)
	assert(m2Res.Accepted, "Staff M2 Aether Orb must succeed")
	assert(rangedTarget.CombatState == "Staggered" and rangedTarget.Poise == 0, "Staff M2 Aether Orb must shatter 45 poise")
end

local function testComboIdleTimeoutAndRuneRequiredStepsOverride(): ()
	setupCombatEnvironment()

	local player = EntityManager:CreatePlayerEntity({ UserId = 1004 }, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	})
	CombatController:RegisterEntity(player)

	local t = 100.0
	local a1 = WeaponComboEngine:ExecuteM1(player, nil, t)
	assert(a1.Success and player.ComboStep == 1, "Step 1 failed")

	local a2 = WeaponComboEngine:ExecuteM1(player, nil, t + 1.0)
	assert(a2.Success and player.ComboStep == 2, "Step 2 within timeout must advance to ComboStep 2")

	-- Wait longer than CombatConstants.Combo.ResetTimeoutSeconds (1.5s)
	local afterTimeout = t + 1.0 + CombatConstants.Combo.ResetTimeoutSeconds + 0.05
	local a3 = WeaponComboEngine:ExecuteM1(player, nil, afterTimeout)
	assert(
		a3.Success and not a3.IsCritical and a3.ComboStepExecuted == 1 and player.ComboStep == 1,
		"Combo must reset to step 1 after ResetTimeoutSeconds idle timeout"
	)

	-- Swap to Knife (5-step chain) and mutate RequiredComboSteps -> 3 via Spirit override on ModifyM1
	CombatController:EquipWeapon(player, ContentIds.Weapons.Knife)
	local spiritHandle = player.Bus.ModifyM1:Subscribe(function(ctx: CombatTypes.ActionContext)
		ctx.RequiredComboSteps = 3
	end, 100, true)

	local k1 = WeaponComboEngine:ExecuteM1(player, nil, afterTimeout + 0.2)
	local k2 = WeaponComboEngine:ExecuteM1(player, nil, afterTimeout + 0.4)
	local k3 = WeaponComboEngine:ExecuteM1(player, nil, afterTimeout + 0.6)
	assert(not k1.IsCritical and not k2.IsCritical, "Steps 1-2 with RequiredComboSteps=3 must not crit")
	assert(k3.Success and k3.IsCritical and player.ComboStep == 0, "Step 3 with RequiredComboSteps=3 must crit and reset ComboStep")

	spiritHandle:Disconnect()
end

local function testParryStateMachineManaGainAndPoiseFeedback(): ()
	setupCombatEnvironment()

	local defender = EntityManager:CreatePlayerEntity({ UserId = 1005 }, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	}, CFrame.new(0, 0, 0))
	CombatController:RegisterEntity(defender)

	local attacker = EntityManager:CreateMonsterEntity("TestAttacker_Parry", {
		MaxHP = 200,
		MaxPoise = 50,
		CFrame = CFrame.new(0, 0, -4),
	})

	-- 1. Verify Windup -> Active -> Recovery (FailLockoutSeconds)
	local t0 = 200.0
	local failCount = 0
	local failHandle = defender.Bus.OnParryFail:Subscribe(function(_ctx: CombatTypes.ParryContext)
		failCount += 1
	end)

	local startRes = CombatController:HandleIntent(defender, "Parry", { WindupSeconds = 0.05 }, t0)
	assert(startRes.Accepted, "Parry with windup should start")
	assert(DefenseService:GetParryPhase(defender, t0 + 0.02) == "Windup", "Should be in Windup before 0.05s")

	-- Attack landing during Windup must NOT be parried
	local earlyHit = DamagePipeline:ApplyDamage({
		Source = attacker,
		Target = defender,
		Amount = 10,
		DamageType = "Physical",
		PoiseDamage = 5,
		IsCritical = false,
		CanParry = true,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "M1",
		SourceId = attacker.ContentId,
		Presentation = { AnimKey = "Monster_Hit" },
		Tags = {},
	}, t0 + 0.02)
	assert(not earlyHit.WasParried and earlyHit.Applied, "Attack during Parry Windup must not be parried")

	assert(DefenseService:GetParryPhase(defender, t0 + 0.06) == "Active", "Should enter Active after windup")

	-- Advance past Active window (0.05 + 0.25 = 0.30) with no hit -> Recovery & OnParryFail
	assert(DefenseService:GetParryPhase(defender, t0 + 0.31) == "Recovery", "Expired Parry must enter Recovery lockout")
	assert(failCount == 1, "OnParryFail must emit once when Parry window expires without blocking a hit")

	local lockedM1 = CombatController:HandleIntent(defender, "M1", nil, t0 + 0.40)
	assert(not lockedM1.Accepted and lockedM1.Reason == "ParryFailLockout", "Entity must be locked out during FailLockoutSeconds")

	-- Advance past FailLockoutSeconds (0.30 + 0.35 = 0.65)
	assert(DefenseService:GetParryPhase(defender, t0 + 0.66) == "None", "Parry must return to None after FailLockoutSeconds")
	assert(defender.CombatState == "Idle", "CombatState must return to Idle after Recovery")
	failHandle:Disconnect()

	-- 2. Verify Parry block + Perfect window + Mana gain + ShieldGain + Poise shatter
	defender.HP = defender.MaxHP
	defender.Mana = 30
	defender.Shield = 0
	attacker.Poise = 50
	attacker.CombatState = "Idle"

	local modParryHandle = defender.Bus.ModifyParry:Subscribe(function(ctx: CombatTypes.ParryContext)
		ctx.ShieldGain += 25
		ctx.ReflectPoiseDamage += 15
	end)

	local parrySuccessCount = 0
	local observedPerfect = false
	local successHandle = defender.Bus.OnParrySuccess:Subscribe(function(ctx: CombatTypes.ParryContext)
		parrySuccessCount += 1
		observedPerfect = ctx.IsPerfect
	end)

	local t1 = 210.0
	local parryOk = CombatController:HandleIntent(defender, "Parry", nil, t1)
	assert(parryOk.Accepted, "Parry should activate after cooldown")

	-- Incoming parryable attack inside PerfectWindowSeconds (0.12s)
	local blockedResult = DamagePipeline:ApplyDamage({
		Source = attacker,
		Target = defender,
		Amount = 45,
		DamageType = "Physical",
		PoiseDamage = 25,
		IsCritical = false,
		CanParry = true,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "M1",
		SourceId = attacker.ContentId,
		Presentation = { AnimKey = "Monster_Heavy" },
		Tags = {},
	}, t1 + 0.05)

	assert(blockedResult.WasParried and not blockedResult.Applied, "Incoming parryable damage must be negated with WasParried = true")
	assert(defender.HP == defender.MaxHP, "Parried attack must deal 0 HP damage")
	assert(parrySuccessCount == 1 and observedPerfect, "OnParrySuccess must fire with IsPerfect = true inside PerfectWindowSeconds")
	assert(
		approxEqual(defender.Mana, 30 + CombatConstants.Mana.GainOnParry),
		string.format("Parry must grant exactly GainOnParry (%d) without double-counting, got %s", CombatConstants.Mana.GainOnParry, tostring(defender.Mana))
	)
	assert(approxEqual(defender.Shield, 25), "ModifyParry ShieldGain must be granted on Parry success")
	assert(attacker.Poise == 0 and attacker.CombatState == "Staggered", "Parry reflect poise damage must shatter attacker poise")

	modParryHandle:Disconnect()
	successHandle:Disconnect()
end

local function testOocManaRegenDelayAndEncounterClear(): ()
	local _, runBus = setupCombatEnvironment()

	local player = EntityManager:CreatePlayerEntity({ UserId = 1006 }, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Staff,
	})
	CombatController:RegisterEntity(player)

	local t0 = 300.0
	player.Mana = 20
	ManaService:MarkInCombat(player, t0)

	-- Before OocRegenDelaySeconds (4.0s): no regen
	CombatController:Tick(1.0, t0 + 3.0)
	assert(approxEqual(player.Mana, 20), "Mana must not OOC-regen before OocRegenDelaySeconds")

	-- At OocRegenDelaySeconds (4.0s): regens OocRegenPerSecond * dt (15.0 * 1.0 = 15.0)
	CombatController:Tick(1.0, t0 + CombatConstants.Mana.OocRegenDelaySeconds)
	assert(
		approxEqual(player.Mana, 20 + CombatConstants.Mana.OocRegenPerSecond),
		"Mana must regen at OocRegenPerSecond after OocRegenDelaySeconds"
	)

	-- Re-enter combat and verify OnEncounterClear triggers immediate OOC regen without waiting 4s
	local t1 = 320.0
	ManaService:MarkInCombat(player, t1)
	CombatController:Tick(1.0, t1 + 0.5)
	assert(approxEqual(player.Mana, 35), "Mana must not regen immediately after re-entering combat")

	runBus.OnEncounterClear:Emit({
		EncounterId = "Enc_1",
		ActId = ContentIds.Acts.Act1_Forest,
		NodeId = "Node_1",
		PlaceType = "Combat",
		ParticipantUserIds = { 1006 },
	})

	CombatController:Tick(2.0, t1 + 0.5)
	assert(
		approxEqual(player.Mana, 35 + CombatConstants.Mana.OocRegenPerSecond * 2.0),
		"OnEncounterClear must immediately enable OOC Mana regen"
	)

	-- Entering a safe Campfire node must NOT cancel immediate OOC Mana regen
	runBus.OnEncounterStart:Emit({
		EncounterId = "Campfire_1",
		ActId = ContentIds.Acts.Act1_Forest,
		NodeId = "Node_Campfire_1",
		PlaceType = "Campfire",
		ParticipantUserIds = { 1006 },
	})
	CombatController:Tick(1.0, t1 + 1.0)
	assert(
		approxEqual(player.Mana, 65 + CombatConstants.Mana.OocRegenPerSecond),
		"Entering a Campfire node must preserve immediate OOC Mana regen"
	)

	-- Subsequent combat action cancels immediate OOC override
	ManaService:MarkInCombat(player, t1 + 2.0)
	CombatController:Tick(1.0, t1 + 3.0)
	assert(approxEqual(player.Mana, 80), "New combat activity must cancel OnEncounterClear immediate OOC regen")
end

local function testDashAndPhaseBlinkMutation(): ()
	setupCombatEnvironment()

	local player = EntityManager:CreatePlayerEntity({ UserId = 1007 }, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	}, CFrame.new(0, 0, 0))
	CombatController:RegisterEntity(player)

	local attacker = EntityManager:CreateMonsterEntity("TestAttacker_Dash", {
		MaxHP = 100,
		CFrame = CFrame.new(0, 0, -2),
	})

	local dashStartCount = 0
	local dashEndCount = 0
	player.Bus.OnDashStart:Subscribe(function(_ctx: CombatTypes.DashContext)
		dashStartCount += 1
	end)
	player.Bus.OnDashEnd:Subscribe(function(_ctx: CombatTypes.DashContext)
		dashEndCount += 1
	end)

	-- 1. Standard Dash
	local t0 = 400.0
	local dashRes = CombatController:HandleIntent(player, "Dash", { Direction = Vector3.new(0, 0, -1) }, t0)
	assert(dashRes.Accepted, "Standard Dash must succeed")
	assert(dashStartCount == 1 and dashEndCount == 0, "Standard Dash must emit OnDashStart and stay active during i-frames")
	assert(approxEqual(player.CFrame.Position.Z, -CombatConstants.Dash.Distance), "Standard Dash must displace by Dash.Distance")
	assert(
		approxEqual(player.Cooldowns["Dash"], t0 + CombatConstants.Dash.CooldownSeconds),
		"Dash cooldown must be stored as absolute os.clock timestamp"
	)

	-- Incoming attack during Dash i-frames -> WasDodged = true
	assert(DefenseService:IsInvulnerable(player, t0 + 0.10), "Entity must be invulnerable during Dash IFrameSeconds")
	local dodgedResult = DamagePipeline:ApplyDamage({
		Source = attacker,
		Target = player,
		Amount = 40,
		DamageType = "Physical",
		PoiseDamage = 20,
		IsCritical = false,
		CanParry = true,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "M1",
		SourceId = attacker.ContentId,
		Presentation = { AnimKey = "Monster_Slash" },
		Tags = {},
	}, t0 + 0.10)
	assert(dodgedResult.WasDodged == true and not dodgedResult.Applied, "Attack during Dash i-frames must return WasDodged = true")
	assert(player.HP == player.MaxHP, "Dodged attack must deal 0 damage")

	-- Advance past i-frames -> OnDashEnd fires and i-frames end
	DefenseService:AdvanceState(player, t0 + CombatConstants.Dash.IFrameSeconds + 0.05)
	assert(dashEndCount == 1, "OnDashEnd must emit when Dash completes")
	assert(not DefenseService:IsInvulnerable(player, t0 + CombatConstants.Dash.IFrameSeconds + 0.05), "I-frames must expire")
	assert(player.CombatState == "Idle", "CombatState must return to Idle after Dash")

	-- 2. PhaseBlink mutation via ModifyDash (zero Rune ID hardcoding)
	local blinkHandle = player.Bus.ModifyDash:Subscribe(function(ctx: CombatTypes.DashContext)
		ctx.DashMode = "PhaseBlink"
		ctx.IsBlink = true
		ctx.Distance = 24
		ctx.IFrameSeconds = 0.30
		ctx.Presentation.VfxKey = "PhaseBlink_Flash"
	end)

	PresentationBus:ClearCaptured()
	local t1 = 405.0
	local beforeBlinkZ = player.CFrame.Position.Z
	local blinkRes = CombatController:HandleIntent(player, "Dash", { Direction = Vector3.new(0, 0, -1) }, t1)
	assert(blinkRes.Accepted, "PhaseBlink Dash must succeed after cooldown")
	local blinkCtx = blinkRes.Data :: CombatTypes.DashContext
	assert(blinkCtx.DashMode == "PhaseBlink" and blinkCtx.IsBlink == true, "ModifyDash must mutate DashMode to PhaseBlink")
	assert(approxEqual(player.CFrame.Position.Z, beforeBlinkZ - 24), "PhaseBlink must displace by mutated Distance (24)")
	assert(dashStartCount == 2 and dashEndCount == 2, "PhaseBlink must emit both OnDashStart and OnDashEnd")
	assert(DefenseService:IsInvulnerable(player, t1 + 0.15), "PhaseBlink must still grant mutated IFrameSeconds")

	local sawBlinkPresentation = false
	for _, ev in ipairs(PresentationBus:GetCaptured()) do
		if ev.EventType == "DashStart" and ev.Payload.DashMode == "PhaseBlink" and ev.Payload.VfxKey == "PhaseBlink_Flash" then
			sawBlinkPresentation = true
			break
		end
	end
	assert(sawBlinkPresentation, "PresentationBus must capture PhaseBlink DashStart string keys")
	blinkHandle:Disconnect()
end

local function testCleanPassiveDisconnectOnWeaponSwap(): ()
	setupCombatEnvironment()

	local player = EntityManager:CreatePlayerEntity({ UserId = 1008 }, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Knife,
	})
	CombatController:RegisterEntity(player)

	-- Knife binds: RecoveryReduction stat handle + ModifyM1 + OnHit
	assert(WeaponComboEngine:GetBoundHandleCount(player) == 3, "Knife should bind 3 handles")
	assert(player.Bus.ModifyM1:Count() == 1, "Knife must bind 1 ModifyM1 listener")
	assert(player.Bus.OnHit:Count() == 2, "Expected ManaService + Knife OnHit listeners")
	assert(approxEqual(player.Stats:Get("RecoveryReduction"), 0.25), "Knife must apply RecoveryReduction stat mod")

	-- Swap Knife -> Sword: all Knife hooks & stat mods must cleanly disconnect
	local okSword = CombatController:EquipWeapon(player, ContentIds.Weapons.Sword)
	assert(okSword, "Swap to Sword must succeed")
	assert(WeaponComboEngine:GetBoundHandleCount(player) == 2, "Sword should bind 2 handles")
	assert(player.Bus.ModifyM1:Count() == 0, "Knife ModifyM1 listener must disconnect on swap to Sword")
	assert(player.Bus.OnHit:Count() == 1, "Knife OnHit listener must disconnect (only ManaService remains)")
	assert(approxEqual(player.Stats:Get("RecoveryReduction"), 0), "Knife RecoveryReduction stat mod must be removed on swap")
	assert(player.Bus.ModifyCritical:Count() == 1 and player.Bus.ModifyDamageOutgoing:Count() == 1, "Sword passive listeners must be active")

	-- Swap Sword -> Staff: all Sword hooks must cleanly disconnect
	local okStaff = CombatController:EquipWeapon(player, ContentIds.Weapons.Staff)
	assert(okStaff, "Swap to Staff must succeed")
	assert(WeaponComboEngine:GetBoundHandleCount(player) == 1, "Staff should bind 1 handle")
	assert(player.Bus.ModifyCritical:Count() == 0 and player.Bus.ModifyDamageOutgoing:Count() == 0, "Sword listeners must disconnect on swap to Staff")
	assert(player.Bus.OnHit:Count() == 2, "Staff OnHit listener + ManaService must be active")

	-- Unregister entity cleans up all weapon & mana listeners
	CombatController:UnregisterEntity(player)
	assert(WeaponComboEngine:GetBoundHandleCount(player) == 0, "UnregisterEntity must disconnect weapon handles")
	assert(player.Bus.OnHit:Count() == 0, "UnregisterEntity must disconnect all OnHit listeners")
end

local function testDamagePipelineHitboxesScrollsAndCombatAPI(): ()
	local api = setupCombatEnvironment()

	local t0 = 500.0
	local fakeNow = t0
	CombatController:SetClock(function(): number
		return fakeNow
	end)

	local hero = EntityManager:CreatePlayerEntity({ UserId = 1009 }, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	}, CFrame.new(0, 0, 0))
	local ally = EntityManager:CreatePlayerEntity({ UserId = 1010 }, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Knife,
	}, CFrame.new(0, 0, -3))
	local enemyNear = EntityManager:CreateMonsterEntity("Enemy_Near", {
		Id = "Enemy_Near",
		MaxHP = 100,
		MaxPoise = 100,
		CFrame = CFrame.new(0, 0, -5),
	})
	local enemyFar = EntityManager:CreateMonsterEntity("Enemy_Far", {
		Id = "Enemy_Far",
		MaxHP = 100,
		MaxPoise = 100,
		CFrame = CFrame.new(0, 0, -10),
	})
	CombatController:RegisterEntity(hero)

	-- 1. HitboxService 5 shapes + team filter + IncludeAllies + MaxTargets + deterministic order
	local sphereHits = api:QueryHitbox(hero, { Shape = "Sphere", Radius = 12 })
	assert(#sphereHits == 2 and sphereHits[1] == enemyNear and sphereHits[2] == enemyFar, "Sphere query must exclude ally and sort by distance")

	local sphereWithAllies = api:QueryHitbox(hero, { Shape = "Sphere", Radius = 6, IncludeAllies = true })
	assert(#sphereWithAllies == 2 and sphereWithAllies[1] == ally and sphereWithAllies[2] == enemyNear, "IncludeAllies must include closer ally first")

	local boxHits = api:QueryHitbox(hero, { Shape = "Box", Size = Vector3.new(4, 4, 6), Offset = CFrame.new(0, 0, -5), MaxTargets = 1 })
	assert(#boxHits == 1 and boxHits[1] == enemyNear, "Box query with Offset and MaxTargets must return closest enemy")

	local coneHits = api:QueryHitbox(hero, { Shape = "Cone", Range = 12, AngleDegrees = 60 })
	assert(#coneHits == 2, "Cone query forward should hit both enemies")

	local capsuleHits = api:QueryHitbox(hero, { Shape = "Capsule", Range = 6, Radius = 1.5 })
	assert(#capsuleHits == 1 and capsuleHits[1] == enemyNear, "Capsule query should hit only near enemy")

	local projHits = api:QueryHitbox(hero, { Shape = "Projectile", Range = 12, Radius = 1.0, MaxTargets = 1 })
	assert(#projHits == 1 and projHits[1] == enemyNear, "Projectile query with MaxTargets=1 must hit nearest enemy")

	-- 2. CombatAPI: AddShield with expiry, Heal + overheal, CDR, TrimCooldowns, ApplyTempStatMod
	api:AddShield(enemyNear, 10) -- permanent
	api:AddShield(enemyNear, 20, 3.0) -- expires at t0 + 3.0
	assert(approxEqual(enemyNear.Shield, 30), "Shield should sum permanent + timed")

	-- DamagePipeline: Outgoing -> Incoming -> ShieldBreak + Overflow -> OnHit/OnTakeDamage
	local orderLog: { string } = {}
	local outHandle = hero.Bus.ModifyDamageOutgoing:Subscribe(function(pkt: CombatTypes.DamagePacket)
		table.insert(orderLog, "Outgoing")
		pkt.Amount += 10
	end)
	local inHandle = enemyNear.Bus.ModifyDamageIncoming:Subscribe(function(pkt: CombatTypes.DamagePacket)
		table.insert(orderLog, "Incoming")
		pkt.Amount *= 1.5
	end)
	local observedOverflow = -1
	local breakHandle = enemyNear.Bus.OnShieldBreak:Subscribe(function(ev: CombatTypes.ShieldBreakEvent)
		table.insert(orderLog, "ShieldBreak")
		observedOverflow = ev.OverflowDamage
	end)
	local hitHandle = hero.Bus.OnHit:Subscribe(function(_ev: CombatTypes.HitEvent)
		table.insert(orderLog, "OnHit")
	end)
	local takeHandle = enemyNear.Bus.OnTakeDamage:Subscribe(function(_ev: CombatTypes.TakeDamageEvent)
		table.insert(orderLog, "OnTakeDamage")
	end)

	-- Base 20 -> Outgoing (+10=30) -> Incoming (*1.5=45) -> Shield absorbs 30 (breaks with 15 overflow) -> 15 HP damage
	local dmgRes = api:ApplyDamage({
		Source = hero,
		Target = enemyNear,
		Amount = 20,
		DamageType = "Physical",
		PoiseDamage = 10,
		IsCritical = false,
		CanParry = false,
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "M1",
		SourceId = ContentIds.Weapons.Sword,
		Presentation = { AnimKey = "Test_Hit" },
		Tags = {},
	})
	assert(dmgRes.Applied and approxEqual(dmgRes.FinalDamage, 45), "FinalDamage expected 45")
	assert(approxEqual(dmgRes.ShieldAbsorbed, 30) and dmgRes.ShieldBroken and approxEqual(observedOverflow, 15), "ShieldBreak overflow must be 15")
	assert(approxEqual(dmgRes.HpDamage, 15) and approxEqual(enemyNear.HP, 85), "HP must drop to 85")
	assert(
		orderLog[1] == "Outgoing"
			and orderLog[2] == "Incoming"
			and orderLog[3] == "ShieldBreak"
			and orderLog[4] == "OnHit"
			and orderLog[5] == "OnTakeDamage",
		"DamagePipeline resolution order mismatch"
	)

	outHandle:Disconnect()
	inHandle:Disconnect()
	breakHandle:Disconnect()
	hitHandle:Disconnect()
	takeHandle:Disconnect()

	-- Timed shield expiry check
	api:AddShield(enemyNear, 25, 2.0)
	assert(approxEqual(enemyNear.Shield, 25), "Timed shield should add 25")
	fakeNow = t0 + 2.5
	DefenseService:PruneExpiredShields(enemyNear, fakeNow)
	assert(approxEqual(enemyNear.Shield, 0), "Timed shield must expire after duration")

	-- Heal + overheal
	local healed, overheal = api:Heal(enemyNear, 25)
	assert(approxEqual(healed, 15) and approxEqual(overheal, 10) and approxEqual(enemyNear.HP, 100), "Heal must return (healed=15, overheal=10)")

	-- Lethal damage -> Dead + OnKill on killer & victim
	local killerKillCount = 0
	local victimKillCount = 0
	hero.Bus.OnKill:Subscribe(function(ev: CombatTypes.KillEvent)
		if ev.Victim == enemyNear then
			killerKillCount += 1
		end
	end)
	enemyNear.Bus.OnKill:Subscribe(function(ev: CombatTypes.KillEvent)
		if ev.Killer == hero then
			victimKillCount += 1
		end
	end)

	local killRes = api:ApplyDamage({
		Source = hero,
		Target = enemyNear,
		Amount = 999,
		DamageType = "True",
		PoiseDamage = 0,
		IsCritical = false,
		CanParry = false,
		IgnoreShield = true,
		Cancelled = false,
		ActionKind = "Test",
		SourceId = nil,
		Presentation = { AnimKey = "Execute" },
		Tags = {},
	})
	assert(killRes.TargetKilled and enemyNear.CombatState == "Dead" and enemyNear.HP == 0, "Lethal hit must mark entity Dead")
	assert(killerKillCount == 1 and victimKillCount == 1, "OnKill must fire on both killer and victim buses")

	-- CDR, Scroll fallback, Scroll: prefix TrimCooldowns, ApplyTempStatMod, and custom ScrollHandler
	api:SetCooldownReduction(hero, 0.25)
	assert(approxEqual(hero.CooldownReduction, 0.25), "SetCooldownReduction must sync Entity.CooldownReduction")

	local testScroll: ContentTypes.ScrollDef = {
		Id = "Test_AetherSpark",
		PackId = ContentIds.Packs.Base,
		Name = "Aether Spark",
		Description = "Test scroll",
		Unlock = { Method = "Default" },
		Element = "Neutral",
		Rarity = "Common",
		ClassPool = { ContentIds.Classes.AetherSpellcaster },
		ManaCost = 15,
		Cooldown = 8.0,
		BasePower = 30,
	}
	ContentRegistry:Register("Scrolls", testScroll)
	hero.Equipped.ScrollIds = { "Test_AetherSpark" }
	hero.Mana = 100

	local scrollCastFired = false
	hero.Bus.OnScrollCast:Subscribe(function(ctx: CombatTypes.ScrollCastContext)
		scrollCastFired = (ctx.ScrollId == "Test_AetherSpark" and ctx.SlotIndex == 1)
	end)

	local scrollRes = CombatController:HandleIntent(hero, "Scroll1", nil, fakeNow)
	assert(scrollRes.Accepted and scrollCastFired, "Scroll1 fallback must cast registered scroll")
	assert(approxEqual(hero.Mana, 85), "Scroll1 must spend ManaCost")
	-- Cooldown = 8.0 * (1 - 0.25) = 6.0
	assert(approxEqual(hero.Cooldowns["Scroll:Test_AetherSpark"], fakeNow + 6.0), "Scroll cooldown must use Scroll: prefix and CDR")

	hero.Cooldowns["Dash"] = fakeNow + 5.0
	api:TrimCooldowns(hero, "Scroll:", 4.0)
	assert(approxEqual(hero.Cooldowns["Scroll:Test_AetherSpark"], fakeNow + 2.0), "TrimCooldowns with Scroll: prefix must trim scroll cooldown")
	assert(approxEqual(hero.Cooldowns["Dash"], fakeNow + 5.0), "TrimCooldowns with Scroll: prefix must leave Dash untouched")

	-- Custom SetScrollHandler hook: respects DefenseService action gating and updates LastCombatTime
	local customHandlerSlot = 0
	local customHandlerCalls = 0
	CombatController:SetScrollHandler(function(_e: CombatTypes.Entity, slot: number, _p: CombatController.CombatIntentPayload?, _now: number)
		customHandlerCalls += 1
		customHandlerSlot = slot
		return true, nil, nil
	end)

	-- Staggered entity must be blocked before custom ScrollHandler executes
	hero.CombatState = "Staggered"
	local blockedScrollRes = CombatController:HandleIntent(hero, "Scroll2", nil, fakeNow)
	assert(
		not blockedScrollRes.Accepted and blockedScrollRes.Reason == "Staggered" and customHandlerCalls == 0,
		"Scroll1/Scroll2 with custom handler must enforce DefenseService:CanPerformAction"
	)
	hero.CombatState = "Idle"

	hero.LastCombatTime = 0
	local customScrollRes = CombatController:HandleIntent(hero, "Scroll2", nil, fakeNow)
	assert(customScrollRes.Accepted and customHandlerSlot == 2 and customHandlerCalls == 1, "SetScrollHandler must intercept Scroll1/Scroll2")
	assert(approxEqual(hero.LastCombatTime, fakeNow), "Successful custom scroll cast must update LastCombatTime")
	CombatController:SetScrollHandler(nil)

	-- ApplyTempStatMod
	local baseAtk = hero.Stats:Get("AttackPower", fakeNow)
	local modId = api:ApplyTempStatMod(hero, {
		Stat = "AttackPower",
		Layer = "Flat",
		Value = 15,
		Duration = 5.0,
		Source = "TestBuff",
	})
	assert(modId ~= "" and approxEqual(hero.Stats:Get("AttackPower", fakeNow), baseAtk + 15), "ApplyTempStatMod must apply immediately")
	assert(approxEqual(hero.Stats:Get("AttackPower", fakeNow + 5.1), baseAtk), "ApplyTempStatMod must expire after Duration")

	-- AnimationTimingProvider override + custom provider
	AnimationTimingProvider:RegisterOverride("Sword_M1_1", {
		WindupSeconds = 0.09,
		ActiveSeconds = 0.11,
		RecoverySeconds = 0.15,
	})
	local swordDef = WeaponComboEngine:GetWeaponDef(ContentIds.Weapons.Sword) :: ContentTypes.WeaponDef
	local overridden = AnimationTimingProvider:GetStepTiming(swordDef.ComboSteps[1])
	assert(overridden.Source == "KeyOverride" and approxEqual(overridden.TotalSeconds, 0.35), "AnimationTimingProvider override must apply")

	AnimationTimingProvider:SetProvider(function(_animKey: string?, _stepDef: CombatTypes.ComboStepDef?)
		return {
			WindupSeconds = 0.05,
			ActiveSeconds = 0.05,
			RecoverySeconds = 0.10,
		}
	end)
	local provided = AnimationTimingProvider:GetStepTiming(swordDef.ComboSteps[1])
	assert(provided.Source == "CustomProvider" and approxEqual(provided.TotalSeconds, 0.20), "AnimationTimingProvider custom provider must take precedence")
	AnimationTimingProvider:Reset()
end

local function testLateDashCancelAndExplicitFacingLunge(): ()
	setupCombatEnvironment()

	local player = EntityManager:CreatePlayerEntity({ UserId = 1015 }, {
		ClassId = ContentIds.Classes.RuneWhisperer,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	}, CFrame.new(0, 0, 0))
	CombatController:RegisterEntity(player)

	local cancelRatio = DefenseService:GetDashCancelRatio()
	assert(approxEqual(cancelRatio, 0.50), "Default DASH_ATTACK_CANCEL_RATIO must be 0.50")

	local dashDuration = CombatConstants.Dash.IFrameSeconds
	local t0 = 600.0
	local dashRes = CombatController:HandleIntent(player, "Dash", { Direction = Vector3.new(0, 0, -1) }, t0)
	assert(dashRes.Accepted and player.CombatState == "Dashing", "Dash must enter Dashing state")

	-- Early dash (< 50%) must still reject immediate M1 / M2Start (preserving early-dash guard assertions),
	-- while buffering the latest intent to auto-fire once Tick crosses >= 50%.
	local earlyTime = t0 + dashDuration * 0.35
	local earlyM1 = CombatController:HandleIntent(player, "M1", { Direction = Vector3.new(1, 0, 0) }, earlyTime)
	assert(not earlyM1.Accepted and earlyM1.Reason == "Dashing", "Early dash (<50%) must block immediate M1")
	local earlyM2Start = CombatController:HandleIntent(player, "M2Start", { Direction = Vector3.new(1, 0, 0) }, earlyTime)
	assert(not earlyM2Start.Accepted and earlyM2Start.Reason == "Dashing", "Early dash (<50%) must block immediate M2Start")
	assert(player.CombatState == "Dashing", "Blocked early-dash attack must keep entity in Dashing state")

	-- Replace buffered intent with an M1 aimed +X so Tick >= 50% auto-cancels dash and executes buffered M1.
	local bufferedDir = Vector3.new(1, 0, 0)
	local comboBefore = player.ComboStep
	local bufferedM1 = CombatController:HandleIntent(player, "M1", { Direction = bufferedDir }, t0 + dashDuration * 0.40)
	assert(not bufferedM1.Accepted and bufferedM1.Reason == "Dashing", "Early dash (<50%) M1 must reject immediately and buffer")
	-- Tick before 50%: must NOT fire yet.
	CombatController:Tick(0.016, t0 + dashDuration * 0.45)
	assert(player.CombatState == "Dashing", "Buffered M1 must not cancel dash before 50%")
	assert(player.ComboStep == comboBefore, "Buffered M1 must not execute before 50%")
	-- Tick past 50%: must auto-cancel dash and immediately execute buffered M1.
	CombatController:Tick(0.016, t0 + dashDuration * 0.52)
	assert(player.CombatState ~= "Dashing", "Tick past 50% must auto-cancel dash for buffered M1")
	assert(player.ComboStep == comboBefore + 1, "Tick past 50% must execute buffered M1")
	assert(player.CFrame.LookVector:Dot(bufferedDir) > 0.99, "Buffered M1 must snap facing to buffered XZ direction")

	-- Clear buffered intent when player parries during dash wait (or becomes stunned/dead).
	local tBufClear = 602.0
	player.CombatState = "Idle"
	player.ComboStep = 0
	player.LastAttackTime = 0
	local dashResClear = CombatController:HandleIntent(player, "Dash", { Direction = Vector3.new(0, 0, -1) }, tBufClear)
	assert(dashResClear.Accepted and player.CombatState == "Dashing", "Dash for buffer-clear test must succeed")
	local earlyBufM1 = CombatController:HandleIntent(player, "M1", { Direction = Vector3.new(0, 0, 1) }, tBufClear + dashDuration * 0.25)
	assert(not earlyBufM1.Accepted and earlyBufM1.Reason == "Dashing", "Early M1 must buffer before parry/stun clear")
	StatusEffectService:ApplyStatus(player, "Stun", 0.5, nil, tBufClear + dashDuration * 0.30)
	CombatController:Tick(0.016, tBufClear + dashDuration * 0.55)
	assert(player.ComboStep == 0, "Stunned entity must clear buffered dash intent and not auto-fire M1")
	StatusEffectService:ClearEntity(player.Id)
	player.CombatState = "Idle"
	player.Cooldowns["Dash"] = 0

	-- Late dash (>= 50%) cancels immediately on the same tick into M1 without leaving Dashing stuck
	local tLate = 603.5
	local dashResLate = CombatController:HandleIntent(player, "Dash", { Direction = Vector3.new(0, 0, -1) }, tLate)
	assert(dashResLate.Accepted and player.CombatState == "Dashing", "Late-cancel dash must enter Dashing state")
	local lateTime = tLate + dashDuration * 0.52
	local lateM1 = CombatController:HandleIntent(player, "M1", { Direction = Vector3.new(1, 0, 0) }, lateTime)
	assert(lateM1.Accepted, "Late dash (>=50%) must cancel immediately into M1")
	assert(player.CombatState ~= "Dashing", "Late-dash M1 cancel must not leave Dashing stuck")
	assert(player.CFrame.LookVector:Dot(Vector3.new(1, 0, 0)) > 0.99, "Late-dash M1 must snap facing to explicit validated XZ direction")

	-- Late dash (>= 50%) cancels immediately on the same tick into M2Start without leaving Dashing stuck
	local t1 = 605.0
	local dashRes2 = CombatController:HandleIntent(player, "Dash", { Direction = Vector3.new(0, 0, -1) }, t1)
	assert(dashRes2.Accepted and player.CombatState == "Dashing", "Second Dash must enter Dashing state")
	local lateTime2 = t1 + dashDuration * 0.55
	local lateM2Start = CombatController:HandleIntent(player, "M2Start", { Direction = Vector3.new(0, 0, 1) }, lateTime2)
	assert(lateM2Start.Accepted, "Late dash (>=50%) must cancel immediately into M2Start")
	assert(player.CombatState ~= "Dashing", "Late-dash M2Start cancel must not leave Dashing stuck")
	assert(player.CFrame.LookVector:Dot(Vector3.new(0, 0, 1)) > 0.99, "Late-dash M2Start must snap facing to explicit validated XZ direction")
	WeaponComboEngine:CancelCharge(player, "TestCleanup", lateTime2)

	-- Verify live-adapter M1 lunge uses explicit validated XZ facing vector rather than stale root facing
	local capturedLungeDir: Vector3? = nil
	local mockMotionAdapter: MotionService.LiveMotionAdapter = {
		GetCFrame = function(_self: MotionService.LiveMotionAdapter, e: CombatTypes.Entity): CFrame?
			return e.CFrame
		end,
		SafeMove = function(_self: MotionService.LiveMotionAdapter, _e: CombatTypes.Entity, target: CFrame, _opts: CombatTypes.SafeMoveOpts?): (boolean, CFrame)
			return true, target
		end,
		ApplyImpulse = function(_self: MotionService.LiveMotionAdapter, _e: CombatTypes.Entity, _vel: Vector3, _dur: number): boolean
			return true
		end,
		StartLunge = function(
			_self: MotionService.LiveMotionAdapter,
			_e: CombatTypes.Entity,
			dirXZ: Vector3,
			_dist: number,
			_dur: number
		): boolean
			capturedLungeDir = dirXZ
			return true
		end,
		StartLift = function(_self: MotionService.LiveMotionAdapter, _e: CombatTypes.Entity, _h: number, _d: number): boolean
			return true
		end,
		ReleaseLift = function(_self: MotionService.LiveMotionAdapter, _e: CombatTypes.Entity, _slam: boolean): boolean
			return false
		end,
		ClearEntity = function(_self: MotionService.LiveMotionAdapter, _id: string): () end,
		OnRoomCleanup = function(_self: MotionService.LiveMotionAdapter): () end,
	}
	MotionService:SetLiveAdapter(mockMotionAdapter)
	player.CFrame = CFrame.new(0, 0, 0) -- facing -Z (stale root facing)
	player.CombatState = "Idle"
	local explicitDir = Vector3.new(1, 0, -1).Unit
	local lungeM1 = CombatController:HandleIntent(player, "M1", { Direction = explicitDir }, t1 + 2.0)
	assert(lungeM1.Accepted, "Explicit-facing M1 lunge intent must succeed")
	local expectedStep: CombatTypes.ComboStepDef = (WeaponComboEngine:GetWeaponDef(ContentIds.Weapons.Sword) :: ContentTypes.WeaponDef).ComboSteps[1]
	MotionService:StepLunge(player, explicitDir, expectedStep.StepImpulse or 20.0, expectedStep.StepDuration or 0.13)
	assert(capturedLungeDir ~= nil, "StepLunge must invoke StartLunge on live motion adapter")
	assert((capturedLungeDir :: Vector3):Dot(explicitDir) > 0.999, "M1 lunge must use explicit validated XZ direction, not stale root facing")
	assert(player.CFrame.LookVector:Dot(explicitDir) > 0.999, "Attacker entity.CFrame must snap to explicit validated XZ direction")
	MotionService:SetLiveAdapter(nil)
end

return function(): ()
	local ok, err = pcall(function()
		testStarterWeaponsAndAnyClassEquip()
		testSword3HitCritAndGuardBreak()
		testKnife5HitCritLungeAndRecoveryPassive()
		testStaffRangedBoltsOrbAndBonusManaPassive()
		testComboIdleTimeoutAndRuneRequiredStepsOverride()
		testParryStateMachineManaGainAndPoiseFeedback()
		testOocManaRegenDelayAndEncounterClear()
		testDashAndPhaseBlinkMutation()
		testCleanPassiveDisconnectOnWeaponSwap()
		testDamagePipelineHitboxesScrollsAndCombatAPI()
		testLateDashCancelAndExplicitFacingLunge()
	end)

	resetEnvironment()

	if not ok then
		error(err, 0)
	end
end
