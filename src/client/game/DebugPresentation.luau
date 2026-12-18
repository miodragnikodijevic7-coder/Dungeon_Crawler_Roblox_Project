--!strict

-- Minimal Game client presentation logger (zero UI/VFX/SFX).
-- Subscribes to PresentationEvent and RunStateSync and formats payloads cleanly in Output.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local _presentationConn: RBXScriptConnection? = nil
local _stateSyncConn: RBXScriptConnection? = nil

local function formatValue(value: unknown): string
	local t = typeof(value)
	if t == "string" then
		return string.format("%q", value :: string)
	elseif t == "number" then
		local num = value :: number
		if num == math.floor(num) then
			return tostring(num)
		end
		return string.format("%.3f", num)
	elseif t == "boolean" then
		return tostring(value)
	elseif t == "table" then
		local list = value :: { unknown }
		if #list > 0 then
			local items: { string } = {}
			for i = 1, math.min(#list, 6) do
				table.insert(items, formatValue(list[i]))
			end
			if #list > 6 then
				table.insert(items, "...")
			end
			return "[" .. table.concat(items, ", ") .. "]"
		end
		return "{...}"
	end
	return tostring(value)
end

local function formatPayload(payload: unknown): string
	if typeof(payload) ~= "table" then
		return formatValue(payload)
	end

	local tbl = payload :: { [string]: unknown }
	local priorityKeys = { "AnimKey", "VfxKey", "SfxKey" }
	local seen: { [string]: boolean } = {}
	local parts: { string } = {}

	for _, key in ipairs(priorityKeys) do
		local val = tbl[key]
		if val ~= nil then
			seen[key] = true
			table.insert(parts, string.format("%s=%s", key, formatValue(val)))
		end
	end

	local remainingKeys: { string } = {}
	for key in pairs(tbl) do
		if typeof(key) == "string" and not seen[key] then
			table.insert(remainingKeys, key)
		end
	end
	table.sort(remainingKeys)

	for _, key in ipairs(remainingKeys) do
		table.insert(parts, string.format("%s=%s", key, formatValue(tbl[key])))
	end

	return table.concat(parts, " ")
end

local DebugPresentation = {}

function DebugPresentation:FormatPayload(payload: unknown): string
	return formatPayload(payload)
end

function DebugPresentation:Start(): ()
	if _presentationConn ~= nil then
		return
	end

	local gameRemotes = Remotes.GetGameRemotes()

	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(
		function(eventType: unknown, payload: unknown)
			print(string.format("[Presentation] %s | %s", tostring(eventType), formatPayload(payload)))
		end
	)

	_stateSyncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(function(syncPayload: unknown)
		if typeof(syncPayload) ~= "table" then
			return
		end
		local tbl = syncPayload :: { [string]: unknown }
		local state = tbl["State"]
		if typeof(state) == "table" then
			local s = state :: { [string]: unknown }
			print(
				string.format(
					"[RunStateSync] Phase=%s Act=%s Node=%s PendingShards=%s BankedShards=%s Mult=%s",
					tostring(s["Phase"]),
					tostring(s["ActIndex"]),
					tostring(s["CurrentNodeId"]),
					tostring(s["PendingShards"]),
					tostring(s["BankedShards"]),
					tostring(s["RewardMultiplier"])
				)
			)
		end
	end)
end

function DebugPresentation:IsRunning(): boolean
	return _presentationConn ~= nil
end

function DebugPresentation:Toggle(): boolean
	if _presentationConn ~= nil then
		DebugPresentation:Stop()
		return false
	end
	DebugPresentation:Start()
	return true
end

function DebugPresentation:Stop(): ()
	if _presentationConn ~= nil then
		_presentationConn:Disconnect()
		_presentationConn = nil
	end
	if _stateSyncConn ~= nil then
		_stateSyncConn:Disconnect()
		_stateSyncConn = nil
	end
end

return DebugPresentation
