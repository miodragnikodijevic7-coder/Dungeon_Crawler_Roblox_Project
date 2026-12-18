--!strict

-- Universal Dash, Parry, I-frame, Poise stagger, and timed Shield service for all classes.
-- Zero Rune, Class, or Race ID checks; all defensive mutations flow through EventBus hooks.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

local ManaService = require(script.Parent.ManaService)
local StatusEffectService = require(script.Parent.StatusEffectService)

export type ParryPhase = "None" | "Windup" | "Active" | "Recovery"

export type ParryOptions = {
	WindupSeconds: number?,
}

type TimedShieldEntry = {
	Remaining: number,
	ExpiresAt: number,
}

type EntityDefenseState = {
	Entity: CombatTypes.Entity,
	IFrameEndsAt: number,
	DashStartedAt: number,
	DashEndsAt: number,
	ActiveDash: CombatTypes.DashContext?,
	ParryPhase: ParryPhase,
	ParryWindupEnd: number,
	ParryActiveEnd: number,
	ParryRecoveryEnd: number,
	ActiveParry: CombatTypes.ParryContext?,
	StaggerEndsAt: number,
	TimedShields: { TimedShieldEntry },
}

local DASH_ATTACK_CANCEL_RATIO = CombatConstants.Dash.AttackCancelRatio
local DEFAULT_PARRY_WINDUP_SECONDS = 0
local DEFAULT_STAGGER_SECONDS = 1.0
local EPSILON = 1e-6

local DASH_CANCELLABLE_ACTIONS: { [string]: boolean } = {
	M1 = true,
	M2 = true,
	M2Start = true,
	Scroll = true,
	Scroll1 = true,
	Scroll2 = true,
}

local _stateByEntityId: { [string]: EntityDefenseState } = {}
local _defaultParryWindup = DEFAULT_PARRY_WINDUP_SECONDS
local _clockOverride: (() -> number)? = nil

export type ChargeCanCancelHandler = (entity: CombatTypes.Entity, reason: string) -> boolean
export type ChargeCancelHandler = (entity: CombatTypes.Entity, reason: string, now: number?) -> boolean

local _chargeCanCancelHandler: ChargeCanCancelHandler? = nil
local _chargeCancelHandler: ChargeCancelHandler? = nil

local function getNow(now: number?): number
	if now ~= nil then
		return now
	end
	if _clockOverride ~= nil then
		return _clockOverride()
	end
	return os.clock()
end

local function getOrCreateState(entity: CombatTypes.Entity): EntityDefenseState
	local existing = _stateByEntityId[entity.Id]
	if existing ~= nil then
		existing.Entity = entity
		return existing
	end

	local created: EntityDefenseState = {
		Entity = entity,
		IFrameEndsAt = 0,
		DashStartedAt = 0,
		DashEndsAt = 0,
		ActiveDash = nil,
		ParryPhase = "None",
		ParryWindupEnd = 0,
		ParryActiveEnd = 0,
		ParryRecoveryEnd = 0,
		ActiveParry = nil,
		StaggerEndsAt = 0,
		TimedShields = {},
	}
	_stateByEntityId[entity.Id] = created
	return created
end

local function clearParryTimers(state: EntityDefenseState): ()
	state.ParryPhase = "None"
	state.ParryWindupEnd = 0
	state.ParryActiveEnd = 0
	state.ParryRecoveryEnd = 0
	state.ActiveParry = nil
end

local function pruneTimedShieldsInternal(state: EntityDefenseState, currentTime: number): number
	local shields = state.TimedShields
	if #shields == 0 then
		return 0
	end

	local expiredTotal = 0
	local writeIdx = 1
	for readIdx = 1, #shields do
		local entry = shields[readIdx]
		if currentTime >= entry.ExpiresAt - EPSILON then
			expiredTotal += entry.Remaining
		else
			if writeIdx ~= readIdx then
				shields[writeIdx] = entry
			end
			writeIdx += 1
		end
	end
	for clearIdx = writeIdx, #shields do
		shields[clearIdx] = nil
	end

	if expiredTotal > 0 then
		state.Entity.Shield = math.max(0, state.Entity.Shield - expiredTotal)
	end
	return expiredTotal
