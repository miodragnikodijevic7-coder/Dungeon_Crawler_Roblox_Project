--!strict

-- Cross-place run manifest handoff via DataStoreService (using DataService's automatic Studio mock fallback).
-- Hard Rule 5: WriteManifest (fresh UUID key) + DataService:SaveAndRelease(player) BEFORE calling TeleportAdapter,
-- and pass ONLY { TicketId = manifest.TicketId } in TeleportData.

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local DataService = require(script.Parent.DataService)

export type RunManifest = RunTypes.RunManifest
export type PlayerLoadout = RunTypes.PlayerLoadout
export type TeleportDataPayload = RunTypes.TeleportDataPayload
export type PlayerRef = ProfileTypes.PlayerRef

local MANIFEST_STORE_NAME = "RunManifests_v1"
local KEY_PREFIX = "Manifest_"
local DEFAULT_MAX_RETRIES = 4
local DEFAULT_BASE_BACKOFF_SECONDS = 0.25

local _maxRetries = DEFAULT_MAX_RETRIES
local _baseBackoffSeconds = DEFAULT_BASE_BACKOFF_SECONDS
local _fallbackSeq = 0

local function makeManifestKey(ticketId: string): string
	return KEY_PREFIX .. ticketId
end

local function isValidLoadout(value: unknown): boolean
	if typeof(value) ~= "table" then
		return false
	end
	local loadout = value :: { [string]: unknown }
	return typeof(loadout.ClassId) == "string"
		and (loadout.ClassId :: string) ~= ""
		and typeof(loadout.RaceId) == "string"
		and (loadout.RaceId :: string) ~= ""
		and typeof(loadout.StarterWeaponId) == "string"
		and (loadout.StarterWeaponId :: string) ~= ""
end

local function filterPositiveUserIds(userIds: { number }): { number }?
	local positive: { number } = {}
	for _, uid in ipairs(userIds) do
		if uid > 0 then
			table.insert(positive, uid)
		end
	end
	return if #positive > 0 then positive else nil
end

local function validateManifestSchema(raw: unknown): (boolean, string?)
	if typeof(raw) ~= "table" then
		return false, "ManifestMustBeTable"
	end

	local m = raw :: { [string]: unknown }
	if typeof(m.TicketId) ~= "string" or (m.TicketId :: string) == "" then
		return false, "InvalidTicketId"
	end
	if typeof(m.Seed) ~= "number" then
		return false, "InvalidSeed"
	end
	-- Allow negative Studio local-server test UserIds (e.g. -1, -2); reject only 0 or non-numbers.
	if typeof(m.HostUserId) ~= "number" or (m.HostUserId :: number) == 0 then
		return false, "InvalidHostUserId"
	end
	if typeof(m.LobbyConfig) ~= "table" then
		return false, "InvalidLobbyConfig"
	end

	local cfg = m.LobbyConfig :: { [string]: unknown }
	if typeof(cfg.ActId) ~= "string" or (cfg.ActId :: string) == "" then
		return false, "InvalidLobbyActId"
	end
	if typeof(cfg.EnabledPackIds) ~= "table" then
		return false, "InvalidEnabledPackIds"
	end

	if typeof(m.MemberUserIds) ~= "table" then
		return false, "InvalidMemberUserIds"
	end
	local memberUserIds = m.MemberUserIds :: { number }
	if #memberUserIds == 0 then
		return false, "EmptyMemberUserIds"
	end

	if typeof(m.MemberLoadouts) ~= "table" then
		return false, "InvalidMemberLoadouts"
	end
	local loadouts = m.MemberLoadouts :: { [string]: unknown }
	for _, userId in ipairs(memberUserIds) do
		if typeof(userId) ~= "number" or userId == 0 then
			return false, "InvalidMemberUserId"
		end
		local loadout = loadouts[tostring(userId)]
		if not isValidLoadout(loadout) then
			return false, string.format("MissingOrInvalidLoadoutForUser_%d", userId)
		end
	end

	return true, nil
end

local RunHandoffService = {}

function RunHandoffService:SetRetryConfig(maxRetries: number, baseBackoffSeconds: number): ()
	assert(maxRetries >= 1, "maxRetries must be >= 1")
	assert(baseBackoffSeconds >= 0, "baseBackoffSeconds must be >= 0")
	_maxRetries = maxRetries
	_baseBackoffSeconds = baseBackoffSeconds
end

function RunHandoffService:GenerateTicketId(): string
	local ok, guid = pcall(function()
		return HttpService:GenerateGUID(false)
	end)
	if ok and typeof(guid) == "string" and guid ~= "" then
		return guid
	end
	_fallbackSeq += 1
	return string.format("ticket-%d-%d", os.time(), _fallbackSeq)
end

function RunHandoffService:WriteManifest(manifest: RunManifest): (boolean, string?)
	if manifest.TicketId == "" then
		manifest.TicketId = RunHandoffService:GenerateTicketId()
	end
	if manifest.CreatedAt == 0 then
		manifest.CreatedAt = os.time()
	end

	local valid, validationErr = validateManifestSchema(manifest)
	if not valid then
		return false, validationErr
	end

	local key = makeManifestKey(manifest.TicketId)
	local positiveUserIds = filterPositiveUserIds(manifest.MemberUserIds)
	local alreadyExists = false
	local idempotentMatch = false
	local lastErr = "WriteManifestFailed"

	for attempt = 1, _maxRetries do
		alreadyExists = false
		idempotentMatch = false
		local store = DataService:OpenStore(MANIFEST_STORE_NAME)
		local ok, err = pcall(function()
			store:UpdateAsync(key, function(existing: any): (any, { number }?)
				if existing ~= nil then
					if
						typeof(existing) == "table"
						and (existing :: { [string]: any }).TicketId == manifest.TicketId
						and (existing :: { [string]: any }).HostUserId == manifest.HostUserId
						and (existing :: { [string]: any }).CreatedAt == manifest.CreatedAt
					then
						idempotentMatch = true
						return nil, nil
					end
					alreadyExists = true
					return nil, nil
				end
				return manifest, positiveUserIds
			end)
		end)

		if ok then
			if idempotentMatch then
				return true, nil
			end
			if alreadyExists then
				return false, "DuplicateTicketId"
			end
			return true, nil
		end

		lastErr = tostring(err)
		if attempt < _maxRetries and _baseBackoffSeconds > 0 then
			task.wait(_baseBackoffSeconds * (2 ^ (attempt - 1)))
		end
	end

	return false, lastErr
end

function RunHandoffService:ReadManifest(ticketId: string): (RunManifest?, string?)
	if typeof(ticketId) ~= "string" or ticketId == "" then
		return nil, "InvalidTicketId"
	end

	local key = makeManifestKey(ticketId)
	local lastErr = "ReadManifestFailed"

	for attempt = 1, _maxRetries do
		local store = DataService:OpenStore(MANIFEST_STORE_NAME)
		local ok, result = pcall(function()
			return store:GetAsync(key)
		end)

		if ok then
			if result == nil then
				return nil, "ManifestNotFound"
			end
			local valid, validationErr = validateManifestSchema(result)
			if not valid then
				return nil, validationErr
			end
			return result :: RunManifest, nil
		end

		lastErr = tostring(result)
		if attempt < _maxRetries and _baseBackoffSeconds > 0 then
			task.wait(_baseBackoffSeconds * (2 ^ (attempt - 1)))
		end
	end

	return nil, lastErr
end

function RunHandoffService:ValidateMember(
	manifest: RunManifest,
	playerRef: PlayerRef
): (boolean, PlayerLoadout?, string?)
	local userId = playerRef.UserId
	local isMember = false
	for _, memberUserId in ipairs(manifest.MemberUserIds) do
		if memberUserId == userId then
			isMember = true
			break
		end
	end

	if not isMember then
		return false, nil, "UserNotInManifest"
	end

	local loadout = manifest.MemberLoadouts[tostring(userId)]
	if not isValidLoadout(loadout) then
		return false, nil, "InvalidMemberLoadout"
	end

	return true, loadout, nil
end

function RunHandoffService:BuildTeleportData(manifest: RunManifest): TeleportDataPayload
	assert(
		typeof(manifest.TicketId) == "string" and manifest.TicketId ~= "",
		"RunManifest.TicketId must be a non-empty string before building TeleportData"
	)
	return {
		TicketId = manifest.TicketId,
	}
end

return RunHandoffService
