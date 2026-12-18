--!strict

-- Unified transform & kinematic motion service (mirroring HitboxService <-> LiveHitboxAdapter).
-- Headless mode performs deterministic math on entity.CFrame; Live mode delegates arena clamping,
-- floor raycast grounding, player AlignPosition holds, and anchored monster sync to WorldBridge's live adapter.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local StatusEffectService = require(script.Parent.StatusEffectService)

export type LiveMotionAdapter = {
	GetCFrame: (self: LiveMotionAdapter, entity: CombatTypes.Entity) -> CFrame?,
	SafeMove: (
		self: LiveMotionAdapter,
		entity: CombatTypes.Entity,
		targetCFrame: CFrame,
		opts: CombatTypes.SafeMoveOpts?
	) -> (boolean, CFrame),
	ApplyImpulse: (
		self: LiveMotionAdapter,
		entity: CombatTypes.Entity,
		velocityVector: Vector3,
		durationSeconds: number
	) -> boolean,
	StartLunge: ((
		self: LiveMotionAdapter,
		entity: CombatTypes.Entity,
		directionXZ: Vector3,
		distance: number,
		durationSeconds: number
	) -> boolean)?,
	StartLift: (
		self: LiveMotionAdapter,
		entity: CombatTypes.Entity,
		heightOffset: number,
		durationSeconds: number
	) -> boolean,
	ReleaseLift: (
		self: LiveMotionAdapter,
		entity: CombatTypes.Entity,
		slamFloor: boolean
	) -> boolean,
	ClearEntity: (self: LiveMotionAdapter, entityId: string) -> (),
	OnRoomCleanup: (self: LiveMotionAdapter) -> (),
}

type ActiveLiftState = {
	Entity: CombatTypes.Entity,
	EntityId: string,
	BaseY: number,
	HeightOffset: number,
	ExpiresAt: number,
	Remaining: number,
}

local EPSILON = 1e-6
local DEFAULT_IMPULSE_DURATION = 0.15
local DEFAULT_LUNGE_SPEED = 38.0
local DEFAULT_LUNGE_DURATION = 0.16

local _liveAdapter: LiveMotionAdapter? = nil
local _clockOverride: (() -> number)? = nil
local _activeLiftsByEntityId: { [string]: ActiveLiftState } = {}
local _runBusHandles: { CombatTypes.DisconnectHandle } = {}

local function getNow(now: number?): number
	if now ~= nil then
		return now
	end
	if _clockOverride ~= nil then
		return _clockOverride()
	end
	return os.clock()
end

local function isClockDriven(now: number?): boolean
	return now ~= nil or _clockOverride ~= nil
end

local function isLiving(entity: CombatTypes.Entity): boolean
	return entity.CombatState ~= "Dead" and entity.HP > 0
end

local function flattenXZ(vec: Vector3): Vector3
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return Vector3.new(0, 0, -1)
end

local function resolveEntityId(entityOrId: CombatTypes.Entity | string): string
	if typeof(entityOrId) == "string" then
		return entityOrId
	end
	return entityOrId.Id
end

local MotionService = {}

function MotionService:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

function MotionService:SetLiveAdapter(adapter: LiveMotionAdapter?): ()
	_liveAdapter = adapter
end

function MotionService:GetLiveAdapter(): LiveMotionAdapter?
	return _liveAdapter
end

function MotionService:HasLiveAdapter(): boolean
	return _liveAdapter ~= nil
end

function MotionService:UnbindRunBus(): ()
	for _, handle in ipairs(_runBusHandles) do
		handle:Disconnect()
	end
	table.clear(_runBusHandles)
end

function MotionService:BindRunBus(runBus: CombatTypes.EventBus?): ()
	MotionService:UnbindRunBus()
	local bus = runBus or Services.RunBus
	if bus == nil then
		return
	end

	local clearHandle = bus.OnEncounterClear:Subscribe(function(_event: CombatTypes.EncounterEvent)
		MotionService:OnRoomCleanup()
	end, 20)
	table.insert(_runBusHandles, clearHandle)
end

function MotionService:GetCFrame(entity: CombatTypes.Entity): CFrame
	if _liveAdapter ~= nil then
		local liveCF = _liveAdapter:GetCFrame(entity)
		if liveCF ~= nil then
			entity.CFrame = liveCF
			return liveCF
		end
	end
	return entity.CFrame
end

function MotionService:SafeMove(
	entity: CombatTypes.Entity,
	targetCFrame: CFrame,
	opts: CombatTypes.SafeMoveOpts?
): (boolean, CFrame)
	if not isLiving(entity) then
		return false, MotionService:GetCFrame(entity)
	end

	local resolvedTarget = targetCFrame
	if opts ~= nil and opts.PreserveRotation == true then
		local currentCF = MotionService:GetCFrame(entity)
		resolvedTarget = CFrame.new(targetCFrame.Position) * currentCF.Rotation
	end

	if _liveAdapter ~= nil then
		local ok, finalCF = _liveAdapter:SafeMove(entity, resolvedTarget, opts)
		if ok then
			entity.CFrame = finalCF
		end
		return ok, finalCF
	end

	-- Headless deterministic transform update.
	entity.CFrame = resolvedTarget
	return true, resolvedTarget
