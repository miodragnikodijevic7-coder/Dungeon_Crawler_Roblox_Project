--!strict

-- Deterministic damage resolution pipeline.
-- Exact order:
--   1. Parry (when packet.CanParry)
--   2. I-frames / Dodge (WasDodged = true)
--   3. source.Bus.ModifyDamageOutgoing
--   4. target.Bus.ModifyDamageIncoming (abort if Cancelled)
--   5. Shield absorption & OnShieldBreak (unless IgnoreShield)
--   6. HP subtraction & Poise damage (stagger/shatter feedback)
--   7. source.Bus.OnHit & target.Bus.OnTakeDamage
--   8. Death transition (CombatState = "Dead") & OnKill on killer + victim buses
--   9. PresentationBus emission with string keys

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

local CombatScheduler = require(script.Parent.CombatScheduler)
local DefenseService = require(script.Parent.DefenseService)
local MotionService = require(script.Parent.MotionService)
local StatusEffectService = require(script.Parent.StatusEffectService)

local function createEmptyResult(wasParried: boolean, wasDodged: boolean): CombatTypes.DamageResult
	return {
		Applied = false,
		FinalDamage = 0,
		ShieldAbsorbed = 0,
		HpDamage = 0,
		ShieldBroken = false,
		WasParried = wasParried,
		WasDodged = wasDodged,
		TargetKilled = false,
	}
end

export type ChargeInterruptHandler = (
	target: CombatTypes.Entity,
	poiseBroken: boolean,
	targetKilled: boolean,
	finalDamage: number,
	now: number?
) -> ()

local _clockOverride: (() -> number)? = nil
local _chargeInterruptHandler: ChargeInterruptHandler? = nil

local function getNow(now: number?): number
	if now ~= nil then
		return now
	end
	if _clockOverride ~= nil then
		return _clockOverride()
	end
	return os.clock()
end

local DamagePipeline = {}

function DamagePipeline:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

-- Registered once by WeaponComboEngine to enforce ChargeM2 InterruptPolicy without cyclic requires.
function DamagePipeline:SetChargeInterruptHandler(handler: ChargeInterruptHandler?): ()
	_chargeInterruptHandler = handler
end