end

local function resolveDashDirection(entity: CombatTypes.Entity, direction: Vector3?): Vector3
	if direction ~= nil and direction.Magnitude > 1e-4 then
		return direction.Unit
	end
	local look = entity.CFrame.LookVector
	if look.Magnitude > 1e-4 then
		return look.Unit
	end
	return Vector3.new(0, 0, -1)
end

local DefenseService = {}

function DefenseService:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

function DefenseService:SetDefaultParryWindup(seconds: number): ()
	_defaultParryWindup = math.max(0, seconds)
end

-- Registered once by WeaponComboEngine to coordinate Dash/Parry/PoiseBreak charge cancellation without cyclic requires.
function DefenseService:SetChargeCancelHandlers(
	canCancelHandler: ChargeCanCancelHandler?,
	cancelHandler: ChargeCancelHandler?
): ()
	_chargeCanCancelHandler = canCancelHandler
	_chargeCancelHandler = cancelHandler
end

function DefenseService:PruneExpiredShields(entity: CombatTypes.Entity, now: number?): number
	local state = _stateByEntityId[entity.Id]
	if state == nil then
		return 0
	end
	state.Entity = entity
	return pruneTimedShieldsInternal(state, getNow(now))
end

function DefenseService:AddShield(
	entity: CombatTypes.Entity,
	amount: number,
	duration: number?,
	now: number?
): number
	if amount <= 0 or entity.CombatState == "Dead" or entity.HP <= 0 then
		return 0
	end

	local currentTime = getNow(now)
	local state = getOrCreateState(entity)
	pruneTimedShieldsInternal(state, currentTime)

	entity.Shield = math.max(0, entity.Shield) + amount

	if duration ~= nil and duration > 0 then
		table.insert(state.TimedShields, {
			Remaining = amount,
			ExpiresAt = currentTime + duration,
		})
		table.sort(state.TimedShields, function(a: TimedShieldEntry, b: TimedShieldEntry): boolean
			return a.ExpiresAt < b.ExpiresAt
		end)
	end

	PresentationBus:Emit("ShieldGranted", {
		EntityId = entity.Id,
		Amount = amount,
		TotalShield = entity.Shield,
		Duration = duration,
		VfxKey = "Shield_Apply",
		SfxKey = "Shield_Apply",
	})

	return amount
end

-- Reconciles internal TimedShields buckets after DamagePipeline subtracts absorbedAmount from entity.Shield.
-- Never subtracts from entity.Shield directly so absorbed damage is never double-subtracted.
function DefenseService:ConsumeShield(entity: CombatTypes.Entity, absorbedAmount: number, _now: number?): ()
	if absorbedAmount <= 0 then
		return
	end
	local state = _stateByEntityId[entity.Id]
	if state == nil or #state.TimedShields == 0 then
		return
	end
	state.Entity = entity

	local shields = state.TimedShields
	if entity.Shield <= EPSILON then
		table.clear(shields)
		return
	end

	local remainingToConsume = absorbedAmount
	local writeIdx = 1
	local timedTotal = 0

	for readIdx = 1, #shields do
		local entry = shields[readIdx]
		if remainingToConsume > 0 then
			if entry.Remaining <= remainingToConsume then
				remainingToConsume -= entry.Remaining
				entry.Remaining = 0
			else
				entry.Remaining -= remainingToConsume
				remainingToConsume = 0
			end
		end

		if entry.Remaining > EPSILON then
			timedTotal += entry.Remaining
			if writeIdx ~= readIdx then
				shields[writeIdx] = entry
			end
			writeIdx += 1
		end
	end

	for clearIdx = writeIdx, #shields do
		shields[clearIdx] = nil
	end

	-- Clamp tracked timed shields so they can never exceed entity.Shield and cause future over-subtraction on expiry.
	local excess = timedTotal - math.max(0, entity.Shield)
	if excess > EPSILON then
		local idx = #shields
		while idx >= 1 and excess > EPSILON do
			local entry = shields[idx]
			if entry.Remaining <= excess then
				excess -= entry.Remaining
				table.remove(shields, idx)
			else
				entry.Remaining -= excess
				excess = 0
			end
			idx -= 1
		end
	end
