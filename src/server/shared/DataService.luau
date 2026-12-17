--!strict

-- DataStoreService wrapper with automatic Studio in-memory MockDataStore fallback,
-- retry/backoff, UpdateAsync session locking, RTBF-compliant User_{UserId} keys, and BindToClose safety.

local DataStoreService = game:GetService("DataStoreService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)

export type PlayerRef = ProfileTypes.PlayerRef
export type PlayerProfile = ProfileTypes.PlayerProfile
export type SessionLock = ProfileTypes.SessionLock

-- DataStore boundary permits `any` strictly for serialized DataStore payloads (Hard Rule 3).
export type DataStoreAdapter = {
	Name: string,
	IsMock: boolean,
	GetAsync: (self: DataStoreAdapter, key: string) -> any,
	SetAsync: (self: DataStoreAdapter, key: string, value: any, userIds: { number }?) -> (),
	UpdateAsync: (
		self: DataStoreAdapter,
		key: string,
		transform: (oldValue: any) -> (any, { number }?)
	) -> any,
	RemoveAsync: (self: DataStoreAdapter, key: string) -> any,
}

export type DataServiceInstance = {
	OpenStore: (self: DataServiceInstance, storeName: string) -> DataStoreAdapter,
	LoadProfile: (self: DataServiceInstance, playerRef: PlayerRef) -> (PlayerProfile?, string?),
	GetProfile: (self: DataServiceInstance, playerRef: PlayerRef) -> PlayerProfile?,
	MutateProfile: (
		self: DataServiceInstance,
		playerRef: PlayerRef,
		mutator: (profile: PlayerProfile) -> ()
	) -> boolean,
	SaveProfile: (self: DataServiceInstance, playerRef: PlayerRef) -> (boolean, string?),
	SaveAndRelease: (self: DataServiceInstance, playerRef: PlayerRef) -> (boolean, string?),
	RefreshSessionLocks: (self: DataServiceInstance) -> number,
	StartAutoRefresh: (self: DataServiceInstance, intervalSeconds: number?) -> (),
	StopAutoRefresh: (self: DataServiceInstance) -> (),
	HasLoadedProfile: (self: DataServiceInstance, playerRef: PlayerRef) -> boolean,
	GetActiveUserIds: (self: DataServiceInstance) -> { number },
	SetMockMode: (self: DataServiceInstance, enabled: boolean) -> (),
	IsUsingMockStore: (self: DataServiceInstance) -> boolean,
	SetRetryConfig: (self: DataServiceInstance, maxRetries: number, baseBackoffSeconds: number) -> (),
	SetSessionLockTimeout: (self: DataServiceInstance, timeoutSeconds: number) -> (),
	SetClockOverride: (self: DataServiceInstance, clockFn: (() -> number)?) -> (),
	ResetForTests: (self: DataServiceInstance, clearMockData: boolean?) -> (),
	CreateIsolatedSession: (serverLabel: string) -> DataServiceInstance,
}

local PROFILE_STORE_NAME = "PlayerProfiles_v1"
local PROFILE_VERSION = 1
local DEFAULT_MAX_RETRIES = 4
local DEFAULT_MAX_LOCK_RETRIES = 4
local DEFAULT_BASE_BACKOFF_SECONDS = 0.25
local DEFAULT_LOCK_TIMEOUT_SECONDS = 1800 -- 30 minutes stale lock recovery
local DEFAULT_LOCK_REFRESH_INTERVAL_SECONDS = 300 -- 5 minutes autosave/lock heartbeat
local BIND_TO_CLOSE_TIMEOUT_SECONDS = 25

local _forceMockMode = false
local _autoStudioFallbackTriggered = false
local _mockStoreBuckets: { [string]: { [string]: any } } = {}
local _liveStoreCache: { [string]: DataStore } = {}
local _lockSequence = 0
local _bindToCloseRegistered = false

local function deepCopy(value: any): any
	if typeof(value) ~= "table" then
		return value
	end
	local copy: { [any]: any } = {}
	for k, v in pairs(value) do
		copy[deepCopy(k)] = deepCopy(v)
	end
	return copy
end

local function isStudioApiUnavailableError(errText: string): boolean
	local lower = string.lower(errText)
	if string.find(lower, "502", 1, true) ~= nil then
		return true
	end
	if string.find(lower, "studio access to api services", 1, true) ~= nil then
		return true
	end
	if string.find(lower, "not published", 1, true) ~= nil then
		return true
	end
	if string.find(lower, "cannot access datastore", 1, true) ~= nil then
		return true
	end
	if string.find(lower, "403", 1, true) ~= nil then
		return true
	end
	return false
end

local function getOrCreateMockBucket(storeName: string): { [string]: any }
	local bucket = _mockStoreBuckets[storeName]
	if bucket == nil then
		bucket = {}
		_mockStoreBuckets[storeName] = bucket
	end
	return bucket
end

local function assertValidMetadataUserIds(userIds: { number }?): ()
	if userIds == nil then
		return
	end
	for _, uid in ipairs(userIds) do
		assert(
			typeof(uid) == "number" and uid > 0,
			string.format("DataStore userIds metadata must contain only positive UserIds (got %s)", tostring(uid))
		)
	end
end

local function createMockAdapter(storeName: string): DataStoreAdapter
	local adapter: DataStoreAdapter = {
		Name = storeName,
		IsMock = true,

		GetAsync = function(_self: DataStoreAdapter, key: string): any
			local bucket = getOrCreateMockBucket(storeName)
			return deepCopy(bucket[key])
		end,

		SetAsync = function(_self: DataStoreAdapter, key: string, value: any, userIds: { number }?): ()
			assertValidMetadataUserIds(userIds)
			local bucket = getOrCreateMockBucket(storeName)
			bucket[key] = deepCopy(value)
		end,

		UpdateAsync = function(
			_self: DataStoreAdapter,
			key: string,
			transform: (oldValue: any) -> (any, { number }?)
		): any
			local bucket = getOrCreateMockBucket(storeName)
			local currentCopy = deepCopy(bucket[key])
			local nextValue, userIds = transform(currentCopy)
			if nextValue == nil then
				-- Exact Roblox UpdateAsync behavior: returning nil cancels the write.
				return deepCopy(bucket[key])
			end
			assertValidMetadataUserIds(userIds)
			bucket[key] = deepCopy(nextValue)
			return deepCopy(bucket[key])
		end,

		RemoveAsync = function(_self: DataStoreAdapter, key: string): any
			local bucket = getOrCreateMockBucket(storeName)
			local previous = deepCopy(bucket[key])
			bucket[key] = nil
			return previous
		end,
	}
	return adapter
end

local function filterPositiveUserIds(userIds: { number }?): { number }?
	if userIds == nil then
		return nil
	end
	local filtered: { number } = {}
	for _, uid in ipairs(userIds) do
		if uid > 0 then
			table.insert(filtered, uid)
		end
	end
	return if #filtered > 0 then filtered else nil
end

local function toPositiveUserIds(userId: number): { number }?
	if userId > 0 then
		return { userId }
	end
	return nil
end

local function createLiveAdapter(storeName: string, dataStore: DataStore): DataStoreAdapter
	local function runWithStudioFallback(liveFn: () -> any, mockFn: (mockStore: DataStoreAdapter) -> any): any
		if _forceMockMode or _autoStudioFallbackTriggered then
			return mockFn(createMockAdapter(storeName))
		end
		local ok, result = pcall(liveFn)
		if ok then
			return result
		end
		local errText = tostring(result)
		if RunService:IsStudio() and isStudioApiUnavailableError(errText) then
			_autoStudioFallbackTriggered = true
			return mockFn(createMockAdapter(storeName))
		end
		error(errText, 0)
	end

	local adapter: DataStoreAdapter = {
		Name = storeName,
		IsMock = false,

		GetAsync = function(_self: DataStoreAdapter, key: string): any
			return runWithStudioFallback(function(): any
				return dataStore:GetAsync(key)
			end, function(mockStore: DataStoreAdapter): any
				return mockStore:GetAsync(key)
			end)
		end,

		SetAsync = function(_self: DataStoreAdapter, key: string, value: any, userIds: { number }?): ()
			local validUserIds = filterPositiveUserIds(userIds)
			runWithStudioFallback(function(): any
				if validUserIds ~= nil then
					dataStore:SetAsync(key, value, validUserIds)
				else
					dataStore:SetAsync(key, value)
				end
				return nil
			end, function(mockStore: DataStoreAdapter): any
				mockStore:SetAsync(key, value, validUserIds)
				return nil
			end)
		end,

		UpdateAsync = function(
			_self: DataStoreAdapter,
			key: string,
			transform: (oldValue: any) -> (any, { number }?)
		): any
			return runWithStudioFallback(function(): any
				return dataStore:UpdateAsync(key, function(oldValue: any): (any, { number }?)
					local newValue, rawUserIds = transform(oldValue)
					return newValue, filterPositiveUserIds(rawUserIds)
				end)
			end, function(mockStore: DataStoreAdapter): any
				return mockStore:UpdateAsync(key, function(oldValue: any): (any, { number }?)
					local newValue, rawUserIds = transform(oldValue)
					return newValue, filterPositiveUserIds(rawUserIds)
				end)
			end)
		end,

		RemoveAsync = function(_self: DataStoreAdapter, key: string): any
			return runWithStudioFallback(function(): any
				return dataStore:RemoveAsync(key)
			end, function(mockStore: DataStoreAdapter): any
				return mockStore:RemoveAsync(key)
			end)
		end,
	}
	return adapter
end

local function createDefaultProfile(): PlayerProfile
	return {
		Version = PROFILE_VERSION,
		AetherShards = 0,
		UnlockedIds = {
			[ContentIds.Weapons.Sword] = true,
			[ContentIds.Weapons.Staff] = true,
			[ContentIds.Weapons.Knife] = true,
			[ContentIds.Classes.AetherSpellcaster] = true,
			[ContentIds.Classes.RuneWhisperer] = true,
			[ContentIds.Races.Vessel] = true,
			[ContentIds.Acts.Act1_Forest] = true,
		},
		PendingPackUnlocks = {},
		SavedLoadout = {
			ClassId = ContentIds.Classes.AetherSpellcaster,
			RaceId = ContentIds.Races.Vessel,
			StarterWeaponId = ContentIds.Weapons.Sword,
		},
		Stats = {
			RunsStarted = 0,
			RunsCleared = 0,
			BossesDefeated = 0,
			TotalKills = 0,
			TotalShardsEarned = 0,
			DeepestActReached = 0,
		},
		SessionLock = nil,
	}
end

local function normalizeUnlockedIds(raw: any, defaults: { [string]: boolean }): { [string]: boolean }
	local out: { [string]: boolean } = {}
	if typeof(raw) == "table" then
		for k, v in pairs(raw :: { [any]: any }) do
			if typeof(k) == "string" and typeof(v) == "boolean" then
				out[k] = v
			end
		end
	else
		for k, v in pairs(defaults) do
			out[k] = v
		end
	end
	return out
end

local function normalizePendingPackUnlocks(raw: any): { [string]: { [string]: boolean } }
	local out: { [string]: { [string]: boolean } } = {}
	if typeof(raw) == "table" then
		for packId, bucket in pairs(raw :: { [any]: any }) do
			if typeof(packId) == "string" and typeof(bucket) == "table" then
				local normalizedBucket: { [string]: boolean } = {}
				for contentId, flag in pairs(bucket :: { [any]: any }) do
					if typeof(contentId) == "string" and typeof(flag) == "boolean" then
						normalizedBucket[contentId] = flag
					end
				end
				out[packId] = normalizedBucket
			end
		end
	end
	return out
end

local function normalizeSessionLock(raw: any): SessionLock?
	if typeof(raw) ~= "table" then
		return nil
	end
	local lock = raw :: { [string]: any }
	if
		typeof(lock.LockId) == "string"
		and typeof(lock.PlaceId) == "number"
		and typeof(lock.JobId) == "string"
		and typeof(lock.AcquiredAt) == "number"
		and typeof(lock.UpdatedAt) == "number"
	then
		return {
			LockId = lock.LockId,
			PlaceId = lock.PlaceId,
			JobId = lock.JobId,
			AcquiredAt = lock.AcquiredAt,
			UpdatedAt = lock.UpdatedAt,
		}
	end
	return nil
end

local function reconcileProfileSchema(raw: any): PlayerProfile
	local defaults = createDefaultProfile()
	if typeof(raw) ~= "table" then
		return defaults
	end

	local data = raw :: { [string]: any }
	local profile: PlayerProfile = {
		Version = if typeof(data.Version) == "number" then data.Version else PROFILE_VERSION,
		AetherShards = if typeof(data.AetherShards) == "number" then data.AetherShards else defaults.AetherShards,
		UnlockedIds = normalizeUnlockedIds(data.UnlockedIds, defaults.UnlockedIds),
		PendingPackUnlocks = normalizePendingPackUnlocks(data.PendingPackUnlocks),
		SavedLoadout = defaults.SavedLoadout,
		Stats = defaults.Stats,
		SessionLock = normalizeSessionLock(data.SessionLock),
	}

	if typeof(data.SavedLoadout) == "table" then
		local loadout = data.SavedLoadout :: { [string]: any }
		profile.SavedLoadout = {
			ClassId = if typeof(loadout.ClassId) == "string" and loadout.ClassId ~= ""
				then loadout.ClassId
				else defaults.SavedLoadout.ClassId,
			RaceId = if typeof(loadout.RaceId) == "string" and loadout.RaceId ~= ""
				then loadout.RaceId
				else defaults.SavedLoadout.RaceId,
			StarterWeaponId = if typeof(loadout.StarterWeaponId) == "string" and loadout.StarterWeaponId ~= ""
				then loadout.StarterWeaponId
				else defaults.SavedLoadout.StarterWeaponId,
		}
	end

	if typeof(data.Stats) == "table" then
		local stats = data.Stats :: { [string]: any }
		profile.Stats = {
			RunsStarted = if typeof(stats.RunsStarted) == "number" then stats.RunsStarted else 0,
			RunsCleared = if typeof(stats.RunsCleared) == "number" then stats.RunsCleared else 0,
			BossesDefeated = if typeof(stats.BossesDefeated) == "number" then stats.BossesDefeated else 0,
			TotalKills = if typeof(stats.TotalKills) == "number" then stats.TotalKills else 0,
			TotalShardsEarned = if typeof(stats.TotalShardsEarned) == "number" then stats.TotalShardsEarned else 0,
			DeepestActReached = if typeof(stats.DeepestActReached) == "number" then stats.DeepestActReached else 0,
		}
	end

	-- Ensure starter defaults remain unlocked across migrations.
	for id, unlocked in pairs(defaults.UnlockedIds) do
		if unlocked and profile.UnlockedIds[id] == nil then
			profile.UnlockedIds[id] = true
		end
	end

	profile.Version = PROFILE_VERSION
	return profile
end

local function generateLockId(serverLabel: string): string
	_lockSequence += 1
	local ok, guid = pcall(function()
		return HttpService:GenerateGUID(false)
	end)
	local suffix = if ok and typeof(guid) == "string" then guid else tostring(_lockSequence)
	return string.format("%s_%d_%s", serverLabel, _lockSequence, suffix)
end

local function makeUserKey(userId: number): string
	-- Automated RTBF pattern: fixed prefix + numeric UserId.
	return "User_" .. tostring(userId)
end

local function buildServiceInstance(serverLabel: string): DataServiceInstance
	local _profiles: { [number]: PlayerProfile } = {}
	local _lockIds: { [number]: string } = {}
	local _maxRetries = DEFAULT_MAX_RETRIES
	local _maxLockRetries = DEFAULT_MAX_LOCK_RETRIES
	local _baseBackoffSeconds = DEFAULT_BASE_BACKOFF_SECONDS
	local _lockTimeoutSeconds = DEFAULT_LOCK_TIMEOUT_SECONDS
	local _clockOverride: (() -> number)? = nil
	local _autoRefreshThread: thread? = nil
	local _autoRefreshIntervalSeconds = DEFAULT_LOCK_REFRESH_INTERVAL_SECONDS

	local function stopAutoRefreshLoop(): ()
		if _autoRefreshThread ~= nil then
			local threadToCancel = _autoRefreshThread
			_autoRefreshThread = nil
			pcall(task.cancel, threadToCancel)
		end
	end

	local function nowUnix(): number
		if _clockOverride ~= nil then
			return _clockOverride()
		end
		return os.time()
	end

	local function resolveStore(storeName: string): DataStoreAdapter
		if _forceMockMode or _autoStudioFallbackTriggered then
			return createMockAdapter(storeName)
		end

		local cached: DataStore? = _liveStoreCache[storeName]
		if cached ~= nil then
			return createLiveAdapter(storeName, cached)
		end

		local ok, storeOrErr = pcall(function()
			return DataStoreService:GetDataStore(storeName)
		end)

		if ok then
			_liveStoreCache[storeName] = storeOrErr
			return createLiveAdapter(storeName, storeOrErr)
		end

		if RunService:IsStudio() then
			_autoStudioFallbackTriggered = true
			return createMockAdapter(storeName)
		end

		error(string.format("Failed to open DataStore '%s': %s", storeName, tostring(storeOrErr)))
	end

	local function executeWithRetry(storeName: string, operation: (store: DataStoreAdapter) -> any): (boolean, any)
		local lastErr = "Unknown DataStore error"
		for attempt = 1, _maxRetries do
			local store = resolveStore(storeName)
			local ok, result = pcall(operation, store)
			if ok then
				return true, result
			end

			lastErr = tostring(result)
			if not store.IsMock and RunService:IsStudio() and isStudioApiUnavailableError(lastErr) then
				_autoStudioFallbackTriggered = true
				local mockStore = createMockAdapter(storeName)
				local mockOk, mockResult = pcall(operation, mockStore)
				if mockOk then
					return true, mockResult
				end
				lastErr = tostring(mockResult)
			end

			if attempt < _maxRetries and _baseBackoffSeconds > 0 then
				task.wait(_baseBackoffSeconds * (2 ^ (attempt - 1)))
			end
		end
		return false, lastErr
	end

	local instance: DataServiceInstance
	instance = {
		OpenStore = function(_self: DataServiceInstance, storeName: string): DataStoreAdapter
			return resolveStore(storeName)
		end,

		LoadProfile = function(_self: DataServiceInstance, playerRef: PlayerRef): (PlayerProfile?, string?)
			local userId = playerRef.UserId
			assert(typeof(userId) == "number", "LoadProfile requires a valid PlayerRef with numeric UserId")

			if _profiles[userId] ~= nil then
				return _profiles[userId], nil
			end

			local key = makeUserKey(userId)
			local lockId = generateLockId(serverLabel)
			local jobId = if game.JobId ~= "" then game.JobId else serverLabel
			local placeId = game.PlaceId
			local positiveUserIds = toPositiveUserIds(userId)

			-- Session-lock polling is separated from inner transient error retries so retries never multiply (4x4).
			for lockAttempt = 1, _maxLockRetries do
				local lockBlocked = false
				local acquiredProfile: PlayerProfile? = nil

				local ok, resultOrErr = executeWithRetry(PROFILE_STORE_NAME, function(store: DataStoreAdapter): any
					lockBlocked = false
					acquiredProfile = nil
					return store:UpdateAsync(key, function(oldValue: any): (any, { number }?)
						local now = nowUnix()
						if typeof(oldValue) == "table" then
							local existingLock = (oldValue :: { [string]: any }).SessionLock
							if typeof(existingLock) == "table" then
								local existingLockId = (existingLock :: { [string]: any }).LockId
								local updatedAt = (existingLock :: { [string]: any }).UpdatedAt
								local isDifferentOwner = typeof(existingLockId) == "string" and existingLockId ~= lockId
								local isFresh = typeof(updatedAt) == "number" and (now - updatedAt) < _lockTimeoutSeconds
								if isDifferentOwner and isFresh then
									lockBlocked = true
									return nil, nil
								end
							end
						end

						local profile = reconcileProfileSchema(oldValue)
						profile.SessionLock = {
							LockId = lockId,
							PlaceId = placeId,
							JobId = jobId,
							AcquiredAt = now,
							UpdatedAt = now,
						}
						acquiredProfile = profile
						return profile, positiveUserIds
					end)
				end)

				if not ok then
					return nil, tostring(resultOrErr)
				end

				if not lockBlocked and acquiredProfile ~= nil then
					local finalProfile = deepCopy(acquiredProfile) :: PlayerProfile
					_profiles[userId] = finalProfile
					_lockIds[userId] = lockId
					return finalProfile, nil
				end

				if lockAttempt < _maxLockRetries and _baseBackoffSeconds > 0 then
					task.wait(_baseBackoffSeconds * (2 ^ (lockAttempt - 1)))
				end
			end

			return nil, "SessionLocked"
		end,

		GetProfile = function(_self: DataServiceInstance, playerRef: PlayerRef): PlayerProfile?
			return _profiles[playerRef.UserId]
		end,

		MutateProfile = function(
			_self: DataServiceInstance,
			playerRef: PlayerRef,
			mutator: (profile: PlayerProfile) -> ()
		): boolean
			local profile = _profiles[playerRef.UserId]
			if profile == nil then
				return false
			end
			mutator(profile)
			return true
		end,

		SaveProfile = function(_self: DataServiceInstance, playerRef: PlayerRef): (boolean, string?)
			local userId = playerRef.UserId
			local profile = _profiles[userId]
			local expectedLockId = _lockIds[userId]
			if profile == nil or expectedLockId == nil then
				return false, "ProfileNotLoaded"
			end

			local key = makeUserKey(userId)
			local snapshot = deepCopy(profile) :: PlayerProfile
			local positiveUserIds = toPositiveUserIds(userId)
			local lockMismatch = false

			local ok, err = executeWithRetry(PROFILE_STORE_NAME, function(store: DataStoreAdapter): any
				lockMismatch = false
				return store:UpdateAsync(key, function(oldValue: any): (any, { number }?)
					if typeof(oldValue) == "table" then
						local existingLock = (oldValue :: { [string]: any }).SessionLock
						if typeof(existingLock) == "table" and (existingLock :: { [string]: any }).LockId ~= expectedLockId then
							lockMismatch = true
							return nil, nil
						end
					end

					local now = nowUnix()
					local currentLock = snapshot.SessionLock
					snapshot.SessionLock = {
						LockId = expectedLockId,
						PlaceId = game.PlaceId,
						JobId = if game.JobId ~= "" then game.JobId else serverLabel,
						AcquiredAt = if currentLock ~= nil then currentLock.AcquiredAt else now,
						UpdatedAt = now,
					}
					return snapshot, positiveUserIds
				end)
			end)

			if not ok then
				return false, tostring(err)
			end
			if lockMismatch then
				return false, "SessionLockLost"
			end

			profile.SessionLock = snapshot.SessionLock
			return true, nil
		end,

		SaveAndRelease = function(_self: DataServiceInstance, playerRef: PlayerRef): (boolean, string?)
			local userId = playerRef.UserId
			local profile = _profiles[userId]
			local expectedLockId = _lockIds[userId]
			if profile == nil or expectedLockId == nil then
				return false, "ProfileNotLoaded"
			end

			local key = makeUserKey(userId)
			local snapshot = deepCopy(profile) :: PlayerProfile
			snapshot.SessionLock = nil
			local positiveUserIds = toPositiveUserIds(userId)
			local lockMismatch = false

			local ok, err = executeWithRetry(PROFILE_STORE_NAME, function(store: DataStoreAdapter): any
				lockMismatch = false
				return store:UpdateAsync(key, function(oldValue: any): (any, { number }?)
					if typeof(oldValue) == "table" then
						local existingLock = (oldValue :: { [string]: any }).SessionLock
						if typeof(existingLock) == "table" and (existingLock :: { [string]: any }).LockId ~= expectedLockId then
							lockMismatch = true
							return nil, nil
						end
					end
					return snapshot, positiveUserIds
				end)
			end)

			if not ok then
				return false, tostring(err)
			end
			if lockMismatch then
				return false, "SessionLockLost"
			end

			_profiles[userId] = nil
			_lockIds[userId] = nil
			return true, nil
		end,

		RefreshSessionLocks = function(self: DataServiceInstance): number
			local refreshed = 0
			for _, userId in ipairs(self:GetActiveUserIds()) do
				if _profiles[userId] ~= nil then
					local savedOk = self:SaveProfile({ UserId = userId })
					if savedOk then
						refreshed += 1
					end
				end
			end
			return refreshed
		end,

		StartAutoRefresh = function(self: DataServiceInstance, intervalSeconds: number?): ()
			stopAutoRefreshLoop()
			if intervalSeconds ~= nil then
				assert(intervalSeconds > 0, "AutoRefresh intervalSeconds must be > 0")
				_autoRefreshIntervalSeconds = intervalSeconds
			end
			_autoRefreshThread = task.spawn(function()
				while true do
					task.wait(_autoRefreshIntervalSeconds)
					if not _forceMockMode then
						self:RefreshSessionLocks()
					end
				end
			end)
		end,

		StopAutoRefresh = function(_self: DataServiceInstance): ()
			stopAutoRefreshLoop()
		end,

		HasLoadedProfile = function(_self: DataServiceInstance, playerRef: PlayerRef): boolean
			return _profiles[playerRef.UserId] ~= nil
		end,

		GetActiveUserIds = function(_self: DataServiceInstance): { number }
			local ids: { number } = {}
			for userId in pairs(_profiles) do
				table.insert(ids, userId)
			end
			table.sort(ids)
			return ids
		end,

		SetMockMode = function(_self: DataServiceInstance, enabled: boolean): ()
			_forceMockMode = enabled
			if enabled then
				stopAutoRefreshLoop()
			end
		end,

		IsUsingMockStore = function(_self: DataServiceInstance): boolean
			return _forceMockMode or _autoStudioFallbackTriggered
		end,

		SetRetryConfig = function(_self: DataServiceInstance, maxRetries: number, baseBackoffSeconds: number): ()
			assert(maxRetries >= 1, "maxRetries must be >= 1")
			assert(baseBackoffSeconds >= 0, "baseBackoffSeconds must be >= 0")
			_maxRetries = maxRetries
			_maxLockRetries = maxRetries
			_baseBackoffSeconds = baseBackoffSeconds
		end,

		SetSessionLockTimeout = function(_self: DataServiceInstance, timeoutSeconds: number): ()
			assert(timeoutSeconds > 0, "timeoutSeconds must be > 0")
			_lockTimeoutSeconds = timeoutSeconds
		end,

		SetClockOverride = function(_self: DataServiceInstance, clockFn: (() -> number)?): ()
			_clockOverride = clockFn
		end,

		ResetForTests = function(_self: DataServiceInstance, clearMockData: boolean?): ()
			stopAutoRefreshLoop()
			table.clear(_profiles)
			table.clear(_lockIds)
			_maxRetries = DEFAULT_MAX_RETRIES
			_maxLockRetries = DEFAULT_MAX_LOCK_RETRIES
			_baseBackoffSeconds = DEFAULT_BASE_BACKOFF_SECONDS
			_lockTimeoutSeconds = DEFAULT_LOCK_TIMEOUT_SECONDS
			_autoRefreshIntervalSeconds = DEFAULT_LOCK_REFRESH_INTERVAL_SECONDS
			_clockOverride = nil
			if clearMockData ~= false then
				table.clear(_mockStoreBuckets)
			end
		end,

		CreateIsolatedSession = function(label: string): DataServiceInstance
			return buildServiceInstance(label)
		end,
	}

	return instance
end

local DataService = buildServiceInstance(if game.JobId ~= "" then game.JobId else "PrimaryServer")

if RunService:IsServer() and not _bindToCloseRegistered then
	_bindToCloseRegistered = true
	if not RunService:IsStudio() then
		DataService:StartAutoRefresh(DEFAULT_LOCK_REFRESH_INTERVAL_SECONDS)
	end
	pcall(function()
		game:BindToClose(function()
			DataService:StopAutoRefresh()
			local activeUserIds = DataService:GetActiveUserIds()
			local remaining = #activeUserIds
			if remaining == 0 then
				return
			end

			for _, userId in ipairs(activeUserIds) do
				task.spawn(function()
					local playerRef: PlayerRef = { UserId = userId }
					pcall(function()
						DataService:SaveAndRelease(playerRef)
					end)
					remaining -= 1
				end)
			end

			local deadline = os.clock() + BIND_TO_CLOSE_TIMEOUT_SECONDS
			while remaining > 0 and os.clock() < deadline do
				task.wait(0.05)
			end
		end)
	end)
end

return DataService
