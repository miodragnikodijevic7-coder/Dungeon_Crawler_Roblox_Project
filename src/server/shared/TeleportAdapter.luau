--!strict

-- Wraps reserved-server routing + TeleportService:TeleportAsync with a clean headless mock mode for Studio/tests.
-- Uses Roblox's TeleportService:ReserveServer(placeId) + TeleportOptions.ReservedServerAccessCode.
-- Enforces Hard Rule 5: TeleportData passed to Game servers MUST contain ONLY { TicketId = string }.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TeleportService = game:GetService("TeleportService")

local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

export type PlayerRef = ProfileTypes.PlayerRef
export type TeleportDataPayload = RunTypes.TeleportDataPayload

export type MockTeleportRecord = {
	Kind: "ReserveServer" | "TeleportToGame" | "TeleportToLobby",
	PlaceId: number,
	AccessCode: string?,
	PrivateServerId: string?,
	PlayerUserIds: { number },
	TeleportData: TeleportDataPayload?,
	Timestamp: number,
}

local DEFAULT_MAX_RETRIES = 3
local DEFAULT_BASE_BACKOFF_SECONDS = 0.5

local _mockMode = RunService:IsStudio()
local _mockHistory: { MockTeleportRecord } = {}
local _mockReserveSeq = 0
local _maxRetries = DEFAULT_MAX_RETRIES
local _baseBackoffSeconds = DEFAULT_BASE_BACKOFF_SECONDS

local function extractUserIds(players: { PlayerRef }): { number }
	local ids: { number } = {}
	for index, playerRef in ipairs(players) do
		ids[index] = playerRef.UserId
	end
	return ids
end

local function extractRealPlayers(players: { PlayerRef }): { Player }
	local realPlayers: { Player } = {}
	for index, playerRef in ipairs(players) do
		assert(
			typeof(playerRef) == "Instance" and playerRef:IsA("Player"),
			"Live TeleportAdapter requires actual Player instances"
		)
		realPlayers[index] = playerRef
	end
	return realPlayers
end

local function validateStrictTeleportData(teleportData: TeleportDataPayload): (boolean, string?)
	if typeof(teleportData) ~= "table" then
		return false, "TeleportDataMustBeTable"
	end

	local raw = (teleportData :: unknown) :: { [string]: unknown }
	local ticketId = raw.TicketId
	if typeof(ticketId) ~= "string" or (ticketId :: string) == "" then
		return false, "TeleportDataMissingTicketId"
	end

	for key in pairs(raw) do
		if key ~= "TicketId" then
			return false, string.format("ForbiddenTeleportDataKey:%s", tostring(key))
		end
	end

	return true, nil
end

local TeleportAdapter = {}

function TeleportAdapter:SetMockMode(enabled: boolean): ()
	_mockMode = enabled
end

function TeleportAdapter:IsMockMode(): boolean
	return _mockMode
end

function TeleportAdapter:SetRetryConfig(maxRetries: number, baseBackoffSeconds: number): ()
	assert(maxRetries >= 1, "maxRetries must be >= 1")
	assert(baseBackoffSeconds >= 0, "baseBackoffSeconds must be >= 0")
	_maxRetries = maxRetries
	_baseBackoffSeconds = baseBackoffSeconds
end

function TeleportAdapter:GetMockHistory(): { MockTeleportRecord }
	return table.clone(_mockHistory)
end

function TeleportAdapter:ClearMockHistory(): ()
	table.clear(_mockHistory)
	_mockReserveSeq = 0
end

function TeleportAdapter:ReserveServer(placeId: number): (boolean, string?, string?)
	if _mockMode then
		_mockReserveSeq += 1
		local accessCode = string.format("MOCK_ACCESS_%d_%d", placeId, _mockReserveSeq)
		local privateServerId = string.format("MOCK_SERVER_%d_%d", placeId, _mockReserveSeq)
		local record: MockTeleportRecord = {
			Kind = "ReserveServer",
			PlaceId = placeId,
			AccessCode = accessCode,
			PrivateServerId = privateServerId,
			PlayerUserIds = {},
			TeleportData = nil,
			Timestamp = os.clock(),
		}
		table.insert(_mockHistory, record)
		return true, accessCode, privateServerId
	end

	assert(placeId > 0, "ReserveServer requires a valid published PlaceId > 0")
	local lastErr = "ReserveServerFailed"
	for attempt = 1, _maxRetries do
		local ok, accessCodeOrErr, privateServerId = pcall(function(): (string, string)
			return TeleportService:ReserveServer(placeId)
		end)
		if ok and typeof(accessCodeOrErr) == "string" and accessCodeOrErr ~= "" then
			local resolvedPrivateServerId = if typeof(privateServerId) == "string" and privateServerId ~= ""
				then privateServerId
				else accessCodeOrErr
			return true, accessCodeOrErr, resolvedPrivateServerId
		end
		lastErr = tostring(accessCodeOrErr)
		if attempt < _maxRetries and _baseBackoffSeconds > 0 then
			task.wait(_baseBackoffSeconds * (2 ^ (attempt - 1)))
		end
	end
	return false, nil, lastErr