end

function DefenseService:AdvanceState(entity: CombatTypes.Entity, now: number?): ()
	local state = _stateByEntityId[entity.Id]
	if state == nil then
		return
	end
	state.Entity = entity

	local currentTime = getNow(now)
	pruneTimedShieldsInternal(state, currentTime)

	if entity.CombatState == "Dead" or entity.HP <= 0 then
		state.ActiveDash = nil
		state.DashStartedAt = 0
		state.DashEndsAt = 0
		state.IFrameEndsAt = 0
		state.StaggerEndsAt = 0
		clearParryTimers(state)
		return
	end

	-- Stagger recovery
	if state.StaggerEndsAt > 0 and currentTime >= state.StaggerEndsAt - EPSILON then
		state.StaggerEndsAt = 0
		if entity.CombatState == "Staggered" then
			entity.CombatState = "Idle"
			entity.Poise = entity.MaxPoise
		end
	end

	-- Dash end transition
	if state.ActiveDash ~= nil and currentTime >= state.DashEndsAt - EPSILON then
		local finishedDash = state.ActiveDash
		state.ActiveDash = nil
		state.DashStartedAt = 0
		state.DashEndsAt = 0
		if entity.CombatState == "Dashing" then
			entity.CombatState = "Idle"
		end

		entity.Bus.OnDashEnd:Emit(finishedDash)
		PresentationBus:Emit("DashEnd", {
			EntityId = entity.Id,
			DashMode = finishedDash.DashMode,
			IsBlink = finishedDash.IsBlink,
			AnimKey = finishedDash.Presentation.AnimKey,
			VfxKey = finishedDash.Presentation.VfxKey,
			SfxKey = finishedDash.Presentation.SfxKey,
		})
	end

	-- Parry state machine: Windup -> Active -> Recovery -> None
	if state.ParryPhase == "Windup" and currentTime >= state.ParryWindupEnd - EPSILON then
		state.ParryPhase = "Active"
	end

	if state.ParryPhase == "Active" and currentTime >= state.ParryActiveEnd - EPSILON then
		state.ParryPhase = "Recovery"
		local failedParry = state.ActiveParry
		state.ActiveParry = nil
		if failedParry ~= nil then
			failedParry.Succeeded = false
			entity.Bus.OnParryFail:Emit(failedParry)
			PresentationBus:Emit("ParryFail", {
				EntityId = entity.Id,
				AnimKey = "Parry_Fail",
				VfxKey = failedParry.Presentation.VfxKey,
				SfxKey = "Parry_Fail",
			})
		end
	end

	if state.ParryPhase == "Recovery" and currentTime >= state.ParryRecoveryEnd - EPSILON then
		clearParryTimers(state)
		if entity.CombatState == "Parrying" then
			entity.CombatState = "Idle"
		end
	end
end

function DefenseService:Step(now: number?): ()
	local currentTime = getNow(now)
	local snapshot: { CombatTypes.Entity } = {}
	for _, state in pairs(_stateByEntityId) do
		table.insert(snapshot, state.Entity)
	end
	for _, entity in ipairs(snapshot) do
		DefenseService:AdvanceState(entity, currentTime)
	end
end

function DefenseService:GetParryPhase(entity: CombatTypes.Entity, now: number?): ParryPhase
	DefenseService:AdvanceState(entity, now)
	local state = _stateByEntityId[entity.Id]
	if state == nil then
		return "None"
	end
	return state.ParryPhase
end

function DefenseService:IsInvulnerable(entity: CombatTypes.Entity, now: number?): boolean
	local currentTime = getNow(now)
	DefenseService:AdvanceState(entity, currentTime)
	if entity.Tags["Invulnerable"] == true then
		return true
	end
	if StatusEffectService:HasStatus(entity, "Invulnerable", currentTime) then
		return true
	end
	local state = _stateByEntityId[entity.Id]
	if state == nil then
		return false
	end
	return state.IFrameEndsAt > currentTime + EPSILON
end

