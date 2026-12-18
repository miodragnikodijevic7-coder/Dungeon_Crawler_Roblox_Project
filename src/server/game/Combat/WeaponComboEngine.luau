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

local AnimationTimingProvider = require(script.Parent.AnimationTimingProvider)
local DamagePipeline = require(script.Parent.DamagePipeline)
local DefenseService = require(script.Parent.DefenseService)
local HitboxService = require(script.Parent.HitboxService)
local ManaService = require(script.Parent.ManaService)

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
}

local _weaponHandlesByEntityId: { [string]: { CombatTypes.DisconnectHandle } } = {}
local _equippedWeaponIdByEntityId: { [string]: string } = {}
local _clockOverride: (() -> number)? = nil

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

local WeaponComboEngine = {}

function WeaponComboEngine:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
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

	-- Always cancel active live hitboxes and disconnect previous weapon's passive hooks before binding the new weapon.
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
	targetPosition: Vector3?
): M1Result
	local currentTime = getNow(now)
	local canAct, blockReason = DefenseService:CanPerformAction(entity, currentTime)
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
	if isLiveMode and (entity.CombatState == "Attacking" or entity.CombatState == "Casting") then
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

	entity.CombatState = "Attacking"

	entity.Bus.OnM1Start:Emit(ctx)

	PresentationBus:Emit(if isCritical then "WeaponCritical" else "WeaponM1", {
		EntityId = entity.Id,
		WeaponId = weapon.Id,
		ComboStep = nextStep,
		RequiredComboSteps = finalRequiredSteps,
		IsCritical = isCritical,
		AttackSpeed = attackSpeed,
		WindupSeconds = ctx.WindupSeconds,
		ActiveSeconds = timing.ActiveSeconds,
		RecoverySeconds = timing.RecoverySeconds,
		TotalSeconds = ctx.WindupSeconds + timing.ActiveSeconds + timing.RecoverySeconds,
		AnimKey = ctx.Presentation.AnimKey,
		VfxKey = ctx.Presentation.VfxKey,
		SfxKey = ctx.Presentation.SfxKey,
	})

	local hitbox = ctx.Hitbox or (if isCritical then weapon.CriticalHitbox else stepDef.Hitbox)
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

type CapturedM2Query = {
	Spec: CombatTypes.HitboxSpec,
	Origin: CFrame?,
	Packets: { CombatTypes.DamagePacket },
}

local function clonePacketForTarget(
	template: CombatTypes.DamagePacket,
	target: CombatTypes.Entity
): CombatTypes.DamagePacket
	return {
		Source = template.Source,
		Target = target,
		Amount = template.Amount,
		DamageType = template.DamageType,
		PoiseDamage = template.PoiseDamage,
		IsCritical = template.IsCritical,
		CanParry = template.CanParry,
		IgnoreShield = template.IgnoreShield,
		Cancelled = template.Cancelled,
		ActionKind = template.ActionKind,
		SourceId = template.SourceId,
		Presentation = clonePresentation(template.Presentation),
		Tags = cloneTags(template.Tags),
	}
end

