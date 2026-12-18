--!strict

-- Virtual-clock scoped combat timer manager.
-- Never uses raw task.delay for gameplay timers; stepped cleanly inside CombatController:Tick(dt, now).
-- Automatically cancels timers bound to an entity on CancelEntity (EntityKilled/unregister)
-- and bound to an encounter on OnEncounterClear / CancelEncounter / Reset.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

local Services = require(ServerScriptService.Shared.Services)

export type TimerScope = {
	OwnerEntityId: string?,
	EncounterId: string?,
	Delay: (self: TimerScope, seconds: number, fn: () -> ()) -> CombatTypes.TimerHandle,
	Every: (self: TimerScope, interval: number, duration: number, fn: () -> ()) -> CombatTypes.TimerHandle,
	Cancel: (self: TimerScope) -> (),
	IsCancelled: (self: TimerScope) -> boolean,
	ActiveCount: (self: TimerScope) -> number,
}

type ScheduledTimer = {
	Id: number,
	Kind: "Delay" | "Every",
	OwnerEntityId: string?,
	EncounterId: string?,
	ScopeId: number?,
	Callback: () -> (),
	Interval: number,
	FireAt: number,
	ExpiresAt: number,
	Remaining: number,
	NextFireIn: number,
	Active: boolean,
}

local EPSILON = 1e-6
local MIN_INTERVAL = 1e-4

local _timers: { ScheduledTimer } = {}
local _timerSeq = 0
local _scopeSeq = 0
local _clockOverride: (() -> number)? = nil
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

local function resolveEntityId(entityOrId: CombatTypes.Entity | string): string
	if typeof(entityOrId) == "string" then
		return entityOrId
	end
	return entityOrId.Id
end

local function makeTimerHandle(timer: ScheduledTimer): CombatTypes.TimerHandle
	return {
		Cancel = function(_self: CombatTypes.TimerHandle): ()
			timer.Active = false
		end,
		IsActive = function(_self: CombatTypes.TimerHandle): boolean
			return timer.Active
		end,
	}
end

local function compactInactiveTimers(): ()
	local writeIdx = 1
	for readIdx = 1, #_timers do
		local timer = _timers[readIdx]
		if timer.Active then
			if writeIdx ~= readIdx then
				_timers[writeIdx] = timer
			end
			writeIdx += 1
		end
	end
	for clearIdx = writeIdx, #_timers do
		_timers[clearIdx] = nil
	end
end

local function scheduleDelayInternal(
	seconds: number,
	fn: () -> (),
	ownerEntityId: string?,
	encounterId: string?,
	scopeId: number?
): CombatTypes.TimerHandle
	local safeDelay = math.max(0, seconds)
	local startNow = getNow(nil)
	_timerSeq += 1

	local timer: ScheduledTimer = {
		Id = _timerSeq,
		Kind = "Delay",
		OwnerEntityId = ownerEntityId,
		EncounterId = encounterId,
		ScopeId = scopeId,
		Callback = fn,
		Interval = 0,
		FireAt = startNow + safeDelay,
		ExpiresAt = startNow + safeDelay,
		Remaining = safeDelay,
		NextFireIn = safeDelay,
		Active = true,
	}
	table.insert(_timers, timer)
	return makeTimerHandle(timer)
end

local function scheduleEveryInternal(
	interval: number,
	duration: number,
	fn: () -> (),
	ownerEntityId: string?,
	encounterId: string?,
	scopeId: number?
): CombatTypes.TimerHandle
	local safeInterval = math.max(MIN_INTERVAL, interval)
	local safeDuration = math.max(0, duration)
	local startNow = getNow(nil)
	_timerSeq += 1

	local timer: ScheduledTimer = {
		Id = _timerSeq,
		Kind = "Every",
		OwnerEntityId = ownerEntityId,
		EncounterId = encounterId,
		ScopeId = scopeId,
		Callback = fn,
		Interval = safeInterval,
		FireAt = startNow + safeInterval,
		ExpiresAt = startNow + safeDuration,
		Remaining = safeDuration,
		NextFireIn = safeInterval,
		Active = safeDuration >= safeInterval - EPSILON,
	}
	if timer.Active then
		table.insert(_timers, timer)
	end
	return makeTimerHandle(timer)
end

local CombatScheduler = {}

function CombatScheduler:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

function CombatScheduler:UnbindRunBus(): ()
	for _, handle in ipairs(_runBusHandles) do
		handle:Disconnect()
	end
	table.clear(_runBusHandles)
end

function CombatScheduler:BindRunBus(runBus: CombatTypes.EventBus?): ()
	CombatScheduler:UnbindRunBus()
	local bus = runBus or Services.RunBus
	if bus == nil then
		return
	end

	local clearHandle = bus.OnEncounterClear:Subscribe(function(event: CombatTypes.EncounterEvent)
		if event.EncounterId ~= "" then
			CombatScheduler:CancelEncounter(event.EncounterId)
		else
			CombatScheduler:CancelEncounter(nil)
		end
		CombatScheduler:CancelEncounter("__ActiveEncounter__")
	end, 10)
	table.insert(_runBusHandles, clearHandle)
end