function DefenseService:IsStaggered(entity: CombatTypes.Entity, now: number?): boolean
	DefenseService:AdvanceState(entity, now)
	return entity.CombatState == "Staggered"
end

function DefenseService:GetDashCancelRatio(): number
	return DASH_ATTACK_CANCEL_RATIO
end

function DefenseService:GetDashProgress(entity: CombatTypes.Entity, now: number?): number?
	local currentTime = getNow(now)
	DefenseService:AdvanceState(entity, currentTime)
	local state = _stateByEntityId[entity.Id]
	if state == nil or state.ActiveDash == nil or entity.CombatState ~= "Dashing" then
		return nil
	end
	local duration = state.DashEndsAt - state.DashStartedAt
	if duration <= EPSILON then
		return 1.0
	end
	return math.clamp((currentTime - state.DashStartedAt) / duration, 0, 1)
end

function DefenseService:GetDashTimeRemaining(entity: CombatTypes.Entity, now: number?): number?
	local currentTime = getNow(now)
	DefenseService:AdvanceState(entity, currentTime)
	local state = _stateByEntityId[entity.Id]
	if state == nil or state.ActiveDash == nil or entity.CombatState ~= "Dashing" then
		return nil
	end
	return math.max(0, state.DashEndsAt - currentTime)
end

function DefenseService:CanCancelDashIntoAction(
	entity: CombatTypes.Entity,
	actionKind: string?,
	now: number?
): boolean
	if actionKind == nil or not DASH_CANCELLABLE_ACTIONS[actionKind] then
		return false
	end
	local progress = DefenseService:GetDashProgress(entity, now)
	return progress ~= nil and (progress + EPSILON) >= DASH_ATTACK_CANCEL_RATIO
end

function DefenseService:CancelDash(
	entity: CombatTypes.Entity,
	reason: string?,
	now: number?
): boolean
	local currentTime = getNow(now)
	local state = _stateByEntityId[entity.Id]
	if state == nil or state.ActiveDash == nil then
		if entity.CombatState == "Dashing" then
			entity.CombatState = "Idle"
		end
		return false
	end

	local finishedDash = state.ActiveDash
	state.ActiveDash = nil
	state.DashStartedAt = 0
	state.DashEndsAt = 0
	state.IFrameEndsAt = math.min(state.IFrameEndsAt, currentTime)
	if entity.CombatState == "Dashing" then
		entity.CombatState = "Idle"
	end

	entity.Bus.OnDashEnd:Emit(finishedDash)
	PresentationBus:Emit("DashEnd", {
		EntityId = entity.Id,
		DashMode = finishedDash.DashMode,
		IsBlink = finishedDash.IsBlink,
		Cancelled = true,
		CancelReason = reason or "AttackCancel",
		AnimKey = finishedDash.Presentation.AnimKey,
		VfxKey = finishedDash.Presentation.VfxKey,
		SfxKey = finishedDash.Presentation.SfxKey,
	})
	return true
end

function DefenseService:CanPerformAction(
	entity: CombatTypes.Entity,
	now: number?,
	actionKind: string?
): (boolean, string?)
	local currentTime = getNow(now)
	DefenseService:AdvanceState(entity, currentTime)

	if entity.CombatState == "Dead" or entity.HP <= 0 then
		return false, "Dead"
	end
	if StatusEffectService:IsControlLocked(entity, currentTime) then
		return false, if StatusEffectService:HasStatus(entity, "Suspend", currentTime) then "Suspended" else "Stunned"
	end
	if
		(actionKind == "Scroll" or actionKind == "M2" or actionKind == "M2Start")
		and StatusEffectService:HasStatus(entity, "Silence", currentTime)
	then
		return false, "Silenced"
	end
	if entity.CombatState == "Staggered" then
		return false, "Staggered"
	end
	if entity.CombatState == "Dashing" then
		if DefenseService:CanCancelDashIntoAction(entity, actionKind, currentTime) then
			return true, nil
		end
		return false, "Dashing"
	end

	local state = _stateByEntityId[entity.Id]
	if state ~= nil then
		if state.ParryPhase == "Recovery" then
			return false, "ParryFailLockout"
		end
		if state.ParryPhase == "Windup" or state.ParryPhase == "Active" then
			return false, "Parrying"
		end
	end

	return true, nil
