--!strict

-- Central Game-server combat intent validator, CombatAPI implementation, and lifecycle coordinator.
-- Registers Services.CombatAPI and routes M1, M2, Dash, Parry, Scroll1, and Scroll2 intents.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local AbilityContext = require(script.Parent.AbilityContext)
local AnimationTimingProvider = require(script.Parent.AnimationTimingProvider)
local CombatScheduler = require(script.Parent.CombatScheduler)
local DamagePipeline = require(script.Parent.DamagePipeline)
local DefenseService = require(script.Parent.DefenseService)
local HitboxService = require(script.Parent.HitboxService)
local ManaService = require(script.Parent.ManaService)
local MotionService = require(script.Parent.MotionService)
local StatusEffectService = require(script.Parent.StatusEffectService)
local TelegraphService = require(script.Parent.TelegraphService)
local WeaponComboEngine = require(script.Parent.WeaponComboEngine)

local ScrollService = require(script.Parent.Parent.Systems.ScrollService)

export type CombatIntentKind = "M1" | "M2" | "M2Start" | "M2Release" | "Dash" | "Parry" | "Scroll1" | "Scroll2"

export type CombatIntentPayload = {
	Origin: CFrame?,
	Direction: Vector3?,
	TargetPosition: Vector3?,
	WindupSeconds: number?,
}

export type IntentResult = {
	Accepted: boolean,
	Intent: CombatIntentKind,
	Reason: string?,
	Data: unknown,
}

export type ScrollHandler = (
	entity: CombatTypes.Entity,
	slotIndex: number,
	payload: CombatIntentPayload?,
	now: number
) -> (boolean, string?, CombatTypes.ScrollCastContext?)

export type InitOptions = {
	BindRemote: boolean?,
	RunBus: CombatTypes.EventBus?,
}

local VALID_INTENTS: { [string]: boolean } = {
	M1 = true,
	M2 = true,
	M2Start = true,
	M2Release = true,
	Dash = true,
	Parry = true,
	Scroll1 = true,
	Scroll2 = true,
}

local DASH_ATTACK_CANCEL_RATIO = CombatConstants.Dash.AttackCancelRatio
local DASH_BUFFER_EXPIRY_GRACE_SECONDS = 0.05
local EPSILON = 1e-6

type BufferedDashIntent = {
	Entity: CombatTypes.Entity,
	Intent: CombatIntentKind,
	ScrollSlot: number?,
	DirectionXZ: Vector3?,
	TargetPosition: Vector3?,
	Origin: CFrame?,
	ExpiresAt: number,
}

local _combatApi: CombatTypes.CombatAPI? = nil
local _scrollHandler: ScrollHandler? = nil
local _clockOverride: (() -> number)? = nil
local _scopedNowStack: { number } = {}
local _tempModSeq = 0
local _remoteConn: RBXScriptConnection? = nil
local _bufferedDashIntents: { [string]: BufferedDashIntent } = {}

