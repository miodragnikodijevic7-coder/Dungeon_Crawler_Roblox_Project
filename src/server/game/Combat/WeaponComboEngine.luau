--!strict

-- Weapon ownership, passive hook lifecycle, M1/Full-Combo Critical chain, and M2 execution.
-- Zero Rune, Class, or Race ID hardcoding; all combat mutations route through EventBus & CombatAPI.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local AbilityContext = require(script.Parent.AbilityContext)
local AnimationTimingProvider = require(script.Parent.AnimationTimingProvider)
local DamagePipeline = require(script.Parent.DamagePipeline)
local DefenseService = require(script.Parent.DefenseService)
local HitboxService = require(script.Parent.HitboxService)
local ManaService = require(script.Parent.ManaService)
local MotionService = require(script.Parent.MotionService)
local StatusEffectService = require(script.Parent.StatusEffectService)

export type M1Result = {
	Success: boolean,
	Reason: string?,
	IsCritical: boolean,
	ComboStepExecuted: number,
	NextComboStep: number,
	Context: CombatTypes.ActionContext?,
	TargetsHit: { CombatTypes.Entity },
	DamageResults: { CombatTypes.DamageResult },
	Timing: AnimationTimingProvider.TimingWindow?,
}

export type M2Result = {
	Success: boolean,
	Reason: string?,
	Context: CombatTypes.ActionContext?,
	TargetsHit: { CombatTypes.Entity },
	DamageResults: { CombatTypes.DamageResult },
	Timing: AnimationTimingProvider.TimingWindow?,
	ChargeRatio: number?,
	TierIndex: number?,
}

export type ActiveChargeInfo = {
	ChargeRatio: number,
	TierIndex: number,
	MaxChargeSeconds: number,
	MoveSpeedMultiplier: number,
}

type ChargeState = {
	Entity: CombatTypes.Entity,
	EntityId: string,
	WeaponId: string,
	Config: ContentTypes.ChargeM2Config,
	StartedAt: number,
	Elapsed: number,
	MaxChargeSeconds: number,
	MinChargeSeconds: number,
	AutoReleaseAtMax: boolean,
	InterruptPolicy: CombatTypes.ChargeInterruptPolicy,
	AllowDashCancel: boolean,
	MoveSpeedMultiplier: number,
	Tiers: { number },
	CurrentTierIndex: number,
	Origin: CFrame?,
	TargetPosition: Vector3?,
	Api: CombatTypes.CombatAPI?,
	ChargeColorStart: Color3,
	ChargeColorMax: Color3,
}

local DEFAULT_CHARGE_COLOR_START = Color3.fromRGB(190, 220, 255)
local DEFAULT_CHARGE_COLOR_MAX = Color3.fromRGB(255, 204, 86)
local DEFAULT_STEP_DURATION = 0.13
local DEFAULT_MELEE_M1_IMPULSE = 20.0
local DEFAULT_MELEE_CRIT_IMPULSE = 28.0
local EPSILON = 1e-6

local function tryFlattenXZ(vec: Vector3?): Vector3?
	if vec == nil then
		return nil
	end
	if vec.X ~= vec.X or vec.Z ~= vec.Z or math.abs(vec.X) == math.huge or math.abs(vec.Z) == math.huge then
		return nil
	end
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return nil
end

local function applyEntityFacingXZ(entity: CombatTypes.Entity, dirXZ: Vector3?): Vector3?
	local normalized = tryFlattenXZ(dirXZ)
	if normalized == nil then
		return nil
	end
	local pos = entity.CFrame.Position
	entity.CFrame = CFrame.lookAt(pos, pos + normalized, Vector3.yAxis)
	return normalized
end

local _weaponHandlesByEntityId: { [string]: { CombatTypes.DisconnectHandle } } = {}
local _equippedWeaponIdByEntityId: { [string]: string } = {}
local _chargeByEntityId: { [string]: ChargeState } = {}
local _clockOverride: (() -> number)? = nil

local function isClockDriven(now: number?): boolean
	return now ~= nil or _clockOverride ~= nil
end

local function lerpNumber(a: number, b: number, t: number): number
	return a + (b - a) * t
end

local function normalizeTiers(rawTiers: { number }?): { number }
	if rawTiers == nil or #rawTiers == 0 then
		return { 0.5, 1.0 }
	end
	local copy: { number } = {}
	for _, v in ipairs(rawTiers) do
		table.insert(copy, math.clamp(v, 0, 1))
	end
	table.sort(copy)
	return copy
end

local function computeChargeRatio(state: ChargeState, now: number?): number
	if state.MaxChargeSeconds <= 0 then
		return 1.0
	end
	local elapsed = if isClockDriven(now)
		then math.max(0, (if now ~= nil then now elseif _clockOverride ~= nil then _clockOverride() else os.clock()) - state.StartedAt)
		else math.max(0, state.Elapsed)
	return math.clamp(elapsed / state.MaxChargeSeconds, 0, 1)
end

local function computeTierIndex(tiers: { number }, ratio: number): number
	local idx = 0
	for i, breakpoint in ipairs(tiers) do
		if ratio + 1e-5 >= breakpoint then
			idx = i
		else
			break
		end
	end
	return idx
end

local function getNow(now: number?): number
	if now ~= nil then
		return now
	end
	if _clockOverride ~= nil then
		return _clockOverride()
	end
	return os.clock()
end

local function cloneHitboxSpec(spec: CombatTypes.HitboxSpec): CombatTypes.HitboxSpec
	return {
		Shape = spec.Shape,
		Size = spec.Size,
		Radius = spec.Radius,
		Range = spec.Range,
		AngleDegrees = spec.AngleDegrees,
		ProjectileSpeed = spec.ProjectileSpeed,
		Offset = spec.Offset,
		MaxTargets = spec.MaxTargets,
		IncludeAllies = spec.IncludeAllies,
		PierceEnemies = spec.PierceEnemies,
		PierceWalls = spec.PierceWalls,
		LifetimeSeconds = spec.LifetimeSeconds,
		FadeStartSeconds = spec.FadeStartSeconds,
		VisualStyle = spec.VisualStyle,
		Width = spec.Width,
	}
end

local function clonePresentation(keys: CombatTypes.PresentationKeys): CombatTypes.PresentationKeys
	return {
		AnimKey = keys.AnimKey,
		VfxKey = keys.VfxKey,
		SfxKey = keys.SfxKey,
	}
end

local function cloneTags(tags: { [string]: boolean }): { [string]: boolean }
	local copy: { [string]: boolean } = {}
	for key, value in pairs(tags) do
		copy[key] = value
	end
	return copy
end

local function containsString(list: { string }?, target: string): boolean
	if list == nil then
		return false
	end
	for _, value in ipairs(list) do
		if value == target then
			return true
		end
	end
	return false
end

local function resolveWeaponDamageType(weapon: ContentTypes.WeaponDef): CombatTypes.DamageType
	local element = weapon.Element
	if
		element == "Fire"
		or element == "Water"
		or element == "Earth"
		or element == "Air"
		or element == "Spirit"
	then
		return element :: CombatTypes.DamageType
	end
	if containsString(weapon.Tags, "Aether") then
		return "Aether"
	end
	return "Physical"