end

function TeleportAdapter:TeleportToReservedServer(
	placeId: number,
	reservedServerAccessCode: string,
	players: { PlayerRef },
	teleportData: TeleportDataPayload,
	privateServerId: string?
): (boolean, string?)
	if #players == 0 then
		return false, "EmptyPlayerList"
	end
	if reservedServerAccessCode == "" then
		return false, "InvalidReservedServerAccessCode"
	end

	local validData, dataErr = validateStrictTeleportData(teleportData)
	if not validData then
		return false, dataErr
	end

	local strictPayload: TeleportDataPayload = {
		TicketId = teleportData.TicketId,
	}

	if _mockMode then
		local record: MockTeleportRecord = {
			Kind = "TeleportToGame",
			PlaceId = placeId,
			AccessCode = reservedServerAccessCode,
			PrivateServerId = privateServerId or reservedServerAccessCode,
			PlayerUserIds = extractUserIds(players),
			TeleportData = strictPayload,
			Timestamp = os.clock(),
		}
		table.insert(_mockHistory, record)
		return true, nil
	end

	assert(placeId > 0, "TeleportToReservedServer requires a valid published PlaceId > 0")
	local realPlayers = extractRealPlayers(players)
	local options = Instance.new("TeleportOptions")
	options.ReservedServerAccessCode = reservedServerAccessCode
	type WireTeleportValue = boolean | buffer | number | string | { [string]: WireTeleportValue } | { WireTeleportValue }
	local wirePayload: { [string]: WireTeleportValue } = {
		TicketId = strictPayload.TicketId,
	}
	options:SetTeleportData(wirePayload)

	local lastErr = "TeleportAsyncFailed"
	for attempt = 1, _maxRetries do
		local ok, err = pcall(function()
			TeleportService:TeleportAsync(placeId, realPlayers, options)
		end)
		if ok then
			return true, nil
		end
		lastErr = tostring(err)
		if attempt < _maxRetries and _baseBackoffSeconds > 0 then
			task.wait(_baseBackoffSeconds * (2 ^ (attempt - 1)))
		end
	end

	return false, lastErr
end

function TeleportAdapter:TeleportPartyToGame(
	placeId: number,
	players: { PlayerRef },
	teleportData: TeleportDataPayload
): (boolean, string?)
	if #players == 0 then
		return false, "EmptyPlayerList"
	end

	local validData, dataErr = validateStrictTeleportData(teleportData)
	if not validData then
		return false, dataErr
	end

	local reservedOk, accessCode, privateServerIdOrErr = TeleportAdapter:ReserveServer(placeId)
	if not reservedOk or accessCode == nil then
		return false, privateServerIdOrErr or "ReserveServerFailed"
	end

	return TeleportAdapter:TeleportToReservedServer(placeId, accessCode, players, teleportData, privateServerIdOrErr)
end

function TeleportAdapter:TeleportToLobby(placeId: number, players: { PlayerRef }): (boolean, string?)
	if #players == 0 then
		return false, "EmptyPlayerList"
	end

	if _mockMode then
		local record: MockTeleportRecord = {
			Kind = "TeleportToLobby",
			PlaceId = placeId,
			AccessCode = nil,
			PrivateServerId = nil,
			PlayerUserIds = extractUserIds(players),
			TeleportData = nil,
			Timestamp = os.clock(),
		}
		table.insert(_mockHistory, record)
		return true, nil
	end

	assert(placeId > 0, "TeleportToLobby requires a valid published PlaceId > 0")
	local realPlayers = extractRealPlayers(players)
	local lastErr = "TeleportToLobbyFailed"

	for attempt = 1, _maxRetries do
		local ok, err = pcall(function()
			TeleportService:TeleportAsync(placeId, realPlayers)
		end)
		if ok then
			return true, nil
		end
		lastErr = tostring(err)
		if attempt < _maxRetries and _baseBackoffSeconds > 0 then
			task.wait(_baseBackoffSeconds * (2 ^ (attempt - 1)))
		end
	end

	return false, lastErr
end

return TeleportAdapter