function CombatScheduler:CreateScope(ownerEntityId: string?, encounterId: string?): TimerScope
	_scopeSeq += 1
	local scopeId = _scopeSeq
	local cancelled = false
	local scopeTimers: { CombatTypes.TimerHandle } = {}

	local scope: TimerScope = {
		OwnerEntityId = ownerEntityId,
		EncounterId = encounterId,

		Delay = function(_self: TimerScope, seconds: number, fn: () -> ()): CombatTypes.TimerHandle
			if cancelled then
				return {
					Cancel = function(_h: CombatTypes.TimerHandle): () end,
					IsActive = function(_h: CombatTypes.TimerHandle): boolean
						return false
					end,
				}
			end
			local handle = scheduleDelayInternal(seconds, fn, ownerEntityId, encounterId, scopeId)
			table.insert(scopeTimers, handle)
			return handle
		end,

		Every = function(_self: TimerScope, interval: number, duration: number, fn: () -> ()): CombatTypes.TimerHandle
			if cancelled then
				return {
					Cancel = function(_h: CombatTypes.TimerHandle): () end,
					IsActive = function(_h: CombatTypes.TimerHandle): boolean
						return false
					end,
				}
			end
			local handle = scheduleEveryInternal(interval, duration, fn, ownerEntityId, encounterId, scopeId)
			table.insert(scopeTimers, handle)
			return handle
		end,

		Cancel = function(_self: TimerScope): ()
			if cancelled then
				return
			end
			cancelled = true
			for _, handle in ipairs(scopeTimers) do
				handle:Cancel()
			end
			table.clear(scopeTimers)
			for _, timer in ipairs(_timers) do
				if timer.ScopeId == scopeId then
					timer.Active = false
				end
			end
			compactInactiveTimers()
		end,

		IsCancelled = function(_self: TimerScope): boolean
			return cancelled
		end,

		ActiveCount = function(_self: TimerScope): number
			if cancelled then
				return 0
			end
			local count = 0
			for _, timer in ipairs(_timers) do
				if timer.Active and timer.ScopeId == scopeId then
					count += 1
				end
			end
			return count
		end,
	}

	return scope
end

function CombatScheduler:Delay(
	seconds: number,
	fn: () -> (),
	ownerEntityId: string?,
	encounterId: string?
): CombatTypes.TimerHandle
	return scheduleDelayInternal(seconds, fn, ownerEntityId, encounterId, nil)
end

function CombatScheduler:Every(
	interval: number,
	duration: number,
	fn: () -> (),
	ownerEntityId: string?,
	encounterId: string?
): CombatTypes.TimerHandle
	return scheduleEveryInternal(interval, duration, fn, ownerEntityId, encounterId, nil)
end

function CombatScheduler:CancelEntity(entityOrId: CombatTypes.Entity | string): number
	local entityId = resolveEntityId(entityOrId)
	local cancelledCount = 0
	for _, timer in ipairs(_timers) do
		if timer.Active and timer.OwnerEntityId == entityId then
			timer.Active = false
			cancelledCount += 1
		end
	end
	if cancelledCount > 0 then
		compactInactiveTimers()
	end
	return cancelledCount
end

function CombatScheduler:CancelEncounter(encounterId: string?): number
	local cancelledCount = 0
	for _, timer in ipairs(_timers) do
		if timer.Active and timer.EncounterId ~= nil then
			if encounterId == nil or timer.EncounterId == encounterId then
				timer.Active = false
				cancelledCount += 1
			end
		end
	end
	if cancelledCount > 0 then
		compactInactiveTimers()
	end
	return cancelledCount
end

function CombatScheduler:GetActiveTimerCount(): number
	local count = 0
	for _, timer in ipairs(_timers) do
		if timer.Active then
			count += 1
		end
	end
	return count
end

function CombatScheduler:Tick(dt: number, now: number?): ()
	if #_timers == 0 then
		return
	end

	local useClock = isClockDriven(now)
	local currentTime = getNow(now)
	local stepDt = math.max(0, dt)

	-- Snapshot active timers so callbacks may safely schedule or cancel timers mid-tick.
	local snapshot = table.clone(_timers)
	for _, timer in ipairs(snapshot) do
		if not timer.Active then
			continue
		end

		if timer.Kind == "Delay" then
			if useClock then
				if currentTime >= timer.FireAt - EPSILON then
					timer.Active = false
					timer.Callback()
				end
			else
				timer.Remaining = math.max(0, timer.Remaining - stepDt)
				if timer.Remaining <= EPSILON then
					timer.Active = false
					timer.Callback()
				end
			end
		else
			-- Kind == "Every"
			if useClock then
				while
					timer.Active
					and currentTime >= timer.FireAt - EPSILON
					and timer.FireAt <= timer.ExpiresAt + EPSILON
				do
					timer.FireAt += timer.Interval
					timer.Callback()
				end
				if timer.Active and currentTime >= timer.ExpiresAt - EPSILON then
					timer.Active = false
				end
			else
				local budget = math.min(stepDt, math.max(0, timer.Remaining))
				local expired = stepDt >= timer.Remaining - EPSILON
				timer.Remaining = math.max(0, timer.Remaining - stepDt)

				while timer.Active and budget + EPSILON >= timer.NextFireIn do
					budget -= timer.NextFireIn
					timer.NextFireIn = timer.Interval
					timer.Callback()
				end
				if timer.Active then
					timer.NextFireIn = math.max(0, timer.NextFireIn - budget)
					if expired then
						timer.Active = false
					end
				end
			end
		end
	end

	compactInactiveTimers()
end

function CombatScheduler:Reset(): ()
	for _, timer in ipairs(_timers) do
		timer.Active = false
	end
	table.clear(_timers)
	CombatScheduler:UnbindRunBus()
	_clockOverride = nil
end

return CombatScheduler