end

local function disconnectEntityWeaponHandles(entityId: string): ()
	local handles = _weaponHandlesByEntityId[entityId]
	if handles ~= nil then
		for _, handle in ipairs(handles) do
			handle:Disconnect()
		end
		_weaponHandlesByEntityId[entityId] = nil
	end
	_equippedWeaponIdByEntityId[entityId] = nil
end

local function getRecoveryScale(entity: CombatTypes.Entity, currentTime: number): number
	local reduction = entity.Stats:Get("RecoveryReduction", currentTime)
	return math.clamp(1.0 - reduction, 0.2, 2.0)
end

local function getAttackSpeed(entity: CombatTypes.Entity, currentTime: number): number
	local raw = entity.Stats:Get("AttackSpeed", currentTime)
	if raw <= 0 then
		raw = 1.0
	end
	return math.clamp(raw, 0.25, 4.0)
end

local function scaleTimingByAttackSpeed(
	timing: AnimationTimingProvider.TimingWindow,
	attackSpeed: number
): AnimationTimingProvider.TimingWindow
	if math.abs(attackSpeed - 1.0) <= 1e-6 then
		return timing
	end
	local invSpeed = 1.0 / attackSpeed
	local windup = timing.WindupSeconds * invSpeed
	local active = timing.ActiveSeconds * invSpeed
	local recovery = timing.RecoverySeconds * invSpeed
	return {
		WindupSeconds = windup,
		ActiveSeconds = active,
		RecoverySeconds = recovery,
		TotalSeconds = windup + active + recovery,
		Source = timing.Source,
	}
end

local function cancelChargeInternal(entityId: string, reason: string, now: number?): boolean
	local state = _chargeByEntityId[entityId]
	if state == nil then
		return false
	end
	_chargeByEntityId[entityId] = nil

	local ratio = computeChargeRatio(state, now)
	if state.Entity.CombatState == "Charging" then
		state.Entity.CombatState = "Idle"
	end

	PresentationBus:Emit("M2ChargeCancel", {
		EntityId = entityId,
		WeaponId = state.WeaponId,
		Reason = reason,
		ChargeRatio = ratio,
		SfxKey = "M2_ChargeCancel",
	})
	return true
end

local function reconcileChargeState(entity: CombatTypes.Entity, now: number?): ChargeState?
	local state = _chargeByEntityId[entity.Id]
	if state == nil then
		return nil
	end
	state.Entity = entity
	if entity.CombatState == "Dead" or entity.HP <= 0 then
		cancelChargeInternal(entity.Id, "Dead", now)
		return nil
	end
	local currentTime = getNow(now)
	if StatusEffectService:IsControlLocked(entity, currentTime) then
		cancelChargeInternal(entity.Id, "ControlLocked", now)
		return nil
	end
	return state
end

local WeaponComboEngine = {}

function WeaponComboEngine:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

function WeaponComboEngine:IsChargingM2(entity: CombatTypes.Entity, now: number?): boolean
	return reconcileChargeState(entity, now) ~= nil
end

function WeaponComboEngine:GetChargeMoveSpeedMultiplier(entity: CombatTypes.Entity, now: number?): number
	local state = reconcileChargeState(entity, now)
	if state == nil then
		return 1.0
	end
	return state.MoveSpeedMultiplier
end

function WeaponComboEngine:GetActiveChargeInfo(entity: CombatTypes.Entity, now: number?): ActiveChargeInfo?
	local state = reconcileChargeState(entity, now)
	if state == nil then
		return nil
	end
	local ratio = computeChargeRatio(state, now)
	return {
		ChargeRatio = ratio,
		TierIndex = computeTierIndex(state.Tiers, ratio),
		MaxChargeSeconds = state.MaxChargeSeconds,
		MoveSpeedMultiplier = state.MoveSpeedMultiplier,
	}
end

function WeaponComboEngine:CancelCharge(
	entityOrId: CombatTypes.Entity | string,
	reason: string?,
	now: number?
): boolean
	local entityId = if typeof(entityOrId) == "string" then entityOrId else entityOrId.Id
	return cancelChargeInternal(entityId, reason or "Cancelled", now)
end

function WeaponComboEngine:GetWeaponDef(weaponId: string?): ContentTypes.WeaponDef?
	if weaponId == nil or weaponId == "" then
		return nil
	end
	if ContentRegistry:GetCategory(weaponId) ~= "Weapons" then
		return nil
	end
	local def = ContentRegistry:GetById(weaponId)
	if def == nil then
		return nil
	end
	return def :: ContentTypes.WeaponDef
end

function WeaponComboEngine:CanEquipWeapon(entity: CombatTypes.Entity, weaponDef: ContentTypes.WeaponDef): boolean
	-- Any class can equip any starter weapon.
	if weaponDef.IsStarter == true then
		return true
	end
	local classId = entity.Equipped.ClassId
	local classPool = weaponDef.ClassPool
	if classId ~= nil and classPool ~= nil and #classPool > 0 then
		return containsString(classPool, classId)
	end
	return true
end

function WeaponComboEngine:GetBoundHandleCount(entityOrId: CombatTypes.Entity | string): number
	local entityId = if typeof(entityOrId) == "string" then entityOrId else entityOrId.Id
	local handles = _weaponHandlesByEntityId[entityId]
	if handles == nil then
		return 0
	end
	local count = 0
	for _, handle in ipairs(handles) do
		if handle:IsConnected() then
			count += 1
		end
	end
	return count
end

function WeaponComboEngine:UnequipWeapon(entity: CombatTypes.Entity): ()
	cancelChargeInternal(entity.Id, "WeaponUnequipped", nil)
	HitboxService:CancelEntityHitboxes(entity.Id)
	disconnectEntityWeaponHandles(entity.Id)
	entity.Equipped.WeaponId = nil
	entity.ComboStep = 0
end

function WeaponComboEngine:EquipWeapon(
	entity: CombatTypes.Entity,
	weaponId: string,
	api: CombatTypes.CombatAPI?
): (boolean, string?)
	local weaponDef = WeaponComboEngine:GetWeaponDef(weaponId)
	if weaponDef == nil then
		return false, "WeaponNotFound"
	end

	if not WeaponComboEngine:CanEquipWeapon(entity, weaponDef) then
		return false, "ClassNotAllowed"
	end

	-- Always cancel active charge, live hitboxes, and disconnect previous weapon's passive hooks before binding the new weapon.
	cancelChargeInternal(entity.Id, "WeaponSwapped", nil)
	HitboxService:CancelEntityHitboxes(entity.Id)
	disconnectEntityWeaponHandles(entity.Id)

	entity.Equipped.WeaponId = weaponDef.Id
	entity.ComboStep = 0
	_equippedWeaponIdByEntityId[entity.Id] = weaponDef.Id

	if weaponDef.Bind ~= nil then
		local combatApi = api or Services.CombatAPI
		if combatApi == nil then
			entity.Equipped.WeaponId = nil
			_equippedWeaponIdByEntityId[entity.Id] = nil
			return false, "CombatAPINotRegistered"
		end
		local handles = weaponDef.Bind(entity, combatApi)
		_weaponHandlesByEntityId[entity.Id] = handles
	end

	PresentationBus:Emit("WeaponEquipped", {
		EntityId = entity.Id,
		WeaponId = weaponDef.Id,
		AnimKey = if weaponDef.Presentation ~= nil then weaponDef.Presentation.AnimKey else nil,
		VfxKey = if weaponDef.Presentation ~= nil then weaponDef.Presentation.VfxKey else nil,
		SfxKey = if weaponDef.Presentation ~= nil then weaponDef.Presentation.SfxKey else "Weapon_Equip",
	})

	return true, nil