end

function DefenseService:ApplyPoiseDamage(
	target: CombatTypes.Entity,
	poiseDamage: number,
	now: number?
): boolean
	if poiseDamage <= 0 or target.MaxPoise <= 0 or target.CombatState == "Dead" or target.HP <= 0 then
		return false
	end

	local currentTime = getNow(now)
	if StatusEffectService:HasStatus(target, "HyperArmor", currentTime) then
		return false
	end
	if _chargeCanCancelHandler ~= nil and not _chargeCanCancelHandler(target, "PoiseBreak") then
		return false
	end

	local prevPoise = target.Poise
	target.Poise = math.max(0, prevPoise - poiseDamage)

	if prevPoise > 0 and target.Poise <= 0 then
		local state = getOrCreateState(target)
		state.ActiveDash = nil
		state.DashStartedAt = 0
		state.DashEndsAt = 0
		clearParryTimers(state)

		target.CombatState = "Staggered"
		state.StaggerEndsAt = currentTime + DEFAULT_STAGGER_SECONDS

		if _chargeCancelHandler ~= nil then
			_chargeCancelHandler(target, "PoiseBreak", currentTime)
		end

		PresentationBus:Emit("PoiseBreak", {
			EntityId = target.Id,
			StaggerSeconds = DEFAULT_STAGGER_SECONDS,
			AnimKey = "Stagger_PoiseBreak",
			VfxKey = "Poise_Shatter",
			SfxKey = "Poise_Shatter",
		})
		return true
	end

	return false
end

function DefenseService:TryDash(
	entity: CombatTypes.Entity,
	direction: Vector3?,
	now: number?
): (boolean, CombatTypes.DashContext?, string?)
	local currentTime = getNow(now)
	DefenseService:AdvanceState(entity, currentTime)

	if entity.CombatState == "Dead" or entity.HP <= 0 then
		return false, nil, "Dead"
	end
	if StatusEffectService:IsControlLocked(entity, currentTime) then
		return false,
			nil,
			if StatusEffectService:HasStatus(entity, "Suspend", currentTime) then "Suspended" else "Stunned"
	end
	if entity.CombatState == "Staggered" then
		return false, nil, "Staggered"
	end
	if entity.CombatState == "Dashing" then
		return false, nil, "AlreadyDashing"
	end

	local state = getOrCreateState(entity)
	if state.ParryPhase == "Recovery" then
		return false, nil, "ParryFailLockout"
	end

	if (entity.Cooldowns["Dash"] or 0) > currentTime then
		return false, nil, "OnCooldown"
	end

	if _chargeCanCancelHandler ~= nil and not _chargeCanCancelHandler(entity, "DashCancel") then
		return false, nil, "ChargeCancelBlocked"
	end

	local dir = resolveDashDirection(entity, direction)
	local ctx: CombatTypes.DashContext = {
		Entity = entity,
		Direction = dir,
		Distance = CombatConstants.Dash.Distance,
		IFrameSeconds = CombatConstants.Dash.IFrameSeconds,
		Cooldown = CombatConstants.Dash.CooldownSeconds,
		ManaCost = 0,
		IsBlink = false,
		DashMode = "Standard",
		Cancelled = false,
		Presentation = {
			AnimKey = "Dash_Standard",
			VfxKey = "Dash_Trail",
			SfxKey = "Dash_Whoosh",
		},
		Tags = {},
	}

	entity.Bus.ModifyDash:Run(ctx)

	if ctx.Cancelled then
		return false, ctx, "Cancelled"
	end

	if ctx.ManaCost > 0 and not ManaService:SpendMana(entity, ctx.ManaCost) then
		return false, ctx, "InsufficientMana"
	end

	local cdr = math.clamp(entity.CooldownReduction, 0, 0.80)
	local effectiveCooldown = math.max(0, ctx.Cooldown * (1 - cdr))
	entity.Cooldowns["Dash"] = currentTime + effectiveCooldown

	local finalDir = resolveDashDirection(entity, ctx.Direction)
	local distance = math.max(0, ctx.Distance)
	local iframeDuration = math.max(0, ctx.IFrameSeconds)

	-- Cancel active parry if dashing out of it.
	if state.ParryPhase == "Windup" or state.ParryPhase == "Active" then
		clearParryTimers(state)
	end

	-- Cancel active M2 charge cleanly on Dash (without consuming M2 cooldown).
	if _chargeCancelHandler ~= nil then
		_chargeCancelHandler(entity, "DashCancel", currentTime)
	end

	entity.CFrame = entity.CFrame + (finalDir * distance)
	state.IFrameEndsAt = math.max(state.IFrameEndsAt, currentTime + iframeDuration)
	entity.CombatState = "Dashing"

	entity.Bus.OnDashStart:Emit(ctx)
	PresentationBus:Emit("DashStart", {
		EntityId = entity.Id,
		DashMode = ctx.DashMode,
		IsBlink = ctx.IsBlink,
		Distance = distance,
		IFrameSeconds = iframeDuration,
		AnimKey = ctx.Presentation.AnimKey,
		VfxKey = ctx.Presentation.VfxKey,
		SfxKey = ctx.Presentation.SfxKey,
	})

	if ctx.IsBlink or iframeDuration <= EPSILON then
		if entity.CombatState == "Dashing" then
			entity.CombatState = "Idle"
		end
		state.ActiveDash = nil
		state.DashStartedAt = 0
		state.DashEndsAt = 0

		entity.Bus.OnDashEnd:Emit(ctx)
		PresentationBus:Emit("DashEnd", {
			EntityId = entity.Id,
			DashMode = ctx.DashMode,
			IsBlink = ctx.IsBlink,
			AnimKey = ctx.Presentation.AnimKey,
			VfxKey = ctx.Presentation.VfxKey,
			SfxKey = ctx.Presentation.SfxKey,
		})
	else
		state.ActiveDash = ctx
		state.DashStartedAt = currentTime
		state.DashEndsAt = currentTime + iframeDuration
	end

	return true, ctx, nil
