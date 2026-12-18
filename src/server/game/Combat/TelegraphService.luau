--!strict

-- Unified virtual-clock server Telegraph service.
-- Stepped cleanly inside CombatController:Tick(dt, now); zero raw task.delay timers.
-- Emits standardized PresentationEvents:
--   TelegraphStart, TelegraphCommit, TelegraphCancel.
-- Automatically cancels active telegraphs on EntityKilled, PoiseBreak,
-- StatusEffectService:IsControlLocked (Stun/Suspend), UnregisterEntity, OnEncounterClear, or Reset.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local StatusEffectService = require(script.Parent.StatusEffectService)

type ActiveTelegraph = {
	Id: string,
	OwnerEntity: CombatTypes.Entity,
	OwnerEntityId: string,
	EncounterId: string?,
	AttackId: string?,
	Shape: CombatTypes.TelegraphShape,
	ThreatType: CombatTypes.TelegraphThreatType,
	CFrame: CFrame,
	Position: Vector3,
	Direction: Vector3,
	Radius: number,
	Length: number,
	Width: number,
	AngleDeg: number,
	Duration: number,
	StartedAt: number,
	ExpiresAt: number,
	Remaining: number,
	Active: boolean,
	OnCommit: ((telegraphId: string) -> ())?,
	OnCancel: ((telegraphId: string, reason: string) -> ())?,
}

local EPSILON = 1e-6

local _telegraphsById: { [string]: ActiveTelegraph } = {}
local _telegraphSeq = 0
local _clockOverride: (() -> number)? = nil
local _runBusHandles: { CombatTypes.DisconnectHandle } = {}
local _presentationHandle: CombatTypes.DisconnectHandle? = nil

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

local function resolveEntityId(entityOrId: CombatTypes.Entity | string): string
	if typeof(entityOrId) == "string" then
		return entityOrId
	end
	return entityOrId.Id
end

local function flattenXZ(vec: Vector3?): Vector3
	if vec == nil then
		return Vector3.new(0, 0, -1)
	end
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return Vector3.new(0, 0, -1)
end

local function isEntityLiving(entity: CombatTypes.Entity): boolean
	return entity.CombatState ~= "Dead" and entity.HP > 0
end

local function cancelEntryInternal(entry: ActiveTelegraph, reason: string): boolean
	if not entry.Active then
		return false
	end
	entry.Active = false
	if _telegraphsById[entry.Id] == entry then
		_telegraphsById[entry.Id] = nil
	end

	PresentationBus:Emit("TelegraphCancel", {
		TelegraphId = entry.Id,
		OwnerEntityId = entry.OwnerEntityId,
		AttackId = entry.AttackId,
		Shape = entry.Shape,
		ThreatType = entry.ThreatType,
		Position = entry.Position,
		Reason = reason,
	})

	if entry.OnCancel ~= nil then
		entry.OnCancel(entry.Id, reason)
	end
	return true
end

local function commitEntryInternal(entry: ActiveTelegraph): boolean
	if not entry.Active then
		return false
	end
	entry.Active = false
	if _telegraphsById[entry.Id] == entry then
		_telegraphsById[entry.Id] = nil
	end

	PresentationBus:Emit("TelegraphCommit", {
		TelegraphId = entry.Id,
		OwnerEntityId = entry.OwnerEntityId,
		AttackId = entry.AttackId,
		Shape = entry.Shape,
		ThreatType = entry.ThreatType,
		Position = entry.Position,
		Direction = entry.Direction,
		CFrame = entry.CFrame,
		Radius = entry.Radius,
		Length = entry.Length,
		Width = entry.Width,
		AngleDeg = entry.AngleDeg,
	})

	if entry.OnCommit ~= nil then
		entry.OnCommit(entry.Id)
	end
	return true
end

local TelegraphService = {}

local function cancelEntityInternal(entityId: string, reason: string): number
	local toCancel: { ActiveTelegraph } = {}
	for _, entry in pairs(_telegraphsById) do
		if entry.Active and entry.OwnerEntityId == entityId then
			table.insert(toCancel, entry)
		end
	end
	local count = 0
	for _, entry in ipairs(toCancel) do
		if cancelEntryInternal(entry, reason) then
			count += 1
		end
	end
	return count
end

local function handlePresentationEvent(eventType: string, payload: PresentationBus.PresentationPayload): ()
	if eventType == "EntityKilled" then
		local victimId = payload["VictimId"] or payload["EntityId"]
		if typeof(victimId) == "string" and victimId ~= "" then
			cancelEntityInternal(victimId, "EntityKilled")
		end
	elseif eventType == "PoiseBreak" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" and entityId ~= "" then
			cancelEntityInternal(entityId, "PoiseBreak")
		end
	elseif eventType == "StatusApplied" then
		local entityId = payload["EntityId"]
		local statusId = payload["StatusId"]
		if typeof(entityId) == "string" and entityId ~= "" and (statusId == "Stun" or statusId == "Suspend") then
			cancelEntityInternal(entityId, statusId)
		end
	end