function DamagePipeline:ApplyDamage(
	packet: CombatTypes.DamagePacket,
	now: number?
): CombatTypes.DamageResult
	local currentTime = getNow(now)
	local target = packet.Target
	local source = packet.Source

	if packet.Cancelled or target.CombatState == "Dead" or target.HP <= 0 then
		return createEmptyResult(false, false)
	end

	-- 1. Parry check
	if packet.CanParry then
		local parried = DefenseService:TryParryIncoming(target, packet, currentTime)
		if parried then
			target.LastCombatTime = currentTime
			if source ~= nil then
				source.LastCombatTime = currentTime
			end
			return createEmptyResult(true, false)
		end
	end

	-- 2. I-frames / Dodge check
	if DefenseService:IsInvulnerable(target, currentTime) then
		PresentationBus:Emit("DamageDodged", {
			TargetId = target.Id,
			SourceId = if source ~= nil then source.Id else nil,
			ActionKind = packet.ActionKind,
			VfxKey = "Dodge_Afterimage",
			SfxKey = "Dodge_Whoosh",
		})
		return createEmptyResult(false, true)
	end

	-- 3. Outgoing damage modifiers
	if source ~= nil then
		source.Bus.ModifyDamageOutgoing:Run(packet)
		if packet.Cancelled then
			return createEmptyResult(false, false)
		end
	end

	-- 4. Incoming damage modifiers
	target.Bus.ModifyDamageIncoming:Run(packet)
	if packet.Cancelled then
		return createEmptyResult(false, false)
	end

	target.LastCombatTime = currentTime
	if source ~= nil then
		source.LastCombatTime = currentTime
	end
	packet.Tags["CombatTimeUpdated"] = true

	-- 5. Shield absorption
	DefenseService:PruneExpiredShields(target, currentTime)

	local finalDamage = math.max(0, packet.Amount)
	local remainingDamage = finalDamage
	local shieldAbsorbed = 0
	local shieldBroken = false
	local overflowDamage = 0

	if not packet.IgnoreShield and target.Shield > 0 and remainingDamage > 0 then
		local prevShield = target.Shield
		if remainingDamage >= prevShield then
			shieldAbsorbed = prevShield
			overflowDamage = remainingDamage - prevShield
			target.Shield = 0
			remainingDamage = overflowDamage
			shieldBroken = true
		else
			shieldAbsorbed = remainingDamage
			target.Shield = prevShield - remainingDamage
			remainingDamage = 0
		end

		-- DamagePipeline performs the single authoritative subtraction on target.Shield above;
		-- ConsumeShield only reconciles DefenseService's TimedShields buckets without touching target.Shield.
		DefenseService:ConsumeShield(target, shieldAbsorbed, currentTime)

		if shieldBroken then
			local breakEvent: CombatTypes.ShieldBreakEvent = {
				Source = source,
				Target = target,
				OverflowDamage = overflowDamage,
			}
			target.Bus.OnShieldBreak:Emit(breakEvent)
			PresentationBus:Emit("ShieldBreak", {
				TargetId = target.Id,
				SourceId = if source ~= nil then source.Id else nil,
				OverflowDamage = overflowDamage,
				VfxKey = "Shield_Shatter",
				SfxKey = "Shield_Break",
			})
		end
	end

	-- 6. HP subtraction & Poise damage
	local hpDamage = remainingDamage
	if hpDamage > 0 then
		target.HP = math.max(0, target.HP - hpDamage)
	end

	local targetKilled = target.HP <= 0
	local poiseBroken = false
	if not targetKilled and packet.PoiseDamage > 0 then
		poiseBroken = DefenseService:ApplyPoiseDamage(target, packet.PoiseDamage, currentTime)
	end

	if _chargeInterruptHandler ~= nil then
		_chargeInterruptHandler(target, poiseBroken, targetKilled, finalDamage, currentTime)
	end

	local result: CombatTypes.DamageResult = {
		Applied = true,
		FinalDamage = finalDamage,
		ShieldAbsorbed = shieldAbsorbed,
		HpDamage = hpDamage,
		ShieldBroken = shieldBroken,
		WasParried = false,
		WasDodged = false,
		TargetKilled = targetKilled,
	}

	-- 7. Emit OnHit & OnTakeDamage
	if source ~= nil then
		local hitEvent: CombatTypes.HitEvent = {
			Source = source,
			Target = target,
			Packet = packet,
			Result = result,
		}
		source.Bus.OnHit:Emit(hitEvent)
	end

	local takeDamageEvent: CombatTypes.TakeDamageEvent = {
		Source = source,
		Target = target,
		Packet = packet,
		Result = result,
	}
	target.Bus.OnTakeDamage:Emit(takeDamageEvent)

	-- 8. Death handling & OnKill
	if targetKilled then
		target.HP = 0
		target.CombatState = "Dead"
		StatusEffectService:ClearEntity(target.Id)
		CombatScheduler:CancelEntity(target.Id)
		MotionService:ClearEntity(target.Id)

		local killEvent: CombatTypes.KillEvent = {
			Killer = source,
			Victim = target,
			Packet = packet,
		}
		if source ~= nil and source ~= target then
			source.Bus.OnKill:Emit(killEvent)
		end
		target.Bus.OnKill:Emit(killEvent)

		PresentationBus:Emit("EntityKilled", {
			VictimId = target.Id,
			KillerId = if source ~= nil then source.Id else nil,
			AnimKey = "Death_Default",
			VfxKey = "Death_Burst",
			SfxKey = "Death_Impact",
		})
	end

	-- 9. PresentationBus emission
	PresentationBus:Emit("DamageApplied", {
		SourceId = if source ~= nil then source.Id else nil,
		TargetId = target.Id,
		Amount = finalDamage,
		HpDamage = hpDamage,
		ShieldAbsorbed = shieldAbsorbed,
		DamageType = packet.DamageType,
		IsCritical = packet.IsCritical,
		PoiseDamage = packet.PoiseDamage,
		PoiseBroken = poiseBroken,
		TargetKilled = targetKilled,
		ActionKind = packet.ActionKind,
		SourceContentId = packet.SourceId,
		AnimKey = packet.Presentation.AnimKey,
		VfxKey = packet.Presentation.VfxKey,
		SfxKey = packet.Presentation.SfxKey,
	})

	return result
end

StatusEffectService:SetDefaultDamageHandler(
	function(packet: CombatTypes.DamagePacket, now: number?): CombatTypes.DamageResult
		return DamagePipeline:ApplyDamage(packet, now)
	end
)

return DamagePipeline