function WeaponComboEngine:ExecuteM2(
	entity: CombatTypes.Entity,
	origin: CFrame?,
	now: number?,
	api: CombatTypes.CombatAPI?,
	targetPosition: Vector3?
): M2Result
	local currentTime = getNow(now)
	local canAct, blockReason = DefenseService:CanPerformAction(entity, currentTime)
	if not canAct then
		return {
			Success = false,
			Reason = blockReason,
			Context = nil,
			TargetsHit = {},
			DamageResults = {},
			Timing = nil,
		}
	end

	local isLiveMode = HitboxService:HasLiveAdapter()
	if isLiveMode and (entity.CombatState == "Attacking" or entity.CombatState == "Casting") then
		return {
			Success = false,
			Reason = "Busy",
			Context = nil,
			TargetsHit = {},
			DamageResults = {},
			Timing = nil,
		}
	end

	local weapon = WeaponComboEngine:GetWeaponDef(entity.Equipped.WeaponId)
	if weapon == nil then
		return {
			Success = false,
			Reason = "NoValidWeaponEquipped",
			Context = nil,
			TargetsHit = {},
			DamageResults = {},
			Timing = nil,
		}
	end

	if (entity.Cooldowns["M2"] or 0) > currentTime then
		return {
			Success = false,
			Reason = "OnCooldown",
			Context = nil,
			TargetsHit = {},
			DamageResults = {},
			Timing = nil,
		}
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

	local ctx: CombatTypes.ActionContext = {
		Source = entity,
		ActionKind = "M2",
		WeaponId = weapon.Id,
		ComboStep = entity.ComboStep,
		RequiredComboSteps = #weapon.ComboSteps,
		DamageMult = if weapon.M2DamageMult ~= nil then weapon.M2DamageMult else 1.5,
		PoiseDamage = if weapon.M2PoiseDamage ~= nil then weapon.M2PoiseDamage else 25,
		IsCritical = false,
		ManaCost = weapon.M2ManaCost,
		Cooldown = weapon.M2Cooldown,
		WindupSeconds = timing.WindupSeconds,
		Hitbox = cloneHitboxSpec(weapon.M2Hitbox),
		ExtraHits = 0,
		Cancelled = false,
		Presentation = clonePresentation(weapon.M2Presentation),
		Tags = {},
	}

	entity.Bus.ModifyM2:Run(ctx)
	if ctx.Cancelled then
		return {
			Success = false,
			Reason = "Cancelled",
			Context = ctx,
			TargetsHit = {},
			DamageResults = {},
			Timing = timing,
		}
	end

	if ctx.ManaCost > 0 and not ManaService:SpendMana(entity, ctx.ManaCost) then
		return {
			Success = false,
			Reason = "InsufficientMana",
			Context = ctx,
			TargetsHit = {},
			DamageResults = {},
			Timing = timing,
		}
	end

	local cdr = math.clamp(entity.CooldownReduction, 0, 0.80)
	local effectiveCooldown = math.max(0, ctx.Cooldown * (1 - cdr))
	entity.Cooldowns["M2"] = currentTime + effectiveCooldown
	entity.LastCombatTime = currentTime
	entity.CombatState = "Casting"

	local targetsHit: { CombatTypes.Entity } = {}
	local damageResults: { CombatTypes.DamageResult } = {}
	local lungeDisplacement: Vector3? = nil

	if isLiveMode then
		local launchedAsync = false

		if weapon.OnM2Cast ~= nil then
			local combatApi: CombatTypes.CombatAPI = if api ~= nil then api else Services:GetCombatAPI()
			local sentinel = ({
				Id = "__LiveCaptureSentinel",
				Kind = "Monster",
				Team = "Enemies",
				HP = 100,
				MaxHP = 100,
				Shield = 0,
				Mana = 0,
				MaxMana = 0,
				Poise = 100,
				MaxPoise = 100,
				CFrame = entity.CFrame,
				CombatState = "Idle",
				Tags = {},
			} :: unknown) :: CombatTypes.Entity

			local capturedQueries: { CapturedM2Query } = {}
			local currentCapture: CapturedM2Query? = nil

			local captureApi: CombatTypes.CombatAPI = {
				ApplyDamage = function(
					_self: CombatTypes.CombatAPI,
					packet: CombatTypes.DamagePacket
				): CombatTypes.DamageResult
					if packet.Target == sentinel and currentCapture ~= nil then
						table.insert(currentCapture.Packets, clonePacketForTarget(packet, sentinel))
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
					return combatApi:ApplyDamage(packet)
				end,
				QueryHitbox = function(
					_self: CombatTypes.CombatAPI,
					source: CombatTypes.Entity,
					spec: CombatTypes.HitboxSpec,
					queryOrigin: CFrame?
				): { CombatTypes.Entity }
					if spec.Shape == "Sphere" then
						return combatApi:QueryHitbox(source, spec, queryOrigin)
					end
					local entry: CapturedM2Query = {
						Spec = cloneHitboxSpec(spec),
						Origin = queryOrigin,
						Packets = {},
					}
					table.insert(capturedQueries, entry)
					currentCapture = entry
					return { sentinel }
				end,
				SpendMana = function(_self: CombatTypes.CombatAPI, e: CombatTypes.Entity, amount: number): boolean
					return combatApi:SpendMana(e, amount)
				end,
				AddMana = function(_self: CombatTypes.CombatAPI, e: CombatTypes.Entity, amount: number): number
					return combatApi:AddMana(e, amount)
				end,
				AddShield = function(
					_self: CombatTypes.CombatAPI,
					e: CombatTypes.Entity,
					amount: number,
					duration: number?
				): number
					return combatApi:AddShield(e, amount, duration)
				end,
				Heal = function(_self: CombatTypes.CombatAPI, e: CombatTypes.Entity, amount: number): (number, number)
					return combatApi:Heal(e, amount)
				end,
				SetCooldownReduction = function(_self: CombatTypes.CombatAPI, e: CombatTypes.Entity, val: number): ()
					combatApi:SetCooldownReduction(e, val)
				end,
				TrimCooldowns = function(
					_self: CombatTypes.CombatAPI,
					e: CombatTypes.Entity,
					prefix: string?,
					seconds: number
				): ()
					combatApi:TrimCooldowns(e, prefix, seconds)
				end,
				ApplyTempStatMod = function(
					_self: CombatTypes.CombatAPI,
					e: CombatTypes.Entity,
					mod: CombatTypes.TempStatModSpec
				): string
					return combatApi:ApplyTempStatMod(e, mod)
				end,
			}

			local beforePos = entity.CFrame.Position
			weapon.OnM2Cast(ctx, captureApi)
			local delta = entity.CFrame.Position - beforePos
			if delta.Magnitude > 0.1 then
				lungeDisplacement = delta
			end

			local projEntries: { CapturedM2Query } = {}
			local meleeSpec: CombatTypes.HitboxSpec? = nil
			local meleeOrigin: CFrame? = nil
			local mergedMeleePackets: { CombatTypes.DamagePacket } = {}

			for _, entry in ipairs(capturedQueries) do
				if #entry.Packets > 0 then
					if entry.Spec.Shape == "Projectile" then
						table.insert(projEntries, entry)
					else
						if meleeSpec == nil then
							meleeSpec = entry.Spec
							meleeOrigin = entry.Origin
						end
						for _, pkt in ipairs(entry.Packets) do
							table.insert(mergedMeleePackets, pkt)
						end
					end
				end
			end

			for index, projEntry in ipairs(projEntries) do
				launchedAsync = true
				local isPrimary = index == 1
				local projPackets = projEntry.Packets
				HitboxService:LaunchProjectile({
					Source = entity,
					Spec = projEntry.Spec,
					Origin = projEntry.Origin or origin,
					TargetPosition = targetPosition,
					WindupSeconds = ctx.WindupSeconds + (index - 1) * 0.12,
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
						for _, template in ipairs(projPackets) do
							local res = DamagePipeline:ApplyDamage(clonePacketForTarget(template, target), nil)
							table.insert(targetsHit, target)
							table.insert(damageResults, res)
						end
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

			if meleeSpec ~= nil and #mergedMeleePackets > 0 then
				launchedAsync = true
				HitboxService:ExecuteMeleeWindow({
					Source = entity,
					Spec = meleeSpec,
					Origin = meleeOrigin or origin,
					WindupSeconds = ctx.WindupSeconds,
					ActiveSeconds = timing.ActiveSeconds,
					RecoverySeconds = timing.RecoverySeconds,
					ActionKind = "M2",
					WeaponId = weapon.Id,
					Presentation = ctx.Presentation,
					TotalPasses = 1,
					OnTargetHit = function(target: CombatTypes.Entity, _hitPos: Vector3): ()
						for _, template in ipairs(mergedMeleePackets) do
							local res = DamagePipeline:ApplyDamage(clonePacketForTarget(template, target), nil)
							table.insert(targetsHit, target)
							table.insert(damageResults, res)
						end
					end,
					OnComplete = function(_cancelled: boolean): ()
						if entity.CombatState == "Casting" then
							entity.CombatState = "Idle"
						end
					end,
				})
			end
		else
			local hitbox = ctx.Hitbox or weapon.M2Hitbox
			local attackPower = math.max(0, entity.Stats:Get("AttackPower", currentTime))
			local attackScale = attackPower / CombatConstants.Defaults.AttackPower
			local damageAmount = weapon.BaseDamage * attackScale * ctx.DamageMult
			local poiseDamage = if ctx.PoiseDamage ~= nil then ctx.PoiseDamage else 25
			local damageType = resolveWeaponDamageType(weapon)
			local totalPasses = 1 + math.max(0, math.floor(ctx.ExtraHits))

			local function applyDefaultM2Hit(target: CombatTypes.Entity, hitTime: number?): ()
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
							applyDefaultM2Hit(target, nil)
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
						applyDefaultM2Hit(target, currentTime)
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
					Presentation = ctx.Presentation,
					TotalPasses = totalPasses,
					OnTargetHit = function(target: CombatTypes.Entity, _hitPos: Vector3): ()
						applyDefaultM2Hit(target, nil)
					end,
					OnComplete = function(_cancelled: boolean): ()
						if entity.CombatState == "Casting" then
							entity.CombatState = "Idle"
						end
					end,
				})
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
			LungeDisplacement = lungeDisplacement,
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
		}
	end

	if weapon.OnM2Cast ~= nil then
		local combatApi: CombatTypes.CombatAPI = if api ~= nil then api else Services:GetCombatAPI()
		weapon.OnM2Cast(ctx, combatApi)
	else
		local hitbox = ctx.Hitbox or weapon.M2Hitbox
		local attackPower = math.max(0, entity.Stats:Get("AttackPower", currentTime))
		local attackScale = attackPower / CombatConstants.Defaults.AttackPower
		local damageAmount = weapon.BaseDamage * attackScale * ctx.DamageMult
		local poiseDamage = if ctx.PoiseDamage ~= nil then ctx.PoiseDamage else 25
		local damageType = resolveWeaponDamageType(weapon)
		local totalPasses = 1 + math.max(0, math.floor(ctx.ExtraHits))

		for _ = 1, totalPasses do
			local foundTargets = HitboxService:Query(entity, hitbox, origin)
			for _, target in ipairs(foundTargets) do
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
				local result = DamagePipeline:ApplyDamage(packet, currentTime)
				table.insert(targetsHit, target)
				table.insert(damageResults, result)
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
		AnimKey = ctx.Presentation.AnimKey,
		VfxKey = ctx.Presentation.VfxKey,
		SfxKey = ctx.Presentation.SfxKey,
	})

	if entity.CombatState == "Casting" then
		entity.CombatState = "Idle"
	end

	return {
		Success = true,
		Reason = nil,
		Context = ctx,
		TargetsHit = targetsHit,
		DamageResults = damageResults,
		Timing = timing,
	}
end

function WeaponComboEngine:Reset(): ()
	for entityId in pairs(_weaponHandlesByEntityId) do
		disconnectEntityWeaponHandles(entityId)
	end
	table.clear(_weaponHandlesByEntityId)
	table.clear(_equippedWeaponIdByEntityId)
	_clockOverride = nil
end

return WeaponComboEngine