end

local function ensurePresentationSubscription(): ()
	if _presentationHandle ~= nil and _presentationHandle:IsConnected() then
		return
	end
	_presentationHandle = PresentationBus:Subscribe(handlePresentationEvent)
end

local function disconnectPresentationSubscription(): ()
	if _presentationHandle ~= nil then
		_presentationHandle:Disconnect()
		_presentationHandle = nil
	end
end

local function makeHandle(entry: ActiveTelegraph): CombatTypes.TelegraphHandle
	return {
		Id = entry.Id,
		Cancel = function(_self: CombatTypes.TelegraphHandle, reason: string?): boolean
			return cancelEntryInternal(entry, reason or "Cancelled")
		end,
		IsActive = function(_self: CombatTypes.TelegraphHandle): boolean
			return entry.Active
		end,
	}
end

function TelegraphService:Init(runBus: CombatTypes.EventBus?): ()
	ensurePresentationSubscription()
	if runBus ~= nil or Services.RunBus ~= nil then
		TelegraphService:BindRunBus(runBus)
	end
end

function TelegraphService:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

function TelegraphService:UnbindRunBus(): ()
	for _, handle in ipairs(_runBusHandles) do
		handle:Disconnect()
	end
	table.clear(_runBusHandles)
end

function TelegraphService:BindRunBus(runBus: CombatTypes.EventBus?): ()
	TelegraphService:UnbindRunBus()
	ensurePresentationSubscription()

	local bus = runBus or Services.RunBus
	if bus == nil then
		return
	end

	local clearHandle = bus.OnEncounterClear:Subscribe(function(event: CombatTypes.EncounterEvent)
		if event.EncounterId ~= "" then
			TelegraphService:CancelEncounter(event.EncounterId, "EncounterCleared")
		else
			TelegraphService:CancelAll("EncounterCleared")
		end
		-- Cancel any active encounter telegraphs that didn't stamp an explicit EncounterId.
		TelegraphService:CancelEncounter("__ActiveEncounter__", "EncounterCleared")
		TelegraphService:CancelAll("EncounterCleared")
	end, 15)
	table.insert(_runBusHandles, clearHandle)
end

function TelegraphService:StartTelegraph(
	ownerEntity: CombatTypes.Entity,
	spec: CombatTypes.TelegraphSpec
): CombatTypes.TelegraphHandle
	ensurePresentationSubscription()

	local currentTime = getNow(nil)
	_telegraphSeq += 1
	local id = string.format("Telegraph_%d", _telegraphSeq)

	local baseCF = spec.CFrame or ownerEntity.CFrame
	local position = spec.Position or baseCF.Position
	local direction = flattenXZ(if spec.Direction ~= nil then spec.Direction else baseCF.LookVector)
	local resolvedCF = if spec.CFrame ~= nil
		then spec.CFrame
		else CFrame.lookAt(position, position + direction, Vector3.yAxis)

	local radius = math.max(0.5, spec.Radius or 6.0)
	local length = math.max(0.5, spec.Length or spec.Radius or 12.0)
	local width = math.max(0.5, spec.Width or 3.0)
	local angleDeg = math.clamp(spec.AngleDeg or 70.0, 5.0, 360.0)
	local duration = math.max(0, spec.Duration)
	local threatType: CombatTypes.TelegraphThreatType = if spec.ThreatType == "Unparriable"
		then "Unparriable"
		else "Parriable"

	local entry: ActiveTelegraph = {
		Id = id,
		OwnerEntity = ownerEntity,
		OwnerEntityId = ownerEntity.Id,
		EncounterId = spec.EncounterId,
		AttackId = spec.AttackId,
		Shape = spec.Shape,
		ThreatType = threatType,
		CFrame = resolvedCF,
		Position = position,
		Direction = direction,
		Radius = radius,
		Length = length,
		Width = width,
		AngleDeg = angleDeg,
		Duration = duration,
		StartedAt = currentTime,
		ExpiresAt = currentTime + duration,
		Remaining = duration,
		Active = true,
		OnCommit = spec.OnCommit,
		OnCancel = spec.OnCancel,
	}

	_telegraphsById[id] = entry

	PresentationBus:Emit("TelegraphStart", {
		TelegraphId = id,
		OwnerEntityId = ownerEntity.Id,
		AttackId = spec.AttackId,
		Shape = entry.Shape,
		ThreatType = entry.ThreatType,
		CFrame = resolvedCF,
		Position = position,
		Direction = direction,
		Radius = radius,
		Length = length,
		Width = width,
		AngleDeg = angleDeg,
		Duration = duration,
	})

	-- Reject immediately if owner is already dead, staggered, or control-locked.
	if not isEntityLiving(ownerEntity) then
		cancelEntryInternal(entry, "EntityKilled")
	elseif ownerEntity.CombatState == "Staggered" then
		cancelEntryInternal(entry, "PoiseBreak")
	elseif StatusEffectService:IsControlLocked(ownerEntity, currentTime) then
		cancelEntryInternal(entry, "ControlLocked")
	elseif duration <= EPSILON then
		commitEntryInternal(entry)
	end

	return makeHandle(entry)