local function getNow(now: number?): number
	if now ~= nil then
		return now
	end
	if #_scopedNowStack > 0 then
		return _scopedNowStack[#_scopedNowStack]
	end
	if _clockOverride ~= nil then
		return _clockOverride()
	end
	return os.clock()
end

local function createClockProxy(): () -> number
	return function(): number
		return getNow(nil)
	end
end

local function pushScopedNow(now: number): ()
	table.insert(_scopedNowStack, now)
end

local function popScopedNow(): ()
	table.remove(_scopedNowStack)
end

local function runWithScopedNow(now: number, fn: () -> ()): ()
	pushScopedNow(now)
	local ok, err = pcall(fn)
	popScopedNow()
	if not ok then
		error(err, 0)
	end
end

local function buildCombatAPI(): CombatTypes.CombatAPI
	local api: CombatTypes.CombatAPI = {
		ApplyDamage = function(_self: CombatTypes.CombatAPI, packet: CombatTypes.DamagePacket): CombatTypes.DamageResult
			return DamagePipeline:ApplyDamage(packet, getNow(nil))
		end,

		QueryHitbox = function(
			_self: CombatTypes.CombatAPI,
			source: CombatTypes.Entity,
			spec: CombatTypes.HitboxSpec,
			origin: CFrame?
		): { CombatTypes.Entity }
			return HitboxService:Query(source, spec, origin)
		end,

		LaunchProjectile = function(
			_self: CombatTypes.CombatAPI,
			request: CombatTypes.ProjectileLaunchRequest
		): boolean
			if not HitboxService:HasLiveAdapter() then
				return false
			end
			return HitboxService:LaunchProjectile(request)
		end,

		CreateContext = function(
			selfApi: CombatTypes.CombatAPI,
			source: CombatTypes.Entity,
			meta: CombatTypes.AbilityContextMeta?
		): CombatTypes.AbilityContext
			local ctx = AbilityContext.new(source, selfApi, meta)
			ctx.StartTelegraph = function(
				_self: CombatTypes.AbilityContext,
				spec: CombatTypes.TelegraphSpec
			): CombatTypes.TelegraphHandle
				local resolvedSpec = spec
				if resolvedSpec.EncounterId == nil and ctx.EncounterId ~= nil then
					resolvedSpec = table.clone(spec)
					resolvedSpec.EncounterId = ctx.EncounterId
				end
				return TelegraphService:StartTelegraph(source, resolvedSpec)
			end
			ctx.CancelTelegraphs = function(_self: CombatTypes.AbilityContext, reason: string?): number
				return TelegraphService:CancelEntity(source.Id, reason)
			end
			return ctx
		end,

		SpendMana = function(_self: CombatTypes.CombatAPI, entity: CombatTypes.Entity, amount: number): boolean
			return ManaService:SpendMana(entity, amount)
		end,

		AddMana = function(_self: CombatTypes.CombatAPI, entity: CombatTypes.Entity, amount: number): number
			return ManaService:AddMana(entity, amount)
		end,

		AddShield = function(
			_self: CombatTypes.CombatAPI,
			entity: CombatTypes.Entity,
			amount: number,
			duration: number?
		): number
			return DefenseService:AddShield(entity, amount, duration, getNow(nil))
		end,

		Heal = function(_self: CombatTypes.CombatAPI, entity: CombatTypes.Entity, amount: number): (number, number)
			if amount <= 0 or entity.CombatState == "Dead" or entity.HP <= 0 then
				return 0, 0
			end
			local missing = math.max(0, entity.MaxHP - entity.HP)
			local healed = math.min(amount, missing)
			local overheal = math.max(0, amount - healed)
			entity.HP += healed

			if healed > 0 then
				PresentationBus:Emit("EntityHealed", {
					EntityId = entity.Id,
					Healed = healed,
					Overheal = overheal,
					VfxKey = "Heal_Pulse",
					SfxKey = "Heal_Chime",
				})
			end
			return healed, overheal
		end,

		SetCooldownReduction = function(_self: CombatTypes.CombatAPI, entity: CombatTypes.Entity, cdr: number): ()
			local clamped = math.clamp(cdr, 0, 0.80)
			entity.Stats:SetBase("CooldownReduction", clamped)
			EntityManager:SyncDerivedStats(entity, getNow(nil))
		end,

		TrimCooldowns = function(
			_self: CombatTypes.CombatAPI,
			entity: CombatTypes.Entity,
			prefix: string?,
			seconds: number
		): ()
			if seconds <= 0 then
				return
			end
			local currentTime = getNow(nil)
			for key, expiresAt in pairs(entity.Cooldowns) do
				if expiresAt > currentTime then
					if prefix == nil or string.sub(key, 1, #prefix) == prefix then
						entity.Cooldowns[key] = math.max(currentTime, expiresAt - seconds)
					end
				end
			end
		end,

		ApplyTempStatMod = function(
			_self: CombatTypes.CombatAPI,
			entity: CombatTypes.Entity,
			mod: CombatTypes.TempStatModSpec
		): string
			local currentTime = getNow(nil)
			local modId: string
			if mod.Id ~= nil and mod.Id ~= "" then
				modId = mod.Id
			else
				_tempModSeq += 1
				modId = string.format("TempStatMod_%d", _tempModSeq)
			end

			local duration = math.max(0, mod.Duration)
			entity.Stats:AddModifier({
				Id = modId,
				Stat = mod.Stat,
				Layer = mod.Layer,
				Value = mod.Value,
				Priority = mod.Priority,
				ExpiresAt = currentTime + duration,
				Source = mod.Source,
			})
			EntityManager:SyncDerivedStats(entity, currentTime)
			return modId
		end,
	}

	return api
end

local function isFiniteNumber(n: number): boolean
	return n == n and math.abs(n) ~= math.huge
end

local function tryFlattenXZ(vec: Vector3?): Vector3?
	if vec == nil then
		return nil
	end
	if not isFiniteNumber(vec.X) or not isFiniteNumber(vec.Z) then
		return nil
	end
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return nil
end

local function clearBufferedDashIntent(entityId: string): ()
	_bufferedDashIntents[entityId] = nil
end

local function storeBufferedDashIntent(
	entity: CombatTypes.Entity,
	intent: CombatIntentKind,
	scrollSlot: number?,
	facingDirXZ: Vector3?,
	targetPosition: Vector3?,
	origin: CFrame?,
	currentTime: number
): ()
	local remaining = DefenseService:GetDashTimeRemaining(entity, currentTime)
	local ttl = if remaining ~= nil
		then remaining + DASH_BUFFER_EXPIRY_GRACE_SECONDS
		else CombatConstants.Dash.DurationSeconds + DASH_BUFFER_EXPIRY_GRACE_SECONDS
	_bufferedDashIntents[entity.Id] = {
		Entity = entity,
		Intent = intent,
		ScrollSlot = scrollSlot,
		DirectionXZ = facingDirXZ,
		TargetPosition = targetPosition,
		Origin = origin,
		ExpiresAt = currentTime + ttl,
	}
end

local CombatController = {}

local function processBufferedDashIntents(currentTime: number): ()
	if next(_bufferedDashIntents) == nil then
		return
	end

	local snapshotIds: { string } = {}
	for entityId in pairs(_bufferedDashIntents) do
		table.insert(snapshotIds, entityId)
	end

	for _, entityId in ipairs(snapshotIds) do
		local buffered = _bufferedDashIntents[entityId]
		if buffered == nil then
			continue
		end

		local entity = EntityManager:GetEntity(entityId) or buffered.Entity
		if
			entity.CombatState == "Dead"
			or entity.HP <= 0
			or entity.CombatState == "Staggered"
			or entity.CombatState == "Parrying"
			or StatusEffectService:IsControlLocked(entity, currentTime)
			or DefenseService:GetParryPhase(entity, currentTime) ~= "None"
			or currentTime > buffered.ExpiresAt + EPSILON
		then
			_bufferedDashIntents[entityId] = nil
			continue
		end

		local progress = DefenseService:GetDashProgress(entity, currentTime)
		local canFireNow = false
		if progress ~= nil then
			if (progress + EPSILON) >= DASH_ATTACK_CANCEL_RATIO then
				canFireNow = true
			end
		elseif entity.CombatState ~= "Dashing" then
			canFireNow = true
		end

		if canFireNow then
			_bufferedDashIntents[entityId] = nil
			if entity.CombatState == "Dashing" then
				DefenseService:CancelDash(entity, "DashBufferCancel", currentTime)
			end
			local replayPayload: CombatIntentPayload = {
				Origin = buffered.Origin,
				Direction = buffered.DirectionXZ,
				TargetPosition = buffered.TargetPosition,
			}
			CombatController:HandleIntent(entity, buffered.Intent, replayPayload, currentTime)
		end
	end
end

local function coerceRemotePayload(raw: unknown): CombatIntentPayload?
	if typeof(raw) ~= "table" then
		return nil
	end
	local tbl = raw :: { [string]: unknown }
	local payload: CombatIntentPayload = {}
	if typeof(tbl["Origin"]) == "CFrame" then
		payload.Origin = tbl["Origin"] :: CFrame
	end
	if typeof(tbl["Direction"]) == "Vector3" then
		payload.Direction = tryFlattenXZ(tbl["Direction"] :: Vector3)
	end
	if typeof(tbl["TargetPosition"]) == "Vector3" then
		local t = tbl["TargetPosition"] :: Vector3
		if isFiniteNumber(t.X) and isFiniteNumber(t.Y) and isFiniteNumber(t.Z) then
			payload.TargetPosition = t
		end
	end
	return payload
end

function CombatController:GetCombatAPI(): CombatTypes.CombatAPI
	if _combatApi == nil then
		_combatApi = buildCombatAPI()
	end
	local api = _combatApi :: CombatTypes.CombatAPI
	if Services.CombatAPI ~= api then
		Services:SetCombatAPI(api)
	end
	return api
end

function CombatController:Init(options: InitOptions?): CombatTypes.CombatAPI
	local clockProxy = createClockProxy()
	ManaService:SetClock(clockProxy)
	DefenseService:SetClock(clockProxy)
	DamagePipeline:SetClock(clockProxy)
	WeaponComboEngine:SetClock(clockProxy)
	StatusEffectService:SetClock(clockProxy)
	CombatScheduler:SetClock(clockProxy)
	MotionService:SetClock(clockProxy)
	TelegraphService:SetClock(clockProxy)
	ScrollService:SetClock(clockProxy)

	local api = CombatController:GetCombatAPI()
	Services:SetCombatAPI(api)

	local runBus = if options ~= nil and options.RunBus ~= nil then options.RunBus else Services.RunBus
	TelegraphService:Init(runBus)
	if runBus ~= nil then
		ManaService:BindRunBus(runBus)
		CombatScheduler:BindRunBus(runBus)
		MotionService:BindRunBus(runBus)
	end

	if options ~= nil and options.BindRemote == true and RunService:IsServer() then
		if _remoteConn ~= nil then
			_remoteConn:Disconnect()
			_remoteConn = nil
		end
		local intentRemote = Remotes.GetRemote(Remotes.Names.Game.CombatIntent)
		_remoteConn = intentRemote.OnServerEvent:Connect(function(player: Player, rawIntent: unknown, rawPayload: unknown)
			if typeof(rawIntent) ~= "string" or not VALID_INTENTS[rawIntent] then
				return
			end
			local entity = EntityManager:GetEntityByPlayer(player)
			if entity == nil then
				return
			end
			local coerced = coerceRemotePayload(rawPayload)
			if coerced ~= nil and HitboxService:HasLiveAdapter() then
				-- Keep server-authoritative entity CFrame as Origin on live servers while preserving client aim/direction.
				coerced.Origin = nil
			end
			CombatController:HandleIntent(entity, rawIntent :: CombatIntentKind, coerced)
		end)
	end

	return api
end

function CombatController:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
	local proxy = createClockProxy()
	ManaService:SetClock(proxy)
	DefenseService:SetClock(proxy)
	DamagePipeline:SetClock(proxy)
	WeaponComboEngine:SetClock(proxy)
	StatusEffectService:SetClock(proxy)
	CombatScheduler:SetClock(proxy)
	MotionService:SetClock(proxy)
	TelegraphService:SetClock(proxy)
	ScrollService:SetClock(proxy)
end

function CombatController:SetScrollHandler(handler: ScrollHandler?): ()
	_scrollHandler = handler
end

function CombatController:RegisterEntity(entity: CombatTypes.Entity, weaponId: string?): (boolean, string?)
	local api = CombatController:GetCombatAPI()
	ManaService:SubscribeEntity(entity)

	local targetWeaponId = weaponId or entity.Equipped.WeaponId
	if targetWeaponId ~= nil and targetWeaponId ~= "" then
		return WeaponComboEngine:EquipWeapon(entity, targetWeaponId, api)
	end
	return true, nil
end

function CombatController:UnregisterEntity(entity: CombatTypes.Entity): ()
	clearBufferedDashIntent(entity.Id)
	HitboxService:CancelEntityHitboxes(entity.Id)
	TelegraphService:CancelEntity(entity.Id, "Unregistered")
	StatusEffectService:ClearEntity(entity.Id)
	CombatScheduler:CancelEntity(entity.Id)
	MotionService:ClearEntity(entity.Id)
	ManaService:UnsubscribeEntity(entity)
	DefenseService:ClearEntity(entity.Id)
	WeaponComboEngine:UnequipWeapon(entity)
end

function CombatController:EquipWeapon(entity: CombatTypes.Entity, weaponId: string): (boolean, string?)
	local api = CombatController:GetCombatAPI()
	return WeaponComboEngine:EquipWeapon(entity, weaponId, api)
end

function CombatController:IsChargingM2(entity: CombatTypes.Entity, now: number?): boolean
	return WeaponComboEngine:IsChargingM2(entity, now)
end

function CombatController:GetDashCancelRatio(): number
	return DASH_ATTACK_CANCEL_RATIO
end

function CombatController:GetChargeMoveSpeedMultiplier(entity: CombatTypes.Entity, now: number?): number
	return WeaponComboEngine:GetChargeMoveSpeedMultiplier(entity, now)
end

function CombatController:Tick(dt: number, now: number?): ()
	local currentTime = getNow(now)
	runWithScopedNow(currentTime, function()
		DefenseService:Step(currentTime)
		processBufferedDashIntents(currentTime)
		WeaponComboEngine:Tick(dt, currentTime)
		StatusEffectService:Tick(dt, currentTime)
		CombatScheduler:Tick(dt, currentTime)
		MotionService:Tick(dt, currentTime)
		TelegraphService:Tick(dt, currentTime)
		ManaService:Tick(dt, currentTime)
	end)
end

function CombatController:HandleIntent(
	entity: CombatTypes.Entity,
	intent: CombatIntentKind,
	payload: CombatIntentPayload?,
	now: number?
): IntentResult
	if not VALID_INTENTS[intent] then
		return {
			Accepted = false,
			Intent = intent,
			Reason = "InvalidIntent",
			Data = nil,
		}
	end

	local currentTime = getNow(now)
	if entity.CombatState == "Dead" or entity.HP <= 0 then
		clearBufferedDashIntent(entity.Id)
		return {
			Accepted = false,
			Intent = intent,
			Reason = "Dead",
			Data = nil,
		}
	end

	local api = CombatController:GetCombatAPI()
	local result: IntentResult = {
		Accepted = false,
		Intent = intent,
		Reason = "UnsupportedIntent",
		Data = nil,
	}

	runWithScopedNow(currentTime, function()
		local targetPosition = if payload ~= nil then payload.TargetPosition else nil
		local facingDirXZ = if payload ~= nil then tryFlattenXZ(payload.Direction) else nil
		if intent == "M1" then
			local res = WeaponComboEngine:ExecuteM1(
				entity,
				if payload ~= nil then payload.Origin else nil,
				currentTime,
				targetPosition,
				facingDirXZ
			)
			if res.Success then
				clearBufferedDashIntent(entity.Id)
			elseif res.Reason == "Dashing" then
				storeBufferedDashIntent(
					entity,
					"M1",
					nil,
					facingDirXZ,
					targetPosition,
					if payload ~= nil then payload.Origin else nil,
					currentTime
				)
			end
			result = {
				Accepted = res.Success,
				Intent = intent,
				Reason = res.Reason,
				Data = res,
			}
		elseif intent == "M2Start" then
			local canCastM2, m2BlockReason = DefenseService:CanPerformAction(entity, currentTime, "M2Start")
			if not canCastM2 then
				if m2BlockReason == "Dashing" then
					storeBufferedDashIntent(
						entity,
						"M2Start",
						nil,
						facingDirXZ,
						targetPosition,
						if payload ~= nil then payload.Origin else nil,
						currentTime
					)
				end
				result = {
					Accepted = false,
					Intent = intent,
					Reason = m2BlockReason,
					Data = nil,
				}
			else
				local res = WeaponComboEngine:StartM2Charge(
					entity,
					if payload ~= nil then payload.Origin else nil,
					currentTime,
					api,
					targetPosition,
					facingDirXZ
				)
				if res.Success then
					clearBufferedDashIntent(entity.Id)
				end
				result = {
					Accepted = res.Success,
					Intent = intent,
					Reason = res.Reason,
					Data = res,
				}
			end
		elseif intent == "M2Release" then
			local res = WeaponComboEngine:ReleaseM2Charge(
				entity,
				if payload ~= nil then payload.Origin else nil,
				currentTime,
				api,
				targetPosition,
				facingDirXZ
			)
			result = {
				Accepted = res.Success,
				Intent = intent,
				Reason = res.Reason,
				Data = res,
			}
		elseif intent == "M2" then
			local canCastM2, m2BlockReason = DefenseService:CanPerformAction(entity, currentTime, "M2")
			if not canCastM2 then
				if m2BlockReason == "Dashing" then
					storeBufferedDashIntent(
						entity,
						"M2",
						nil,
						facingDirXZ,
						targetPosition,
						if payload ~= nil then payload.Origin else nil,
						currentTime
					)
				end
				result = {
					Accepted = false,
					Intent = intent,
					Reason = m2BlockReason,
					Data = nil,
				}
			else
				local res = WeaponComboEngine:ExecuteM2(
					entity,
					if payload ~= nil then payload.Origin else nil,
					currentTime,
					api,
					targetPosition,
					facingDirXZ
				)
				if res.Success then
					clearBufferedDashIntent(entity.Id)
				end
				result = {
					Accepted = res.Success,
					Intent = intent,
					Reason = res.Reason,
					Data = res,
				}
			end
		elseif intent == "Dash" then
			local ok, ctx, reason = DefenseService:TryDash(
				entity,
				facingDirXZ,
				currentTime
			)
			result = {
				Accepted = ok,
				Intent = intent,
				Reason = reason,
				Data = ctx,
			}
		elseif intent == "Parry" then
			clearBufferedDashIntent(entity.Id)
			local parryOptions: DefenseService.ParryOptions? = if payload ~= nil and payload.WindupSeconds ~= nil
				then { WindupSeconds = payload.WindupSeconds }
				else nil
			local ok, ctx, reason = DefenseService:StartParry(entity, currentTime, parryOptions)
			result = {
				Accepted = ok,
				Intent = intent,
				Reason = reason,
				Data = ctx,
			}
		elseif intent == "Scroll1" or intent == "Scroll2" then
			local slotIndex = if intent == "Scroll1" then 1 else 2
			local canCastScroll, scrollBlockReason = DefenseService:CanPerformAction(entity, currentTime, "Scroll")
			if not canCastScroll then
				if scrollBlockReason == "Dashing" then
					storeBufferedDashIntent(
						entity,
						intent,
						slotIndex,
						facingDirXZ,
						targetPosition,
						if payload ~= nil then payload.Origin else nil,
						currentTime
					)
				end
				result = {
					Accepted = false,
					Intent = intent,
					Reason = scrollBlockReason,
					Data = nil,
				}
			else
				if facingDirXZ ~= nil then
					local pos = entity.CFrame.Position
					entity.CFrame = CFrame.lookAt(pos, pos + facingDirXZ, Vector3.yAxis)
				end
				local ok: boolean
				local reason: string?
				local ctx: CombatTypes.ScrollCastContext?
				if _scrollHandler ~= nil then
					ok, reason, ctx = _scrollHandler(entity, slotIndex, payload, currentTime)
					if ok then
						ManaService:MarkInCombat(entity, currentTime)
					end
				else
					ok, reason, ctx = ScrollService:CastScroll(entity, slotIndex, targetPosition, currentTime)
				end
				if ok then
					clearBufferedDashIntent(entity.Id)
					if entity.CombatState == "Dashing" then
						DefenseService:CancelDash(entity, "DashScrollCancel", currentTime)
					end
				end
				result = {
					Accepted = ok,
					Intent = intent,
					Reason = reason,
					Data = ctx,
				}
			end
		end
	end)

	return result
end

function CombatController:Reset(): ()
	if _remoteConn ~= nil then
		_remoteConn:Disconnect()
		_remoteConn = nil
	end
	_scrollHandler = nil
	_clockOverride = nil
	table.clear(_scopedNowStack)
	table.clear(_bufferedDashIntents)
	_tempModSeq = 0
	_combatApi = nil

	WeaponComboEngine:Reset()
	DefenseService:Reset()
	StatusEffectService:Reset()
	CombatScheduler:Reset()
	MotionService:Reset()
	TelegraphService:Reset()
	ManaService:Reset()
	ScrollService:SetClock(nil)
	DamagePipeline:SetClock(nil)
	AnimationTimingProvider:Reset()
	HitboxService:SetLiveAdapter(nil)
end

return CombatController
