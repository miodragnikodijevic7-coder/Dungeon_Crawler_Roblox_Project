--!strict

-- 2-phase priority EventBus with Spirit-override ordering and safe Disconnect() handles.
-- Phase 1 (Modify*): mutable context, ascending Priority, Spirit overrides always run last.
-- Phase 2 (On*): post-resolution notifications, ascending Priority.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

export type DisconnectHandle = CombatTypes.DisconnectHandle
export type ModifyHookName = CombatTypes.ModifyHookName
export type OnHookName = CombatTypes.OnHookName
export type ModifyChannel<T> = CombatTypes.ModifyChannel<T>
export type OnChannel<T> = CombatTypes.OnChannel<T>
export type EventBus = CombatTypes.EventBus

type ModifyListener<T> = {
	Callback: (context: T) -> (),
	Priority: number,
	IsSpiritOverride: boolean,
	Order: number,
	Active: boolean,
}

type OnListener<T> = {
	Callback: (payload: T) -> (),
	Priority: number,
	Order: number,
	Active: boolean,
}

local Priority = table.freeze({
	Early = 10,
	Default = 100,
	Late = 200,
})

local ModifyHooks = table.freeze({
	ModifyM1 = "ModifyM1" :: ModifyHookName,
	ModifyM2 = "ModifyM2" :: ModifyHookName,
	ModifyCritical = "ModifyCritical" :: ModifyHookName,
	ModifyDash = "ModifyDash" :: ModifyHookName,
	ModifyParry = "ModifyParry" :: ModifyHookName,
	ModifyScrollCast = "ModifyScrollCast" :: ModifyHookName,
	ModifyDamageOutgoing = "ModifyDamageOutgoing" :: ModifyHookName,
	ModifyDamageIncoming = "ModifyDamageIncoming" :: ModifyHookName,
	ModifyCampfireOptions = "ModifyCampfireOptions" :: ModifyHookName,
	ModifyCanLearnScroll = "ModifyCanLearnScroll" :: ModifyHookName,
})

local OnHooks = table.freeze({
	OnM1Start = "OnM1Start" :: OnHookName,
	OnHit = "OnHit" :: OnHookName,
	OnCritical = "OnCritical" :: OnHookName,
	OnM2Cast = "OnM2Cast" :: OnHookName,
	OnDashStart = "OnDashStart" :: OnHookName,
	OnDashEnd = "OnDashEnd" :: OnHookName,
	OnParrySuccess = "OnParrySuccess" :: OnHookName,
	OnParryFail = "OnParryFail" :: OnHookName,
	OnScrollCast = "OnScrollCast" :: OnHookName,
	OnTakeDamage = "OnTakeDamage" :: OnHookName,
	OnShieldBreak = "OnShieldBreak" :: OnHookName,
	OnKill = "OnKill" :: OnHookName,
	OnEncounterStart = "OnEncounterStart" :: OnHookName,
	OnEncounterClear = "OnEncounterClear" :: OnHookName,
	OnCampfireEnter = "OnCampfireEnter" :: OnHookName,
})

local function createModifyChannel<T>(): ModifyChannel<T>
	local listeners: { ModifyListener<T> } = {}
	local nextOrder = 0
	local needsSort = false
	local dispatchDepth = 0
	local needsCompact = false

	local function compact(): ()
		local writeIndex = 1
		for readIndex = 1, #listeners do
			local listener = listeners[readIndex]
			if listener.Active then
				if writeIndex ~= readIndex then
					listeners[writeIndex] = listener
				end
				writeIndex += 1
			end
		end
		for clearIndex = writeIndex, #listeners do
			listeners[clearIndex] = nil
		end
		needsCompact = false
	end

	local function sortIfNeeded(): ()
		if not needsSort then
			return
		end
		table.sort(listeners, function(a: ModifyListener<T>, b: ModifyListener<T>): boolean
			if a.IsSpiritOverride ~= b.IsSpiritOverride then
				return not a.IsSpiritOverride
			end
			if a.Priority ~= b.Priority then
				return a.Priority < b.Priority
			end
			return a.Order < b.Order
		end)
		needsSort = false
	end

	local channel: ModifyChannel<T> = {
		Subscribe = function(
			_self: ModifyChannel<T>,
			callback: (context: T) -> (),
			priority: number?,
			isSpiritOverride: boolean?
		): DisconnectHandle
			nextOrder += 1
			local listener: ModifyListener<T> = {
				Callback = callback,
				Priority = if priority ~= nil then priority else Priority.Default,
				IsSpiritOverride = isSpiritOverride == true,
				Order = nextOrder,
				Active = true,
			}
			table.insert(listeners, listener)
			needsSort = true

			local handle: DisconnectHandle = {
				Disconnect = function(_handleSelf: DisconnectHandle?): ()
					if not listener.Active then
						return
					end
					listener.Active = false
					if dispatchDepth == 0 then
						compact()
					else
						needsCompact = true
					end
				end,
				IsConnected = function(_handleSelf: DisconnectHandle?): boolean
					return listener.Active
				end,
			}
			return handle
		end,

		Run = function(_self: ModifyChannel<T>, context: T): T
			sortIfNeeded()
			local snapshot: { ModifyListener<T> } = {}
			for _, listener in ipairs(listeners) do
				if listener.Active then
					table.insert(snapshot, listener)
				end
			end

			dispatchDepth += 1
			local ok, err = pcall(function()
				for _, listener in ipairs(snapshot) do
					if listener.Active then
						listener.Callback(context)
					end
				end
			end)
			dispatchDepth -= 1

			if dispatchDepth == 0 and needsCompact then
				compact()
			end

			if not ok then
				error(err, 0)
			end
			return context
		end,

		Clear = function(_self: ModifyChannel<T>): ()
			for _, listener in ipairs(listeners) do
				listener.Active = false
			end
			if dispatchDepth == 0 then
				table.clear(listeners)
				needsCompact = false
				needsSort = false
			else
				needsCompact = true
			end
		end,

		Count = function(_self: ModifyChannel<T>): number
			local count = 0
			for _, listener in ipairs(listeners) do
				if listener.Active then
					count += 1
				end
			end
			return count
		end,
	}

	return channel