end

function DefenseService:StartParry(
	entity: CombatTypes.Entity,
	now: number?,
	options: ParryOptions?
): (boolean, CombatTypes.ParryContext?, string?)
	local currentTime = getNow(now)
	local canAct, reason = DefenseService:CanPerformAction(entity, currentTime)
	if not canAct then
		return false, nil, reason
	end

	if (entity.Cooldowns["Parry"] or 0) > currentTime then
		return false, nil, "OnCooldown"
	end

	if _chargeCanCancelHandler ~= nil and not _chargeCanCancelHandler(entity, "ParryCancel") then
		return false, nil, "ChargeCancelBlocked"
	end

	local ctx: CombatTypes.ParryContext = {
		Defender = entity,
		Attacker = nil,
		IncomingPacket = nil,
		WindowSeconds = CombatConstants.Parry.WindowSeconds,
		PerfectWindowSeconds = CombatConstants.Parry.PerfectWindowSeconds,
		IsPerfect = false,
		ManaGain = CombatConstants.Mana.GainOnParry,
		ShieldGain = 0,
		CounterDamageMult = 1.0,
		ReflectPoiseDamage = CombatConstants.Parry.PoiseDamageOnParry,
		Succeeded = false,
		Cancelled = false,
		Presentation = {
			AnimKey = "Parry_Stance",
			VfxKey = "Parry_Flash",
			SfxKey = "Parry_Clang",
		},
		Tags = {},
	}

	entity.Bus.ModifyParry:Run(ctx)

	if ctx.Cancelled then
		return false, ctx, "Cancelled"
	end

	local cdr = math.clamp(entity.CooldownReduction, 0, 0.80)
	local effectiveCooldown = math.max(0, CombatConstants.Parry.CooldownSeconds * (1 - cdr))
	entity.Cooldowns["Parry"] = currentTime + effectiveCooldown

	local windup = if options ~= nil and options.WindupSeconds ~= nil
		then math.max(0, options.WindupSeconds)
		else _defaultParryWindup
	local window = math.max(0, ctx.WindowSeconds)
	local failLockout = CombatConstants.Parry.FailLockoutSeconds

	-- Cancel active M2 charge cleanly on Parry (without consuming M2 cooldown).
	if _chargeCancelHandler ~= nil then
		_chargeCancelHandler(entity, "ParryCancel", currentTime)
	end

	local state = getOrCreateState(entity)
	state.ActiveParry = ctx
	state.ParryWindupEnd = currentTime + windup
	state.ParryActiveEnd = state.ParryWindupEnd + window
	state.ParryRecoveryEnd = state.ParryActiveEnd + failLockout
	state.ParryPhase = if windup > EPSILON then "Windup" else "Active"

	entity.CombatState = "Parrying"

	PresentationBus:Emit("ParryStart", {
		EntityId = entity.Id,
		WindupSeconds = windup,
		WindowSeconds = window,
		AnimKey = ctx.Presentation.AnimKey,
		VfxKey = ctx.Presentation.VfxKey,
		SfxKey = "Parry_Ready",
	})

	return true, ctx, nil