end

function MotionService:Swap(
	entityA: CombatTypes.Entity,
	entityB: CombatTypes.Entity,
	cueOpts: CombatTypes.SwapCueOpts?
): boolean
	if entityA == entityB or entityA.Id == entityB.Id then
		return false
	end
	if not isLiving(entityA) or not isLiving(entityB) then
		return false
	end

	local cfA = MotionService:GetCFrame(entityA)
	local cfB = MotionService:GetCFrame(entityB)

	local targetA = CFrame.new(cfB.Position) * cfA.Rotation
	local targetB = CFrame.new(cfA.Position) * cfB.Rotation
	local moveOpts: CombatTypes.SafeMoveOpts = {
		AllowAirborne = false,
		PreserveRotation = false,
		ZeroVelocity = true,
		ClampToArena = true,
	}

	local okA, finalA = MotionService:SafeMove(entityA, targetA, moveOpts)
	local okB, finalB = MotionService:SafeMove(entityB, targetB, moveOpts)
	if not okA and not okB then
		return false
	end

	PresentationBus:Emit("VfxCue", {
		CueType = "Swap",
		FromPos = cfA.Position,
		ToPos = cfB.Position,
		ResolvedFromPos = finalB.Position,
		ResolvedToPos = finalA.Position,
		EntityAId = entityA.Id,
		EntityBId = entityB.Id,
		SourceId = entityA.Id,
		Color = if cueOpts ~= nil then cueOpts.Color else nil,
		Element = if cueOpts ~= nil and cueOpts.Element ~= nil then cueOpts.Element else "Aether",
		Duration = if cueOpts ~= nil and cueOpts.Duration ~= nil then cueOpts.Duration else 0.32,
		SfxKey = if cueOpts ~= nil then cueOpts.SfxKey else nil,
	})

	return true
end

function MotionService:ApplyImpulse(
	entity: CombatTypes.Entity,
	velocityVector: Vector3,
	durationSeconds: number?
): boolean
	if not isLiving(entity) then
		return false
	end
	if velocityVector.Magnitude <= 1e-4 then
		return false
	end

	local duration = if durationSeconds ~= nil and durationSeconds > 0
		then durationSeconds
		else DEFAULT_IMPULSE_DURATION

	if _liveAdapter ~= nil then
		return _liveAdapter:ApplyImpulse(entity, velocityVector, duration)
	end

	-- Headless deterministic displacement along velocity * duration.
	local displacement = velocityVector * duration
	entity.CFrame = entity.CFrame + displacement
	return true
end

function MotionService:Lift(
	entity: CombatTypes.Entity,
	heightOffset: number,
	durationSeconds: number,
	now: number?
): (boolean, string?)
	if not isLiving(entity) then
		return false, "Dead"
	end
	if durationSeconds <= 0 then
		return false, "InvalidDuration"
	end
	if
		entity.Tags["Boss"] == true
		or entity.Tags["Unliftable"] == true
		or entity.Tags["CCImmune"] == true
		or StatusEffectService:IsImmune(entity, "Suspend")
	then
		return false, "Immune"
	end

	local currentTime = getNow(now)
	local safeHeight = math.max(0, heightOffset)

	local existing = _activeLiftsByEntityId[entity.Id]
	local currentCF = MotionService:GetCFrame(entity)
	local baseY = if existing ~= nil then existing.BaseY else currentCF.Position.Y

	local statusOk, statusReason = StatusEffectService:ApplyStatus(entity, "Suspend", durationSeconds, {
		SourceId = "MotionLift",
	}, now)
	if not statusOk then
		return false, statusReason or "Immune"
	end

	_activeLiftsByEntityId[entity.Id] = {
		Entity = entity,
		EntityId = entity.Id,
		BaseY = baseY,
		HeightOffset = safeHeight,
		ExpiresAt = currentTime + durationSeconds,
		Remaining = durationSeconds,
	}

	if _liveAdapter ~= nil then
		_liveAdapter:StartLift(entity, safeHeight, durationSeconds)
	else
		local pos = currentCF.Position
		entity.CFrame = CFrame.new(pos.X, baseY + safeHeight, pos.Z) * currentCF.Rotation
	end

	PresentationBus:Emit("EntityLifted", {
		EntityId = entity.Id,
		HeightOffset = safeHeight,
		Duration = durationSeconds,
		VfxKey = "Status_Suspend",
	})

	return true, nil
end