end

local function createOnChannel<T>(): OnChannel<T>
	local listeners: { OnListener<T> } = {}
	local nextOrder = 0
	local needsSort = false
	local dispatchDepth = 0
	local needsCompact = false

	local function compact(): ()
		local writeIndex = 1
		for readIndex = 1, #listeners do
			local listener = listeners[readIndex]
			if listener.Active then
				if writeIndex ~= readIndex then
					listeners[writeIndex] = listener
				end
				writeIndex += 1
			end
		end
		for clearIndex = writeIndex, #listeners do
			listeners[clearIndex] = nil
		end
		needsCompact = false
	end

	local function sortIfNeeded(): ()
		if not needsSort then
			return
		end
		table.sort(listeners, function(a: OnListener<T>, b: OnListener<T>): boolean
			if a.Priority ~= b.Priority then
				return a.Priority < b.Priority
			end
			return a.Order < b.Order
		end)
		needsSort = false
	end

	local channel: OnChannel<T> = {
		Subscribe = function(_self: OnChannel<T>, callback: (payload: T) -> (), priority: number?): DisconnectHandle
			nextOrder += 1
			local listener: OnListener<T> = {
				Callback = callback,
				Priority = if priority ~= nil then priority else Priority.Default,
				Order = nextOrder,
				Active = true,
			}
			table.insert(listeners, listener)
			needsSort = true

			local handle: DisconnectHandle = {
				Disconnect = function(_handleSelf: DisconnectHandle?): ()
					if not listener.Active then
						return
					end
					listener.Active = false
					if dispatchDepth == 0 then
						compact()
					else
						needsCompact = true
					end
				end,
				IsConnected = function(_handleSelf: DisconnectHandle?): boolean
					return listener.Active
				end,
			}
			return handle
		end,

		Emit = function(_self: OnChannel<T>, payload: T): ()
			sortIfNeeded()
			local snapshot: { OnListener<T> } = {}
			for _, listener in ipairs(listeners) do
				if listener.Active then
					table.insert(snapshot, listener)
				end
			end

			dispatchDepth += 1
			local ok, err = pcall(function()
				for _, listener in ipairs(snapshot) do
					if listener.Active then
						listener.Callback(payload)
					end
				end
			end)
			dispatchDepth -= 1

			if dispatchDepth == 0 and needsCompact then
				compact()
			end

			if not ok then
				error(err, 0)
			end
		end,

		Clear = function(_self: OnChannel<T>): ()
			for _, listener in ipairs(listeners) do
				listener.Active = false
			end
			if dispatchDepth == 0 then
				table.clear(listeners)
				needsCompact = false
				needsSort = false
			else
				needsCompact = true
			end
		end,

		Count = function(_self: OnChannel<T>): number
			local count = 0
			for _, listener in ipairs(listeners) do
				if listener.Active then
					count += 1
				end
			end
			return count
		end,
	}

	return channel
end

local EventBusModule = {}
EventBusModule.Priority = Priority
EventBusModule.ModifyHooks = ModifyHooks
EventBusModule.OnHooks = OnHooks

