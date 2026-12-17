--!strict

-- Backend-only presentation event bus.
-- Exposes string keys (AnimKey, VfxKey, SfxKey, etc.) to clients via Remotes.PresentationEvent
-- and supports in-memory capture / local listeners for headless backend tests.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

-- Remote boundary payload: { [string]: any } is explicitly permitted by Hard Rule 3.
export type PresentationPayload = { [string]: any }

export type CapturedPresentationEvent = {
	EventType: string,
	Payload: PresentationPayload,
	TargetUserId: number?,
	Timestamp: number,
}

export type PresentationListener = (eventType: string, payload: PresentationPayload) -> ()

type ListenerEntry = {
	Callback: PresentationListener,
	Active: boolean,
}

local _listeners: { ListenerEntry } = {}
local _captureEnabled = false
local _captured: { CapturedPresentationEvent } = {}
local _remoteBroadcastEnabled = true

local function notifyListeners(eventType: string, payload: PresentationPayload): ()
	local snapshot: { ListenerEntry } = {}
	for _, entry in ipairs(_listeners) do
		if entry.Active then
			table.insert(snapshot, entry)
		end
	end
	for _, entry in ipairs(snapshot) do
		if entry.Active then
			entry.Callback(eventType, payload)
		end
	end
end

local PresentationBus = {}

function PresentationBus:Emit(eventType: string, payload: PresentationPayload): ()
	assert(typeof(eventType) == "string" and eventType ~= "", "PresentationBus:Emit requires a non-empty eventType")
	assert(typeof(payload) == "table", "PresentationBus:Emit requires a table payload")

	if _captureEnabled then
		table.insert(_captured, {
			EventType = eventType,
			Payload = payload,
			TargetUserId = nil,
			Timestamp = os.clock(),
		})
	end

	notifyListeners(eventType, payload)

	if _remoteBroadcastEnabled and RunService:IsServer() then
		local presentationRemote = Remotes.GetRemote(Remotes.Names.Game.PresentationEvent)
		presentationRemote:FireAllClients(eventType, payload)
	end
end

function PresentationBus:EmitToPlayer(player: Player, eventType: string, payload: PresentationPayload): ()
	assert(typeof(eventType) == "string" and eventType ~= "", "PresentationBus:EmitToPlayer requires a non-empty eventType")
	assert(typeof(payload) == "table", "PresentationBus:EmitToPlayer requires a table payload")

	if _captureEnabled then
		table.insert(_captured, {
			EventType = eventType,
			Payload = payload,
			TargetUserId = player.UserId,
			Timestamp = os.clock(),
		})
	end

	notifyListeners(eventType, payload)

	if _remoteBroadcastEnabled and RunService:IsServer() then
		local presentationRemote = Remotes.GetRemote(Remotes.Names.Game.PresentationEvent)
		presentationRemote:FireClient(player, eventType, payload)
	end
end

function PresentationBus:Subscribe(listener: PresentationListener): CombatTypes.DisconnectHandle
	local entry: ListenerEntry = {
		Callback = listener,
		Active = true,
	}
	table.insert(_listeners, entry)

	local handle: CombatTypes.DisconnectHandle = {
		Disconnect = function(_handleSelf: CombatTypes.DisconnectHandle?): ()
			if not entry.Active then
				return
			end
			entry.Active = false
			for index = #_listeners, 1, -1 do
				if _listeners[index] == entry then
					table.remove(_listeners, index)
					break
				end
			end
		end,
		IsConnected = function(_handleSelf: CombatTypes.DisconnectHandle?): boolean
			return entry.Active
		end,
	}
	return handle
end

function PresentationBus:SetRemoteBroadcastEnabled(enabled: boolean): ()
	_remoteBroadcastEnabled = enabled
end

function PresentationBus:SetCaptureEnabled(enabled: boolean): ()
	_captureEnabled = enabled
end

function PresentationBus:GetCaptured(): { CapturedPresentationEvent }
	return table.clone(_captured)
end

function PresentationBus:ClearCaptured(): ()
	table.clear(_captured)
end

function PresentationBus:Reset(): ()
	for _, entry in ipairs(_listeners) do
		entry.Active = false
	end
	table.clear(_listeners)
	table.clear(_captured)
	_captureEnabled = false
	_remoteBroadcastEnabled = true
end

return PresentationBus