end

function WeaponComboEngine:CleanupEntity(entityOrId: CombatTypes.Entity | string): ()
	local entityId = if typeof(entityOrId) == "string" then entityOrId else entityOrId.Id
	cancelChargeInternal(entityId, "EntityCleanup", nil)
	HitboxService:CancelEntityHitboxes(entityId)
	disconnectEntityWeaponHandles(entityId)
end

function WeaponComboEngine:CheckComboTimeout(entity: CombatTypes.Entity, now: number?): boolean
	local currentTime = getNow(now)
	if
		entity.ComboStep > 0
		and entity.LastAttackTime > 0
		and (currentTime - entity.LastAttackTime) >= CombatConstants.Combo.ResetTimeoutSeconds
	then
		entity.ComboStep = 0
		return true
	end
	return false
end

function WeaponComboEngine:ExecuteM1(
	entity: CombatTypes.Entity,
	origin: CFrame?,
	now: number?,
	targetPosition: Vector3?,
	facingDirectionXZ: Vector3?
): M1Result
	local currentTime = getNow(now)
	local canAct, blockReason = DefenseService:CanPerformAction(entity, currentTime, "M1")
	if not canAct then
		return {
			Success = false,
			Reason = blockReason,
			IsCritical = false,
			ComboStepExecuted = 0,
			NextComboStep = entity.ComboStep,
			Context = nil,
			TargetsHit = {},
			DamageResults = {},
			Timing = nil,
		}
	end

	local isLiveMode = HitboxService:HasLiveAdapter()
	if isLiveMode and (entity.CombatState == "Attacking" or entity.CombatState == "Casting" or entity.CombatState == "Charging") then
		return {
			Success = false,
			Reason = "Busy",
			IsCritical = false,
			ComboStepExecuted = 0,
			NextComboStep = entity.ComboStep,
			Context = nil,
			TargetsHit = {},
			DamageResults = {},
			Timing = nil,
		}
	end

	local weapon = WeaponComboEngine:GetWeaponDef(entity.Equipped.WeaponId)
	if weapon == nil or #weapon.ComboSteps == 0 then
		return {
			Success = false,
			Reason = "NoValidWeaponEquipped",
			IsCritical = false,
			ComboStepExecuted = 0,
			NextComboStep = entity.ComboStep,
			Context = nil,
			TargetsHit = {},
			DamageResults = {},
			Timing = nil,
		}
	end

	-- Reset combo chain if idle timeout elapsed.
	WeaponComboEngine:CheckComboTimeout(entity, currentTime)

	local nextStep = entity.ComboStep + 1
	local stepIndex = math.clamp(nextStep, 1, #weapon.ComboSteps)
	local stepDef = weapon.ComboSteps[stepIndex]
	local recoveryScale = getRecoveryScale(entity, currentTime)
	local attackSpeed = getAttackSpeed(entity, currentTime)
	local timing = scaleTimingByAttackSpeed(
		AnimationTimingProvider:GetStepTiming(stepDef, recoveryScale),
		attackSpeed
	)

	local ctx: CombatTypes.ActionContext = {
		Source = entity,
		ActionKind = "M1",
		WeaponId = weapon.Id,
		ComboStep = nextStep,
		RequiredComboSteps = #weapon.ComboSteps,
		DamageMult = stepDef.DamageMult,
		PoiseDamage = if stepDef.PoiseDamage ~= nil then stepDef.PoiseDamage else 10,
		IsCritical = false,
		ManaCost = 0,
		Cooldown = 0,
		WindupSeconds = timing.WindupSeconds,
		Hitbox = cloneHitboxSpec(stepDef.Hitbox),
		ExtraHits = 0,
		Cancelled = false,
		Presentation = clonePresentation(stepDef.Presentation),
		Tags = {},
	}

	-- Phase 1: ModifyM1 (Runes/Passives may adjust DamageMult, RequiredComboSteps, WindupSeconds, Hitbox, ExtraHits, etc.)
	entity.Bus.ModifyM1:Run(ctx)
	if ctx.Cancelled then
		return {
			Success = false,
			Reason = "Cancelled",
			IsCritical = false,
			ComboStepExecuted = 0,
			NextComboStep = entity.ComboStep,
			Context = ctx,
			TargetsHit = {},
			DamageResults = {},
			Timing = timing,
		}
	end

	local effectiveChainLength = math.max(1, math.floor(ctx.RequiredComboSteps or #weapon.ComboSteps))
	local finalRequiredSteps = effectiveChainLength
	local critCooldownActive = weapon.CriticalCooldown ~= nil
		and weapon.CriticalCooldown > 0
		and (entity.Cooldowns["Critical"] or 0) > currentTime

	local shouldTriggerCrit = (not critCooldownActive) and ((ctx.IsCritical == true) or (nextStep >= effectiveChainLength))
	local isCritical = false

	if shouldTriggerCrit then
		local preCritDamageMult = ctx.DamageMult
		local preCritPoise = ctx.PoiseDamage
		local preCritHitbox = ctx.Hitbox
		local preCritPresentation = ctx.Presentation
		local preCritCooldown = ctx.Cooldown

		local baseStepMult = stepDef.DamageMult
		local m1MultScale = if baseStepMult > 0 then (ctx.DamageMult / baseStepMult) else 1.0
		local baseCritPoise = math.floor((if stepDef.PoiseDamage ~= nil then stepDef.PoiseDamage else 10) * 1.5 + 0.5)

		ctx.ActionKind = "Critical"
		ctx.IsCritical = true
		ctx.DamageMult = weapon.CriticalDamageMult * m1MultScale
		ctx.PoiseDamage = math.max(ctx.PoiseDamage or 0, baseCritPoise)
		ctx.Hitbox = cloneHitboxSpec(weapon.CriticalHitbox)
		ctx.Presentation = clonePresentation(weapon.CriticalPresentation)
		ctx.Cooldown = weapon.CriticalCooldown or 0

		entity.Bus.ModifyCritical:Run(ctx)
		if ctx.Cancelled then
			return {
				Success = false,
				Reason = "Cancelled",
				IsCritical = false,
				ComboStepExecuted = 0,
				NextComboStep = entity.ComboStep,
				Context = ctx,
				TargetsHit = {},
				DamageResults = {},
				Timing = timing,
			}
		end

		local postCritRequired = math.max(1, math.floor(ctx.RequiredComboSteps or effectiveChainLength))
		finalRequiredSteps = postCritRequired
		if ctx.IsCritical == false or (postCritRequired > effectiveChainLength and nextStep < postCritRequired) then
			isCritical = false
			ctx.IsCritical = false
			ctx.ActionKind = "M1"
			ctx.DamageMult = preCritDamageMult
			ctx.PoiseDamage = preCritPoise
			ctx.Hitbox = preCritHitbox
			ctx.Presentation = preCritPresentation
			ctx.Cooldown = preCritCooldown
		else
			isCritical = true
		end
	end

	if ctx.ManaCost > 0 and not ManaService:SpendMana(entity, ctx.ManaCost) then
		return {
			Success = false,
			Reason = "InsufficientMana",
			IsCritical = false,
			ComboStepExecuted = 0,
			NextComboStep = entity.ComboStep,
			Context = ctx,
			TargetsHit = {},
			DamageResults = {},
			Timing = timing,
		}
	end

	entity.LastAttackTime = currentTime
	entity.LastCombatTime = currentTime

	if isCritical then
		entity.ComboStep = 0
		if ctx.Cooldown > 0 then
			local cdr = math.clamp(entity.CooldownReduction, 0, 0.80)
			entity.Cooldowns["Critical"] = currentTime + math.max(0, ctx.Cooldown * (1 - cdr))
		end
	else
		local nextCombo = nextStep
		if nextCombo >= #weapon.ComboSteps and nextCombo >= finalRequiredSteps then
			nextCombo = 0
		end
		entity.ComboStep = nextCombo
	end

	if entity.CombatState == "Dashing" then
		DefenseService:CancelDash(entity, "DashAttackCancel", currentTime)
	end

	local snappedFacingXZ = applyEntityFacingXZ(entity, facingDirectionXZ)
	entity.CombatState = "Attacking"

	local activeHand: CombatTypes.ActiveHand = stepDef.ActiveHand or "Right"
	local hitbox = ctx.Hitbox or (if isCritical then weapon.CriticalHitbox else stepDef.Hitbox)
	local explicitImpulse = stepDef.StepImpulse
	local stepDuration = stepDef.StepDuration or DEFAULT_STEP_DURATION
	local appliedImpulse: number? = nil
	if explicitImpulse ~= nil and explicitImpulse > 0 then
		appliedImpulse = explicitImpulse
	elseif isLiveMode and explicitImpulse == nil and hitbox.Shape ~= "Projectile" then
		appliedImpulse = if isCritical then DEFAULT_MELEE_CRIT_IMPULSE else DEFAULT_MELEE_M1_IMPULSE
	end

	entity.Bus.OnM1Start:Emit(ctx)

	PresentationBus:Emit(if isCritical then "WeaponCritical" else "WeaponM1", {
		EntityId = entity.Id,
		WeaponId = weapon.Id,
		ComboStep = nextStep,
		RequiredComboSteps = finalRequiredSteps,
		IsCritical = isCritical,
		ActiveHand = activeHand,
		FacingDirection = snappedFacingXZ,
		StepImpulse = appliedImpulse,
		StepDuration = if appliedImpulse ~= nil then stepDuration else nil,
		AttackSpeed = attackSpeed,
		WindupSeconds = ctx.WindupSeconds,
		ActiveSeconds = timing.ActiveSeconds,
		RecoverySeconds = timing.RecoverySeconds,
		TotalSeconds = ctx.WindupSeconds + timing.ActiveSeconds + timing.RecoverySeconds,
		AnimKey = ctx.Presentation.AnimKey,
		VfxKey = ctx.Presentation.VfxKey,
		SfxKey = ctx.Presentation.SfxKey,
	})

	-- Live player M1/Critical lunges execute client-side from the presentation payload
	-- (StepImpulse, StepDuration, FacingDirection) to eliminate server-vs-client rollback.
	-- Keep server-side StepLunge active for headless test entities and monsters/NPCs.
	local isLivePlayer = isLiveMode and entity.Kind == "Player"
	if appliedImpulse ~= nil and appliedImpulse > 0 and not isLivePlayer then
		MotionService:StepLunge(entity, snappedFacingXZ, appliedImpulse, stepDuration)
	end

	local attackPower = math.max(0, entity.Stats:Get("AttackPower", currentTime))
	local attackScale = attackPower / CombatConstants.Defaults.AttackPower
	local damageAmount = weapon.BaseDamage * attackScale * ctx.DamageMult
	local poiseDamage = if ctx.PoiseDamage ~= nil then ctx.PoiseDamage else 10
	local damageType = resolveWeaponDamageType(weapon)
	local totalPasses = 1 + math.max(0, math.floor(ctx.ExtraHits))

	local targetsHit: { CombatTypes.Entity } = {}
	local damageResults: { CombatTypes.DamageResult } = {}

	local function applyM1Hit(target: CombatTypes.Entity, hitTime: number?): ()
		local packetTags = cloneTags(ctx.Tags)
		local explicitNoManaGain = packetTags["NoManaGain"] == true
		local customManaGain = stepDef.ManaGain
		if customManaGain ~= nil then
			-- Suppress baseline ManaService GainOnHit so weapons with ManaGain < GainOnHit
			-- are never over-granted, then grant stepDef.ManaGain explicitly on result.Applied.
			packetTags["NoManaGain"] = true
			if not explicitNoManaGain and customManaGain > 0 then
				packetTags["CustomStepManaGain"] = true
			end
		end

		local packet: CombatTypes.DamagePacket = {
			Source = entity,
			Target = target,
			Amount = damageAmount,
			DamageType = damageType,
			PoiseDamage = poiseDamage,
			IsCritical = isCritical,
			CanParry = true,
			IgnoreShield = false,
			Cancelled = false,
			ActionKind = if isCritical then "Critical" else "M1",
			SourceId = weapon.Id,
			Presentation = clonePresentation(ctx.Presentation),
			Tags = packetTags,
		}

		local result = DamagePipeline:ApplyDamage(packet, hitTime)
		table.insert(targetsHit, target)
		table.insert(damageResults, result)

		if result.Applied and customManaGain ~= nil and not explicitNoManaGain and customManaGain > 0 then
			ManaService:AddMana(entity, customManaGain)
		end
	end

	if isLiveMode then
		local critEmitted = false
		local function emitCriticalOnce(): ()
			if isCritical and not critEmitted then
				critEmitted = true
				entity.Bus.OnCritical:Emit(ctx)
			end
		end

		if hitbox.Shape == "Projectile" then
			local projId = string.format("%s_%s", weapon.Id, if isCritical then "Crit" else ("M1_" .. tostring(nextStep)))
			for passIndex = 1, totalPasses do
				local isPrimaryPass = passIndex == 1
				local passWindup = ctx.WindupSeconds + (passIndex - 1) * 0.08
				HitboxService:LaunchProjectile({
					Source = entity,
					Spec = hitbox,
					Origin = origin,
					TargetPosition = targetPosition,
					WindupSeconds = passWindup,
					ProjectileId = projId,
					VfxKey = ctx.Presentation.VfxKey,
					SfxKey = ctx.Presentation.SfxKey,
					OnLaunch = if isPrimaryPass
						then function(): ()
							emitCriticalOnce()
							task.delay(math.max(0.02, timing.ActiveSeconds), function()
								if entity.CombatState == "Attacking" then
									entity.CombatState = "Idle"
								end
							end)
						end
						else nil,
					OnTargetHit = function(target: CombatTypes.Entity, _hitPos: Vector3): ()
						applyM1Hit(target, nil)
					end,
					OnComplete = if isPrimaryPass
						then function(cancelled: boolean): ()
							if cancelled and entity.CombatState == "Attacking" then
								entity.CombatState = "Idle"
							end
						end
						else nil,
				})
			end
		else
			HitboxService:ExecuteMeleeWindow({
				Source = entity,
				Spec = hitbox,
				Origin = origin,
				WindupSeconds = ctx.WindupSeconds,
				ActiveSeconds = timing.ActiveSeconds,
				RecoverySeconds = timing.RecoverySeconds,
				ActionKind = if isCritical then "Critical" else "M1",
				WeaponId = weapon.Id,
				ActiveHand = activeHand,
				Presentation = ctx.Presentation,
				TotalPasses = totalPasses,
				OnActiveStart = emitCriticalOnce,
				OnTargetHit = function(target: CombatTypes.Entity, _hitPos: Vector3): ()
					applyM1Hit(target, nil)
				end,
				OnComplete = function(_cancelled: boolean): ()
					if entity.CombatState == "Attacking" then
						entity.CombatState = "Idle"
					end
				end,
			})
		end

		return {
			Success = true,
			Reason = nil,
			IsCritical = isCritical,
			ComboStepExecuted = nextStep,
			NextComboStep = entity.ComboStep,
			Context = ctx,
			TargetsHit = targetsHit,
			DamageResults = damageResults,
			Timing = timing,
		}
	end

	for _ = 1, totalPasses do
		local foundTargets = HitboxService:Query(entity, hitbox, origin)
		for _, target in ipairs(foundTargets) do
			applyM1Hit(target, currentTime)
		end
	end

	if isCritical then
		entity.Bus.OnCritical:Emit(ctx)
	end

	if entity.CombatState == "Attacking" then
		entity.CombatState = "Idle"
	end

	return {
		Success = true,
		Reason = nil,
		IsCritical = isCritical,
		ComboStepExecuted = nextStep,
		NextComboStep = entity.ComboStep,
		Context = ctx,
		TargetsHit = targetsHit,
		DamageResults = damageResults,
		Timing = timing,
	}
end

local function emptyM2Result(reason: string?, ctx: CombatTypes.ActionContext?, timing: AnimationTimingProvider.TimingWindow?): M2Result
	return {
		Success = false,
		Reason = reason,
		Context = ctx,
		TargetsHit = {},
		DamageResults = {},
		Timing = timing,
		ChargeRatio = nil,
		TierIndex = nil,
	}
end

local function mergeDeclarativeProjectileSpec(
	baseSpec: CombatTypes.HitboxSpec,
	decl: CombatTypes.DeclarativeProjectileSpec
): CombatTypes.HitboxSpec
	local merged = cloneHitboxSpec(baseSpec)
	if decl.PierceEnemies ~= nil then
		merged.PierceEnemies = decl.PierceEnemies
	end
	if decl.PierceWalls ~= nil then
		merged.PierceWalls = decl.PierceWalls
	end
	if decl.LifetimeSeconds ~= nil then
		merged.LifetimeSeconds = decl.LifetimeSeconds
	end
	if decl.FadeStartSeconds ~= nil then
		merged.FadeStartSeconds = decl.FadeStartSeconds
	end
	if decl.VisualStyle ~= nil then
		merged.VisualStyle = decl.VisualStyle
	end
	if decl.Width ~= nil then
		merged.Width = decl.Width
	end
	return merged
end

local function executeM2Internal(
	entity: CombatTypes.Entity,
	origin: CFrame?,
	now: number?,
	api: CombatTypes.CombatAPI?,
	targetPosition: Vector3?,
	chargeRatio: number?,
	tierIndex: number?,
	releaseAnimKey: string?,
	facingDirectionXZ: Vector3?
): M2Result
	local currentTime = getNow(now)
	local canAct, blockReason = DefenseService:CanPerformAction(entity, currentTime, "M2")
	if not canAct then
		return emptyM2Result(blockReason, nil, nil)
	end

	local isLiveMode = HitboxService:HasLiveAdapter()
	if isLiveMode and (entity.CombatState == "Attacking" or entity.CombatState == "Casting") then
		return emptyM2Result("Busy", nil, nil)
	end

	local weapon = WeaponComboEngine:GetWeaponDef(entity.Equipped.WeaponId)
	if weapon == nil then
		return emptyM2Result("NoValidWeaponEquipped", nil, nil)
	end

	if (entity.Cooldowns["M2"] or 0) > currentTime then
		return emptyM2Result("OnCooldown", nil, nil)
	end

	local recoveryScale = getRecoveryScale(entity, currentTime)
	local attackSpeed = getAttackSpeed(entity, currentTime)
	local timing = scaleTimingByAttackSpeed(
		AnimationTimingProvider:GetTimingByAnimKey(weapon.M2Presentation.AnimKey, {
			WindupSeconds = 0.20,
			ActiveSeconds = 0.14,
			RecoverySeconds = 0.25,
		}, recoveryScale),
		attackSpeed
	)

	local baseDamageMult = if weapon.M2DamageMult ~= nil then weapon.M2DamageMult else 1.5
	local basePoiseDamage = if weapon.M2PoiseDamage ~= nil then weapon.M2PoiseDamage else 25
	local chargeCfg = weapon.ChargeM2
	local clampedRatio: number? = if chargeRatio ~= nil then math.clamp(chargeRatio, 0, 1) else nil
	if clampedRatio ~= nil and chargeCfg ~= nil then
		local dmgScale = lerpNumber(chargeCfg.DamageMultMin or 1.0, chargeCfg.DamageMultMax or 1.0, clampedRatio)
		local poiseScale = lerpNumber(chargeCfg.PoiseMultMin or 1.0, chargeCfg.PoiseMultMax or 1.0, clampedRatio)
		baseDamageMult *= dmgScale
		basePoiseDamage *= poiseScale
	end

	local presentation = clonePresentation(weapon.M2Presentation)
	if releaseAnimKey ~= nil and releaseAnimKey ~= "" then
		presentation.AnimKey = releaseAnimKey
	end

	local ctx: CombatTypes.ActionContext = {
		Source = entity,
		ActionKind = "M2",
		WeaponId = weapon.Id,
		ComboStep = entity.ComboStep,
		RequiredComboSteps = #weapon.ComboSteps,
		DamageMult = baseDamageMult,
		PoiseDamage = basePoiseDamage,
		IsCritical = false,
		ManaCost = weapon.M2ManaCost,
		Cooldown = weapon.M2Cooldown,
		WindupSeconds = timing.WindupSeconds,
		Hitbox = cloneHitboxSpec(weapon.M2Hitbox),
		ExtraHits = 0,
		Cancelled = false,
		Presentation = presentation,
		Tags = {},
	}

	entity.Bus.ModifyM2:Run(ctx)
	if ctx.Cancelled then
		return emptyM2Result("Cancelled", ctx, timing)
	end

	if ctx.ManaCost > 0 and not ManaService:SpendMana(entity, ctx.ManaCost) then
		return emptyM2Result("InsufficientMana", ctx, timing)
	end

	if entity.CombatState == "Dashing" then
		DefenseService:CancelDash(entity, "DashAttackCancel", currentTime)
	end

	local snappedFacingXZ = applyEntityFacingXZ(entity, facingDirectionXZ)

	local cdr = math.clamp(entity.CooldownReduction, 0, 0.80)
	local effectiveCooldown = math.max(0, ctx.Cooldown * (1 - cdr))
	entity.Cooldowns["M2"] = currentTime + effectiveCooldown
	entity.LastCombatTime = currentTime
	entity.CombatState = "Casting"

	local targetsHit: { CombatTypes.Entity } = {}
	local damageResults: { CombatTypes.DamageResult } = {}
	local launchedAsync = false
	local combatApi: CombatTypes.CombatAPI = if api ~= nil then api else Services:GetCombatAPI()
	local attackPower = math.max(0, entity.Stats:Get("AttackPower", currentTime))
	local attackScale = attackPower / CombatConstants.Defaults.AttackPower
	local damageAmount = weapon.BaseDamage * attackScale * ctx.DamageMult
	local poiseDamage = if ctx.PoiseDamage ~= nil then ctx.PoiseDamage else basePoiseDamage
	local damageType = resolveWeaponDamageType(weapon)
	local totalPasses = 1 + math.max(0, math.floor(ctx.ExtraHits))
	local activeHand: CombatTypes.ActiveHand = if weapon.WieldMode == "Dual" then "Both" else "Right"

	local function applyDeclarativeM2Hit(target: CombatTypes.Entity, hitTime: number?): ()
		local m2Tags = cloneTags(ctx.Tags)
		m2Tags["NoManaGain"] = true
		local packet: CombatTypes.DamagePacket = {
			Source = entity,
			Target = target,
			Amount = damageAmount,
			DamageType = damageType,
			PoiseDamage = poiseDamage,
			IsCritical = ctx.IsCritical == true,
			CanParry = true,
			IgnoreShield = false,
			Cancelled = false,
			ActionKind = "M2",
			SourceId = weapon.Id,
			Presentation = clonePresentation(ctx.Presentation),
			Tags = m2Tags,
		}
		local result = DamagePipeline:ApplyDamage(packet, hitTime)
		table.insert(targetsHit, target)
		table.insert(damageResults, result)
	end

	if weapon.OnM2Release ~= nil then
		local abilityCtx = AbilityContext.new(entity, combatApi, {
			SourceId = weapon.Id,
			ActionKind = "M2",
			Element = damageType,
			PowerMult = ctx.DamageMult,
			TargetPosition = targetPosition,
			Presentation = clonePresentation(ctx.Presentation),
			Tags = cloneTags(ctx.Tags),
		})

		-- Bridge transient ModifyM2 tags (e.g., Backstep) cleanly for the synchronous OnM2Release call.
		local injectedTags: { string } = {}
		for tagKey, tagVal in pairs(ctx.Tags) do
			if tagVal == true and entity.Tags[tagKey] == nil then
				entity.Tags[tagKey] = true
				table.insert(injectedTags, tagKey)
			end
		end

		local effectiveRatio = clampedRatio or 0
		local effectiveTier = tierIndex or 0
		local ok, err = pcall(weapon.OnM2Release, abilityCtx, effectiveRatio, effectiveTier)

		for _, tagKey in ipairs(injectedTags) do
			entity.Tags[tagKey] = nil
		end
		if not ok then
			error(err, 0)
		end
	elseif weapon.M2Projectile ~= nil then
		local decl = weapon.M2Projectile
		local projSpec = mergeDeclarativeProjectileSpec(ctx.Hitbox or decl.Spec, decl)
		if isLiveMode then
			launchedAsync = true
			for passIndex = 1, totalPasses do
				local isPrimary = passIndex == 1
				HitboxService:LaunchProjectile({
					Source = entity,
					Spec = projSpec,
					Origin = origin or decl.Origin,
					TargetPosition = targetPosition or decl.TargetPosition,
					WindupSeconds = (decl.WindupSeconds or ctx.WindupSeconds) + (passIndex - 1) * 0.12,
					ProjectileId = decl.ProjectileId or (weapon.Id .. "_M2"),
					VfxKey = decl.VfxKey or ctx.Presentation.VfxKey,
					SfxKey = decl.SfxKey or ctx.Presentation.SfxKey,
					PierceEnemies = decl.PierceEnemies,
					PierceWalls = decl.PierceWalls,
					LifetimeSeconds = decl.LifetimeSeconds,
					FadeStartSeconds = decl.FadeStartSeconds,
					VisualStyle = decl.VisualStyle,
					Width = decl.Width,
					OnLaunch = if isPrimary
						then function(): ()
							if decl.OnLaunch ~= nil then
								decl.OnLaunch()
							end
							task.delay(math.max(0.02, timing.ActiveSeconds), function()
								if entity.CombatState == "Casting" then
									entity.CombatState = "Idle"
								end
							end)
						end
						else nil,
					OnTargetHit = function(target: CombatTypes.Entity, hitPos: Vector3): ()
						if decl.OnTargetHit ~= nil then
							decl.OnTargetHit(target, hitPos)
						else
							applyDeclarativeM2Hit(target, nil)
						end
					end,
					OnComplete = if isPrimary
						then function(cancelled: boolean): ()
							if decl.OnComplete ~= nil then
								decl.OnComplete(cancelled)
							end
							if cancelled and entity.CombatState == "Casting" then
								entity.CombatState = "Idle"
							end
						end
						else nil,
				})
			end
		else
			for _ = 1, totalPasses do
				local foundTargets = HitboxService:Query(entity, projSpec, origin or decl.Origin)
				for _, target in ipairs(foundTargets) do
					if decl.OnTargetHit ~= nil then
						decl.OnTargetHit(target, target.CFrame.Position)
					else
						applyDeclarativeM2Hit(target, currentTime)
					end
				end
			end
		end
	elseif not isLiveMode and weapon.OnM2Cast ~= nil then
		weapon.OnM2Cast(ctx, combatApi)
	else
		local hitbox = ctx.Hitbox or weapon.M2Hitbox
		if isLiveMode then
			if hitbox.Shape == "Projectile" then
				launchedAsync = true
				for passIndex = 1, totalPasses do
					local isPrimary = passIndex == 1
					HitboxService:LaunchProjectile({
						Source = entity,
						Spec = hitbox,
						Origin = origin,
						TargetPosition = targetPosition,
						WindupSeconds = ctx.WindupSeconds + (passIndex - 1) * 0.12,
						ProjectileId = weapon.Id .. "_M2",
						VfxKey = ctx.Presentation.VfxKey,
						SfxKey = ctx.Presentation.SfxKey,
						OnLaunch = if isPrimary
							then function(): ()
								task.delay(math.max(0.02, timing.ActiveSeconds), function()
									if entity.CombatState == "Casting" then
										entity.CombatState = "Idle"
									end
								end)
							end
							else nil,
						OnTargetHit = function(target: CombatTypes.Entity, _hitPos: Vector3): ()
							applyDeclarativeM2Hit(target, nil)
						end,
						OnComplete = if isPrimary
							then function(cancelled: boolean): ()
								if cancelled and entity.CombatState == "Casting" then
									entity.CombatState = "Idle"
								end
							end
							else nil,
					})
				end
			elseif hitbox.Shape == "Sphere" then
				for _ = 1, totalPasses do
					local foundTargets = HitboxService:Query(entity, hitbox, origin)
					for _, target in ipairs(foundTargets) do
						applyDeclarativeM2Hit(target, nil)
					end
				end
			else
				launchedAsync = true
				HitboxService:ExecuteMeleeWindow({
					Source = entity,
					Spec = hitbox,
					Origin = origin,
					WindupSeconds = ctx.WindupSeconds,
					ActiveSeconds = timing.ActiveSeconds,
					RecoverySeconds = timing.RecoverySeconds,
					ActionKind = "M2",
					WeaponId = weapon.Id,
					ActiveHand = activeHand,
					Presentation = ctx.Presentation,
					TotalPasses = totalPasses,
					OnTargetHit = function(target: CombatTypes.Entity, _hitPos: Vector3): ()
						applyDeclarativeM2Hit(target, nil)
					end,
					OnComplete = function(_cancelled: boolean): ()
						if entity.CombatState == "Casting" then
							entity.CombatState = "Idle"
						end
					end,
				})
			end
		else
			for _ = 1, totalPasses do
				local foundTargets = HitboxService:Query(entity, hitbox, origin)
				for _, target in ipairs(foundTargets) do
					applyDeclarativeM2Hit(target, currentTime)
				end
			end
		end
	end

	entity.Bus.OnM2Cast:Emit(ctx)

	PresentationBus:Emit("WeaponM2", {
		EntityId = entity.Id,
		WeaponId = weapon.Id,
		ManaCost = ctx.ManaCost,
		Cooldown = effectiveCooldown,
		AttackSpeed = attackSpeed,
		WindupSeconds = ctx.WindupSeconds,
		ActiveSeconds = timing.ActiveSeconds,
		RecoverySeconds = timing.RecoverySeconds,
		TotalSeconds = ctx.WindupSeconds + timing.ActiveSeconds + timing.RecoverySeconds,
		ActiveHand = activeHand,
		FacingDirection = snappedFacingXZ,
		ChargeRatio = clampedRatio,
		TierIndex = tierIndex,
		AnimKey = ctx.Presentation.AnimKey,
		VfxKey = ctx.Presentation.VfxKey,
		SfxKey = ctx.Presentation.SfxKey,
	})

	if not launchedAsync and entity.CombatState == "Casting" then
		entity.CombatState = "Idle"
	end

	return {
		Success = true,
		Reason = nil,
		Context = ctx,
		TargetsHit = targetsHit,
		DamageResults = damageResults,
		Timing = timing,
		ChargeRatio = clampedRatio,
		TierIndex = tierIndex,
	}
end

function WeaponComboEngine:ExecuteM2(
	entity: CombatTypes.Entity,
	origin: CFrame?,
	now: number?,
	api: CombatTypes.CombatAPI?,
	targetPosition: Vector3?,
	facingDirectionXZ: Vector3?
): M2Result
	if _chargeByEntityId[entity.Id] ~= nil then
		cancelChargeInternal(entity.Id, "ReplacedByInstantM2", now)
	end
	return executeM2Internal(entity, origin, now, api, targetPosition, nil, nil, nil, facingDirectionXZ)
end

function WeaponComboEngine:StartM2Charge(
	entity: CombatTypes.Entity,
	origin: CFrame?,
	now: number?,
	api: CombatTypes.CombatAPI?,
	targetPosition: Vector3?,
	facingDirectionXZ: Vector3?
): M2Result
	local currentTime = getNow(now)
	local weapon = WeaponComboEngine:GetWeaponDef(entity.Equipped.WeaponId)
	if weapon == nil then
		return emptyM2Result("NoValidWeaponEquipped", nil, nil)
	end

	local chargeCfg = weapon.ChargeM2
	if chargeCfg == nil or chargeCfg.MaxChargeSeconds <= 0 then
		return WeaponComboEngine:ExecuteM2(entity, origin, currentTime, api, targetPosition, facingDirectionXZ)
	end

	if reconcileChargeState(entity, currentTime) ~= nil then
		return emptyM2Result("AlreadyCharging", nil, nil)
	end

	local canAct, blockReason = DefenseService:CanPerformAction(entity, currentTime, "M2Start")
	if not canAct then
		return emptyM2Result(blockReason, nil, nil)
	end

	local isLiveMode = HitboxService:HasLiveAdapter()
	if isLiveMode and (entity.CombatState == "Attacking" or entity.CombatState == "Casting") then
		return emptyM2Result("Busy", nil, nil)
	end

	if (entity.Cooldowns["M2"] or 0) > currentTime then
		return emptyM2Result("OnCooldown", nil, nil)
	end

	if weapon.M2ManaCost > 0 and entity.Mana + EPSILON < weapon.M2ManaCost then
		return emptyM2Result("InsufficientMana", nil, nil)
	end

	if entity.CombatState == "Dashing" then
		DefenseService:CancelDash(entity, "DashAttackCancel", currentTime)
	end
	local snappedFacingXZ = applyEntityFacingXZ(entity, facingDirectionXZ)

	local tiers = normalizeTiers(chargeCfg.Tiers)
	local colorStart = chargeCfg.ChargeColorStart or DEFAULT_CHARGE_COLOR_START
	local colorMax = chargeCfg.ChargeColorMax or DEFAULT_CHARGE_COLOR_MAX
	local moveSpeedMult = if chargeCfg.MoveSpeedMultiplier ~= nil
		then math.clamp(chargeCfg.MoveSpeedMultiplier, 0, 1.5)
		else 0.55
	local interruptPolicy: CombatTypes.ChargeInterruptPolicy = chargeCfg.InterruptPolicy or "AnyHit"
	local allowDashCancel = if chargeCfg.AllowDashCancel ~= nil then chargeCfg.AllowDashCancel else true
	local chargeAnimKey = chargeCfg.ChargeAnimKey or (weapon.Id .. "_M2_Charge")

	entity.CombatState = "Charging"
	_chargeByEntityId[entity.Id] = {
		Entity = entity,
		EntityId = entity.Id,
		WeaponId = weapon.Id,
		Config = chargeCfg,
		StartedAt = currentTime,
		Elapsed = 0,
		MaxChargeSeconds = chargeCfg.MaxChargeSeconds,
		MinChargeSeconds = math.max(0, chargeCfg.MinChargeSeconds or 0),
		AutoReleaseAtMax = chargeCfg.AutoReleaseAtMax == true,
		InterruptPolicy = interruptPolicy,
		AllowDashCancel = allowDashCancel,
		MoveSpeedMultiplier = moveSpeedMult,
		Tiers = tiers,
		CurrentTierIndex = 0,
		Origin = origin,
		TargetPosition = targetPosition,
		Api = api,
		ChargeColorStart = colorStart,
		ChargeColorMax = colorMax,
	}

	PresentationBus:Emit("M2ChargeStart", {
		EntityId = entity.Id,
		WeaponId = weapon.Id,
		MaxChargeSeconds = chargeCfg.MaxChargeSeconds,
		MinChargeSeconds = math.max(0, chargeCfg.MinChargeSeconds or 0),
		Tiers = table.clone(tiers),
		MoveSpeedMultiplier = moveSpeedMult,
		FacingDirection = snappedFacingXZ,
		ChargeColorStart = colorStart,
		ChargeColorMax = colorMax,
		ChargeVfxStyle = chargeCfg.ChargeVfxStyle or "Default",
		AnimKey = chargeAnimKey,
		VfxKey = chargeCfg.ChargeVfxStyle or "M2_Charge",
		SfxKey = "M2_ChargeLoop",
	})

	return {
		Success = true,
		Reason = nil,
		Context = nil,
		TargetsHit = {},
		DamageResults = {},
		Timing = nil,
		ChargeRatio = 0,
		TierIndex = 0,
	}
end

function WeaponComboEngine:ReleaseM2Charge(
	entity: CombatTypes.Entity,
	origin: CFrame?,
	now: number?,
	api: CombatTypes.CombatAPI?,
	targetPosition: Vector3?,
	facingDirectionXZ: Vector3?
): M2Result
	local currentTime = getNow(now)
	local state = _chargeByEntityId[entity.Id]
	if state == nil then
		return emptyM2Result("NotCharging", nil, nil)
	end

	local ratio = computeChargeRatio(state, currentTime)
	local tierIdx = computeTierIndex(state.Tiers, ratio)
	_chargeByEntityId[entity.Id] = nil

	if entity.CombatState == "Dead" or entity.HP <= 0 then
		PresentationBus:Emit("M2ChargeCancel", {
			EntityId = entity.Id,
			WeaponId = state.WeaponId,
			Reason = "Dead",
			ChargeRatio = ratio,
			SfxKey = "M2_ChargeCancel",
		})
		return emptyM2Result("Dead", nil, nil)
	end

	if StatusEffectService:IsControlLocked(entity, currentTime) then
		if entity.CombatState == "Charging" then
			entity.CombatState = "Idle"
		end
		PresentationBus:Emit("M2ChargeCancel", {
			EntityId = entity.Id,
			WeaponId = state.WeaponId,
			Reason = "ControlLocked",
			ChargeRatio = ratio,
			SfxKey = "M2_ChargeCancel",
		})
		return emptyM2Result("ControlLocked", nil, nil)
	end

	if entity.CombatState == "Charging" then
		entity.CombatState = "Idle"
	end

	local execOrigin = if origin ~= nil then origin else state.Origin
	local execTarget = if targetPosition ~= nil then targetPosition else state.TargetPosition
	local execApi = if api ~= nil then api else state.Api

	return executeM2Internal(
		entity,
		execOrigin,
		currentTime,
		execApi,
		execTarget,
		ratio,
		tierIdx,
		state.Config.ReleaseAnimKey,
		facingDirectionXZ
	)
end

function WeaponComboEngine:Tick(dt: number, now: number?): ()
	if next(_chargeByEntityId) == nil then
		return
	end

	local useClock = isClockDriven(now)
	local currentTime = getNow(now)
	local stepDt = math.max(0, dt)

	local snapshot: { ChargeState } = {}
	for _, state in pairs(_chargeByEntityId) do
		table.insert(snapshot, state)
	end

	for _, state in ipairs(snapshot) do
		if _chargeByEntityId[state.EntityId] ~= state then
			continue
		end

		local entity = state.Entity
		if entity.CombatState == "Dead" or entity.HP <= 0 then
			cancelChargeInternal(state.EntityId, "Dead", currentTime)
			continue
		end
		if StatusEffectService:IsControlLocked(entity, currentTime) then
			cancelChargeInternal(state.EntityId, "ControlLocked", currentTime)
			continue
		end
		if entity.CombatState ~= "Charging" then
			cancelChargeInternal(state.EntityId, "StateChanged", currentTime)
			continue
		end

		if not useClock then
			state.Elapsed += stepDt
		end

		local ratio = computeChargeRatio(state, now)
		local nextTier = computeTierIndex(state.Tiers, ratio)
		if nextTier > state.CurrentTierIndex then
			for tier = state.CurrentTierIndex + 1, nextTier do
				local isMax = ratio >= 1.0 - 1e-5 or tier >= #state.Tiers
				PresentationBus:Emit("M2ChargeTier", {
					EntityId = state.EntityId,
					WeaponId = state.WeaponId,
					TierIndex = tier,
					ChargeRatio = ratio,
					IsMax = isMax,
					Color = state.ChargeColorStart:Lerp(state.ChargeColorMax, ratio),
					VfxKey = state.Config.ChargeVfxStyle or "Charge_Tier_Pulse",
					SfxKey = "M2_ChargeTier",
				})
			end
			state.CurrentTierIndex = nextTier
		end

		if state.AutoReleaseAtMax and ratio >= 1.0 - 1e-5 then
			WeaponComboEngine:ReleaseM2Charge(entity, state.Origin, currentTime, state.Api, state.TargetPosition)
		end
	end
end

function WeaponComboEngine:Reset(): ()
	for entityId in pairs(_weaponHandlesByEntityId) do
		disconnectEntityWeaponHandles(entityId)
	end
	table.clear(_weaponHandlesByEntityId)
	table.clear(_equippedWeaponIdByEntityId)
	table.clear(_chargeByEntityId)
	_clockOverride = nil
end

-- Register charge cancel & interrupt hooks once (survives Reset() with zero cyclic requires).
DefenseService:SetChargeCancelHandlers(
	function(entity: CombatTypes.Entity, reason: string): boolean
		local state = _chargeByEntityId[entity.Id]
		if state == nil then
			return true
		end
		if reason == "DashCancel" or reason == "ParryCancel" then
			return state.AllowDashCancel
		end
		if reason == "PoiseBreak" and state.InterruptPolicy == "Uninterruptible" then
			return false
		end
		return true
	end,
	function(entity: CombatTypes.Entity, reason: string, now: number?): boolean
		local state = _chargeByEntityId[entity.Id]
		if state == nil then
			return false
		end
		if reason == "PoiseBreak" and state.InterruptPolicy == "Uninterruptible" then
			return false
		end
		if (reason == "DashCancel" or reason == "ParryCancel") and not state.AllowDashCancel then
			return false
		end
		return cancelChargeInternal(entity.Id, reason, now)
	end
)

DamagePipeline:SetChargeInterruptHandler(
	function(
		target: CombatTypes.Entity,
		poiseBroken: boolean,
		targetKilled: boolean,
		_finalDamage: number,
		now: number?
	): ()
		local state = _chargeByEntityId[target.Id]
		if state == nil then
			return
		end
		if targetKilled then
			cancelChargeInternal(target.Id, "Dead", now)
			return
		end
		if state.InterruptPolicy == "AnyHit" then
			cancelChargeInternal(target.Id, "InterruptedByHit", now)
		elseif state.InterruptPolicy == "PoiseBreakOnly" and poiseBroken then
			cancelChargeInternal(target.Id, "PoiseBreak", now)
		end
	end
)

return WeaponComboEngine