end

function DefenseService:TryParryIncoming(
	defender: CombatTypes.Entity,
	packet: CombatTypes.DamagePacket,
	now: number?
): boolean
	if not packet.CanParry then
		return false
	end

	local currentTime = getNow(now)
	DefenseService:AdvanceState(defender, currentTime)

	local state = _stateByEntityId[defender.Id]
	if state == nil or state.ParryPhase ~= "Active" or state.ActiveParry == nil then
		return false
	end

	if currentTime >= state.ParryActiveEnd - EPSILON then
		return false
	end

	local ctx = state.ActiveParry
	local elapsedInActive = math.max(0, currentTime - state.ParryWindupEnd)
	local isPerfect = elapsedInActive <= ctx.PerfectWindowSeconds + EPSILON

	ctx.Attacker = packet.Source
	ctx.IncomingPacket = packet
	ctx.IsPerfect = isPerfect
	ctx.Succeeded = true

	-- Successful parry exits stance cleanly without fail lockout.
	clearParryTimers(state)
	if defender.CombatState == "Parrying" then
		defender.CombatState = "Idle"
	end

	defender.LastCombatTime = currentTime
	ctx.Tags["CombatTimeUpdated"] = true

	if ctx.ManaGain > 0 then
		ManaService:AddMana(defender, ctx.ManaGain)
	end
	ctx.Tags["ManaApplied"] = true

	if ctx.ShieldGain > 0 then
		DefenseService:AddShield(defender, ctx.ShieldGain, nil, currentTime)
	end

	local attackerPoiseBroken = false
	if packet.Source ~= nil and ctx.ReflectPoiseDamage > 0 then
		packet.Source.LastCombatTime = currentTime
		attackerPoiseBroken = DefenseService:ApplyPoiseDamage(packet.Source, ctx.ReflectPoiseDamage, currentTime)
	end

	defender.Bus.OnParrySuccess:Emit(ctx)

	PresentationBus:Emit("ParrySuccess", {
		DefenderId = defender.Id,
		AttackerId = if packet.Source ~= nil then packet.Source.Id else nil,
		IsPerfect = isPerfect,
		ManaGain = ctx.ManaGain,
		ShieldGain = ctx.ShieldGain,
		ReflectPoiseDamage = ctx.ReflectPoiseDamage,
		AttackerPoiseBroken = attackerPoiseBroken,
		AnimKey = if isPerfect then "Parry_Perfect" else "Parry_Success",
		VfxKey = ctx.Presentation.VfxKey,
		SfxKey = ctx.Presentation.SfxKey,
	})

	return true
end

function DefenseService:ClearEntity(entityOrId: CombatTypes.Entity | string): ()
	local entityId = if typeof(entityOrId) == "string" then entityOrId else entityOrId.Id
	_stateByEntityId[entityId] = nil
end

function DefenseService:Reset(): ()
	table.clear(_stateByEntityId)
	_defaultParryWindup = DEFAULT_PARRY_WINDUP_SECONDS
	_clockOverride = nil
end

return DefenseService