function MotionService:ReleaseLift(entity: CombatTypes.Entity, slamFloor: boolean?): boolean
	local lift = _activeLiftsByEntityId[entity.Id]
	_activeLiftsByEntityId[entity.Id] = nil

	local doSlam = slamFloor == true
	local hadLift = lift ~= nil

	if StatusEffectService:HasStatus(entity, "Suspend") then
		StatusEffectService:RemoveStatus(entity, "Suspend")
	end

	if _liveAdapter ~= nil then
		local adapterReleased = _liveAdapter:ReleaseLift(entity, doSlam)
		hadLift = hadLift or adapterReleased
	elseif lift ~= nil then
		local currentCF = entity.CFrame
		local pos = currentCF.Position
		entity.CFrame = CFrame.new(pos.X, lift.BaseY, pos.Z) * currentCF.Rotation
	end

	if hadLift and doSlam then
		local landedPos = MotionService:GetCFrame(entity).Position
		PresentationBus:Emit("VfxCue", {
			CueType = "Ring",
			Position = landedPos,
			Radius = 6.5,
			Element = "Earth",
			Duration = 0.30,
			EntityId = entity.Id,
		})
	end

	return hadLift
end

function MotionService:IsLifted(entityOrId: CombatTypes.Entity | string): boolean
	local entityId = resolveEntityId(entityOrId)
	return _activeLiftsByEntityId[entityId] ~= nil
end

function MotionService:StepLunge(
	entity: CombatTypes.Entity,
	directionXZ: Vector3?,
	speed: number?,
	durationSeconds: number?
): boolean
	if not isLiving(entity) then
		return false
	end

	local dir = if directionXZ ~= nil and Vector3.new(directionXZ.X, 0, directionXZ.Z).Magnitude > 1e-4
		then flattenXZ(directionXZ)
		else flattenXZ(MotionService:GetCFrame(entity).LookVector)
	local resolvedSpeed = if speed ~= nil and speed > 0 then speed else DEFAULT_LUNGE_SPEED
	local resolvedDuration = if durationSeconds ~= nil and durationSeconds > 0
		then durationSeconds
		else DEFAULT_LUNGE_DURATION

	if _liveAdapter ~= nil and _liveAdapter.StartLunge ~= nil then
		local distance = math.max(0, resolvedSpeed * resolvedDuration)
		return _liveAdapter:StartLunge(entity, dir, distance, resolvedDuration)
	end

	return MotionService:ApplyImpulse(entity, dir * resolvedSpeed, resolvedDuration)
end

function MotionService:Tick(dt: number, now: number?): ()
	if next(_activeLiftsByEntityId) == nil then
		return
	end

	local useClock = isClockDriven(now)
	local currentTime = getNow(now)
	local stepDt = math.max(0, dt)

	local snapshot: { ActiveLiftState } = {}
	for _, state in pairs(_activeLiftsByEntityId) do
		table.insert(snapshot, state)
	end

	for _, state in ipairs(snapshot) do
		if _activeLiftsByEntityId[state.EntityId] ~= state then
			continue
		end

		local entity = EntityManager:GetEntity(state.EntityId) or state.Entity
		if not isLiving(entity) then
			MotionService:ClearEntity(state.EntityId)
			continue
		end

		if useClock then
			if currentTime >= state.ExpiresAt - EPSILON then
				MotionService:ReleaseLift(entity, false)
			end
		else
			state.Remaining = math.max(0, state.Remaining - stepDt)
			if state.Remaining <= EPSILON then
				MotionService:ReleaseLift(entity, false)
			end
		end
	end
end

function MotionService:ClearEntity(entityOrId: CombatTypes.Entity | string): ()
	local entityId = resolveEntityId(entityOrId)
	local lift = _activeLiftsByEntityId[entityId]
	_activeLiftsByEntityId[entityId] = nil

	if _liveAdapter ~= nil then
		_liveAdapter:ClearEntity(entityId)
	elseif lift ~= nil then
		local entity = EntityManager:GetEntity(entityId) or lift.Entity
		if entity ~= nil then
			local pos = entity.CFrame.Position
			entity.CFrame = CFrame.new(pos.X, lift.BaseY, pos.Z) * entity.CFrame.Rotation
		end
	end
end

function MotionService:OnRoomCleanup(): ()
	local snapshot: { ActiveLiftState } = {}
	for _, state in pairs(_activeLiftsByEntityId) do
		table.insert(snapshot, state)
	end
	for _, state in ipairs(snapshot) do
		local entity = EntityManager:GetEntity(state.EntityId) or state.Entity
		MotionService:ReleaseLift(entity, false)
	end
	table.clear(_activeLiftsByEntityId)

	if _liveAdapter ~= nil then
		_liveAdapter:OnRoomCleanup()
	end
end

function MotionService:Reset(): ()
	MotionService:OnRoomCleanup()
	MotionService:UnbindRunBus()
	_liveAdapter = nil
	_clockOverride = nil
end

return MotionService