end

function TelegraphService:CancelTelegraph(telegraphId: string, reason: string?): boolean
	local entry = _telegraphsById[telegraphId]
	if entry == nil then
		return false
	end
	return cancelEntryInternal(entry, reason or "Cancelled")
end

function TelegraphService:CancelEntity(entityOrId: CombatTypes.Entity | string, reason: string?): number
	return cancelEntityInternal(resolveEntityId(entityOrId), reason or "EntityCancelled")
end

function TelegraphService:CancelEncounter(encounterId: string?, reason: string?): number
	local toCancel: { ActiveTelegraph } = {}
	for _, entry in pairs(_telegraphsById) do
		if entry.Active and entry.EncounterId ~= nil then
			if encounterId == nil or entry.EncounterId == encounterId then
				table.insert(toCancel, entry)
			end
		end
	end
	local count = 0
	for _, entry in ipairs(toCancel) do
		if cancelEntryInternal(entry, reason or "EncounterCleared") then
			count += 1
		end
	end
	return count
end

function TelegraphService:CancelAll(reason: string?): number
	local toCancel: { ActiveTelegraph } = {}
	for _, entry in pairs(_telegraphsById) do
		if entry.Active then
			table.insert(toCancel, entry)
		end
	end
	local count = 0
	for _, entry in ipairs(toCancel) do
		if cancelEntryInternal(entry, reason or "Reset") then
			count += 1
		end
	end
	return count
end

function TelegraphService:IsTelegraphActive(telegraphId: string): boolean
	local entry = _telegraphsById[telegraphId]
	return entry ~= nil and entry.Active
end

function TelegraphService:GetActiveCount(): number
	local count = 0
	for _, entry in pairs(_telegraphsById) do
		if entry.Active then
			count += 1
		end
	end
	return count
end

function TelegraphService:GetEntityTelegraphCount(entityOrId: CombatTypes.Entity | string): number
	local entityId = resolveEntityId(entityOrId)
	local count = 0
	for _, entry in pairs(_telegraphsById) do
		if entry.Active and entry.OwnerEntityId == entityId then
			count += 1
		end
	end
	return count
end

function TelegraphService:Tick(dt: number, now: number?): ()
	if next(_telegraphsById) == nil then
		return
	end

	local useClock = isClockDriven(now)
	local currentTime = getNow(now)
	local stepDt = math.max(0, dt)

	local snapshot: { ActiveTelegraph } = {}
	for _, entry in pairs(_telegraphsById) do
		table.insert(snapshot, entry)
	end
	table.sort(snapshot, function(a: ActiveTelegraph, b: ActiveTelegraph): boolean
		return a.StartedAt < b.StartedAt or (a.StartedAt == b.StartedAt and a.Id < b.Id)
	end)

	for _, entry in ipairs(snapshot) do
		if not entry.Active or _telegraphsById[entry.Id] ~= entry then
			continue
		end

		local liveOwner = EntityManager:GetEntity(entry.OwnerEntityId)
		local owner = liveOwner or entry.OwnerEntity
		if owner == nil then
			cancelEntryInternal(entry, "Unregistered")
			continue
		end
		if not isEntityLiving(owner) then
			cancelEntryInternal(entry, "EntityKilled")
			continue
		end
		if owner.CombatState == "Staggered" then
			cancelEntryInternal(entry, "PoiseBreak")
			continue
		end
		if StatusEffectService:IsControlLocked(owner, currentTime) then
			cancelEntryInternal(entry, "ControlLocked")
			continue
		end

		if useClock then
			if currentTime >= entry.ExpiresAt - EPSILON then
				commitEntryInternal(entry)
			end
		else
			entry.Remaining = math.max(0, entry.Remaining - stepDt)
			if entry.Remaining <= EPSILON then
				commitEntryInternal(entry)
			end
		end
	end
end

function TelegraphService:Reset(): ()
	for _, entry in pairs(_telegraphsById) do
		entry.Active = false
	end
	table.clear(_telegraphsById)
	TelegraphService:UnbindRunBus()
	disconnectPresentationSubscription()
	_clockOverride = nil
end

return TelegraphService