function EventBusModule.new(): EventBus
	local modifyM1 = createModifyChannel() :: ModifyChannel<CombatTypes.ActionContext>
	local modifyM2 = createModifyChannel() :: ModifyChannel<CombatTypes.ActionContext>
	local modifyCritical = createModifyChannel() :: ModifyChannel<CombatTypes.ActionContext>
	local modifyDash = createModifyChannel() :: ModifyChannel<CombatTypes.DashContext>
	local modifyParry = createModifyChannel() :: ModifyChannel<CombatTypes.ParryContext>
	local modifyScrollCast = createModifyChannel() :: ModifyChannel<CombatTypes.ScrollCastContext>
	local modifyDamageOutgoing = createModifyChannel() :: ModifyChannel<CombatTypes.DamagePacket>
	local modifyDamageIncoming = createModifyChannel() :: ModifyChannel<CombatTypes.DamagePacket>
	local modifyCampfireOptions = createModifyChannel() :: ModifyChannel<CombatTypes.CampfireOptionsContext>
	local modifyCanLearnScroll = createModifyChannel() :: ModifyChannel<CombatTypes.CanLearnScrollContext>

	local onM1Start = createOnChannel() :: OnChannel<CombatTypes.ActionContext>
	local onHit = createOnChannel() :: OnChannel<CombatTypes.HitEvent>
	local onCritical = createOnChannel() :: OnChannel<CombatTypes.ActionContext>
	local onM2Cast = createOnChannel() :: OnChannel<CombatTypes.ActionContext>
	local onDashStart = createOnChannel() :: OnChannel<CombatTypes.DashContext>
	local onDashEnd = createOnChannel() :: OnChannel<CombatTypes.DashContext>
	local onParrySuccess = createOnChannel() :: OnChannel<CombatTypes.ParryContext>
	local onParryFail = createOnChannel() :: OnChannel<CombatTypes.ParryContext>
	local onScrollCast = createOnChannel() :: OnChannel<CombatTypes.ScrollCastContext>
	local onTakeDamage = createOnChannel() :: OnChannel<CombatTypes.TakeDamageEvent>
	local onShieldBreak = createOnChannel() :: OnChannel<CombatTypes.ShieldBreakEvent>
	local onKill = createOnChannel() :: OnChannel<CombatTypes.KillEvent>
	local onEncounterStart = createOnChannel() :: OnChannel<CombatTypes.EncounterEvent>
	local onEncounterClear = createOnChannel() :: OnChannel<CombatTypes.EncounterEvent>
	local onCampfireEnter = createOnChannel() :: OnChannel<CombatTypes.CampfireEnterEvent>

	local bus: EventBus = {
		ModifyM1 = modifyM1,
		ModifyM2 = modifyM2,
		ModifyCritical = modifyCritical,
		ModifyDash = modifyDash,
		ModifyParry = modifyParry,
		ModifyScrollCast = modifyScrollCast,
		ModifyDamageOutgoing = modifyDamageOutgoing,
		ModifyDamageIncoming = modifyDamageIncoming,
		ModifyCampfireOptions = modifyCampfireOptions,
		ModifyCanLearnScroll = modifyCanLearnScroll,

		OnM1Start = onM1Start,
		OnHit = onHit,
		OnCritical = onCritical,
		OnM2Cast = onM2Cast,
		OnDashStart = onDashStart,
		OnDashEnd = onDashEnd,
		OnParrySuccess = onParrySuccess,
		OnParryFail = onParryFail,
		OnScrollCast = onScrollCast,
		OnTakeDamage = onTakeDamage,
		OnShieldBreak = onShieldBreak,
		OnKill = onKill,
		OnEncounterStart = onEncounterStart,
		OnEncounterClear = onEncounterClear,
		OnCampfireEnter = onCampfireEnter,

		ClearAll = function(_self: EventBus): ()
			modifyM1:Clear()
			modifyM2:Clear()
			modifyCritical:Clear()
			modifyDash:Clear()
			modifyParry:Clear()
			modifyScrollCast:Clear()
			modifyDamageOutgoing:Clear()
			modifyDamageIncoming:Clear()
			modifyCampfireOptions:Clear()
			modifyCanLearnScroll:Clear()

			onM1Start:Clear()
			onHit:Clear()
			onCritical:Clear()
			onM2Cast:Clear()
			onDashStart:Clear()
			onDashEnd:Clear()
			onParrySuccess:Clear()
			onParryFail:Clear()
			onScrollCast:Clear()
			onTakeDamage:Clear()
			onShieldBreak:Clear()
			onKill:Clear()
			onEncounterStart:Clear()
			onEncounterClear:Clear()
			onCampfireEnter:Clear()
		end,
	}

	return bus
end

return EventBusModule
