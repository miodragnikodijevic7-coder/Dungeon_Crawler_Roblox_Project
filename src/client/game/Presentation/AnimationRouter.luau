--!strict

-- Client Animation Router:
--   1. Preloads non-empty AnimationIds via ContentProvider:PreloadAsync (skips empty "" placeholders cleanly).
--   2. Plays combat AnimKey tracks through Humanoid.Animator scaled to server Windup + Active + Recovery.
--   3. Swaps default Animate script AnimationId strings in place on weapon equip (ZERO reparenting).

local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local AnimationRegistry = require(script.Parent.AnimationRegistry)

type CachedAnimatorState = {
	Animator: Animator,
	Tracks: { [string]: AnimationTrack },
	ActiveCombatTrack: AnimationTrack?,
	ActiveChargeTrack: AnimationTrack?,
}

type ProceduralWobble = {
	EntityId: string,
	Model: Model,
	PrimaryPart: BasePart?,
	Motor: Motor6D?,
	StartTime: number,
	Duration: number,
	AmplitudeRad: number,
	FrequencyHz: number,
	IsThrash: boolean,
	LastTilt: CFrame,
}

local _running = false
local _presentationConn: RBXScriptConnection? = nil
local _stateSyncConn: RBXScriptConnection? = nil
local _charAddedConn: RBXScriptConnection? = nil
local _renderConn: RBXScriptConnection? = nil

local _animatorCache: { [Animator]: CachedAnimatorState } = {}
local _activeChargeTracksByEntityId: { [string]: AnimationTrack } = {}
local _activeWobblesByEntityId: { [string]: ProceduralWobble } = {}
local _defaultAnimateIds: { [Animation]: string } = {}
local _localEntityId: string? = nil
local _localWeaponId: string? = nil
local _hitstopToken = 0
local _hitstopPausedSpeeds: { [AnimationTrack]: number } = {}

local function preloadRegisteredAnimations(): ()
	local ids = AnimationRegistry:CollectNonEmptyIds()
	if #ids == 0 then
		return
	end

	local preloadInstances: { Instance } = {}
	for _, animId in ipairs(ids) do
		local anim = Instance.new("Animation")
		anim.AnimationId = animId
		table.insert(preloadInstances, anim)
	end

	task.spawn(function()
		pcall(function()
			ContentProvider:PreloadAsync(preloadInstances)
		end)
		for _, inst in ipairs(preloadInstances) do
			inst:Destroy()
		end
	end)
end

local function findEntityModelById(entityId: string): Model?
	for _, player in ipairs(Players:GetPlayers()) do
		local char = player.Character
		if char ~= nil and char:GetAttribute("EntityId") == entityId then
			return char
		end
	end

	local encounter = Workspace:FindFirstChild("ActiveEncounter")
	if encounter ~= nil then
		for _, child in ipairs(encounter:GetChildren()) do
			if child:IsA("Model") and child:GetAttribute("EntityId") == entityId then
				return child
			end
		end
	end

	return nil
end

local function getOrCreateAnimator(model: Model): Animator?
	local humanoid = model:FindFirstChildOfClass("Humanoid")
	if humanoid ~= nil then
		local animator = humanoid:FindFirstChildOfClass("Animator")
		if animator == nil then
			local created = Instance.new("Animator")
			created.Parent = humanoid
			animator = created
		end
		return animator
	end

	local animController = model:FindFirstChildOfClass("AnimationController")
	if animController ~= nil then
		local animator = animController:FindFirstChildOfClass("Animator")
		if animator == nil then
			local created = Instance.new("Animator")
			created.Parent = animController
			animator = created
		end
		return animator
	end

	return nil
end

local function findProceduralMotor(model: Model): Motor6D?
	for _, jointName in ipairs({ "Waist", "Root", "RootJoint" }) do
		local found = model:FindFirstChild(jointName, true)
		if found ~= nil and found:IsA("Motor6D") then
			return found
		end
	end
	return nil
end

local function restoreHitstopTracks(): ()
	for track, prevSpeed in pairs(_hitstopPausedSpeeds) do
		if track.IsPlaying then
			track:AdjustSpeed(prevSpeed)
		end
	end
	table.clear(_hitstopPausedSpeeds)
end

-- Local-only brief animation hitstop (never freezes server physics or co-op teammates).
local function triggerLocalHitstop(durationSeconds: number): ()
	local safeDuration = math.clamp(durationSeconds, 0.015, 0.12)
	local localPlayer = Players.LocalPlayer
	local character = if localPlayer ~= nil then localPlayer.Character else nil
	if character == nil then
		return
	end
	local animator = getOrCreateAnimator(character)
	if animator == nil then
		return
	end

	local playingTracks = animator:GetPlayingAnimationTracks()
	for _, track in ipairs(playingTracks) do
		if _hitstopPausedSpeeds[track] == nil then
			_hitstopPausedSpeeds[track] = track.Speed
		end
		track:AdjustSpeed(0)
	end

	_hitstopToken += 1
	local capturedToken = _hitstopToken
	task.delay(safeDuration, function()
		if _hitstopToken ~= capturedToken then
			return
		end
		restoreHitstopTracks()
	end)
end

local function clearWobbleForEntity(entityId: string): ()
	local wobble = _activeWobblesByEntityId[entityId]
	if wobble == nil then
		return
	end
	_activeWobblesByEntityId[entityId] = nil

	if wobble.Motor == nil and wobble.PrimaryPart ~= nil and wobble.PrimaryPart.Parent ~= nil and wobble.LastTilt ~= CFrame.identity then
		wobble.PrimaryPart.CFrame = wobble.PrimaryPart.CFrame * wobble.LastTilt:Inverse()
		wobble.LastTilt = CFrame.identity
	end
end

local function startProceduralWobble(
	entityId: string,
	model: Model,
	animKey: string,
	duration: number?
): ()
	clearWobbleForEntity(entityId)

	local lowerKey = string.lower(animKey)
	local isThrash = string.find(lowerKey, "thrash", 1, true) ~= nil
		or string.find(lowerKey, "suspend", 1, true) ~= nil
		or string.find(lowerKey, "lift", 1, true) ~= nil
		or string.find(lowerKey, "flail", 1, true) ~= nil
		or string.find(lowerKey, "stun", 1, true) ~= nil

	local isStagger = string.find(lowerKey, "stagger", 1, true) ~= nil
		or string.find(lowerKey, "hit", 1, true) ~= nil
		or string.find(lowerKey, "recoil", 1, true) ~= nil

	local motor = if model:FindFirstChildOfClass("Humanoid") ~= nil then findProceduralMotor(model) else nil
	local primary = model.PrimaryPart or model:FindFirstChild("HumanoidRootPart")
	local primaryPart = if primary ~= nil and primary:IsA("BasePart") then primary else nil
	if motor == nil and (primaryPart == nil or not primaryPart.Anchored) then
		return
	end

	local resolvedDuration = math.clamp(duration or (if isThrash then 0.65 else 0.32), 0.12, 3.0)
	local amplitudeRad = if isThrash then math.rad(16) elseif isStagger then math.rad(13) else math.rad(9)
	local frequencyHz = if isThrash then 9.5 elseif isStagger then 7.5 else 6.0

	_activeWobblesByEntityId[entityId] = {
		EntityId = entityId,
		Model = model,
		PrimaryPart = primaryPart,
		Motor = motor,
		StartTime = os.clock(),
		Duration = resolvedDuration,
		AmplitudeRad = amplitudeRad,
		FrequencyHz = frequencyHz,
		IsThrash = isThrash,
		LastTilt = CFrame.identity,
	}
end

local function stepProceduralWobbles(_dt: number): ()
	if next(_activeWobblesByEntityId) == nil then
		return
	end

	local now = os.clock()
	for entityId, wobble in pairs(table.clone(_activeWobblesByEntityId)) do
		local elapsed = now - wobble.StartTime
		if wobble.Model.Parent == nil or elapsed >= wobble.Duration then
			clearWobbleForEntity(entityId)
			continue
		end

		local progress = math.clamp(elapsed / wobble.Duration, 0, 1)
		local envelope = if wobble.IsThrash
			then math.sin(progress * math.pi)
			else ((1 - progress) * (1 - progress))
		local phase = elapsed * wobble.FrequencyHz * math.pi * 2
		local roll = math.sin(phase) * wobble.AmplitudeRad * envelope
		local pitch = math.cos(phase * 0.7) * (wobble.AmplitudeRad * 0.55) * envelope
		local yaw = if wobble.IsThrash then math.sin(phase * 0.5) * (wobble.AmplitudeRad * 0.45) * envelope else 0
		local tilt = CFrame.Angles(pitch, yaw, roll)

		if wobble.Motor ~= nil and wobble.Motor.Parent ~= nil then
			wobble.Motor.Transform = wobble.Motor.Transform * tilt
		elseif wobble.PrimaryPart ~= nil and wobble.PrimaryPart.Parent ~= nil and wobble.PrimaryPart.Anchored then
			wobble.PrimaryPart.CFrame = wobble.PrimaryPart.CFrame * wobble.LastTilt:Inverse() * tilt
			wobble.LastTilt = tilt
		else
			clearWobbleForEntity(entityId)
		end
	end
end

local function getAnimatorState(animator: Animator): CachedAnimatorState
	local existing = _animatorCache[animator]
	if existing ~= nil then
		return existing
	end
	local state: CachedAnimatorState = {
		Animator = animator,
		Tracks = {},
		ActiveCombatTrack = nil,
		ActiveChargeTrack = nil,
	}
	_animatorCache[animator] = state

	animator.AncestryChanged:Connect(function(_child: Instance, parent: Instance?)
		if parent == nil then
			_animatorCache[animator] = nil
		end
	end)

	return state
end

-- Swaps Animate script's StringValue -> Animation.AnimationId strings in place (zero reparenting).
local function applyLocomotionForCharacter(character: Model, weaponId: string?): ()
	local animate = character:FindFirstChild("Animate")
	if animate == nil then
		return
	end

	local loco = AnimationRegistry:GetLocomotionSet(weaponId)
	local slotMapping: { { Slot: string, TargetId: string } } = {
		{ Slot = "idle", TargetId = loco.Idle },
		{ Slot = "walk", TargetId = loco.Walk },
		{ Slot = "run", TargetId = loco.Walk },
		{ Slot = "jump", TargetId = loco.Jump },
		{ Slot = "fall", TargetId = loco.Fall },
	}

	for _, mapping in ipairs(slotMapping) do
		local container = animate:FindFirstChild(mapping.Slot)
		if container ~= nil then
			for _, child in ipairs(container:GetChildren()) do
				if child:IsA("Animation") then
					if _defaultAnimateIds[child] == nil then
						_defaultAnimateIds[child] = child.AnimationId
					end
					local desired = if mapping.TargetId ~= "" then mapping.TargetId else _defaultAnimateIds[child]
					if child.AnimationId ~= desired then
						child.AnimationId = desired
					end
				end
			end
		end
	end
end

local function stopActiveChargeTrack(entityId: string): ()
	local track = _activeChargeTracksByEntityId[entityId]
	if track == nil then
		return
	end
	_activeChargeTracksByEntityId[entityId] = nil
	if track.IsPlaying then
		track:Stop(0.06)
	end
	for _, cached in pairs(_animatorCache) do
		if cached.ActiveChargeTrack == track then
			cached.ActiveChargeTrack = nil
		end
	end
end

local function playCombatAnim(
	entityId: string,
	animKey: string,
	totalSeconds: number?,
	attackSpeed: number?,
	allowFallbackWobble: boolean?,
	loopedOverride: boolean?,
	isChargeLoop: boolean?
): ()
	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end

	local entry = AnimationRegistry:GetCombatTrack(animKey)
	if entry == nil or entry.AnimationId == "" then
		if allowFallbackWobble == true then
			startProceduralWobble(entityId, model, animKey, totalSeconds)
		end
		return
	end

	local animator = getOrCreateAnimator(model)
	if animator == nil then
		if allowFallbackWobble == true then
			startProceduralWobble(entityId, model, animKey, totalSeconds)
		end
		return
	end

	local state = getAnimatorState(animator)
	local track = state.Tracks[animKey]
	if track == nil then
		local animObj = Instance.new("Animation")
		animObj.Name = animKey
		animObj.AnimationId = entry.AnimationId

		local ok, loaded = pcall(function()
			return animator:LoadAnimation(animObj)
		end)
		animObj:Destroy()

		if not ok or loaded == nil then
			if allowFallbackWobble == true then
				startProceduralWobble(entityId, model, animKey, totalSeconds)
			end
			return
		end
		loaded.Priority = entry.Priority
		if loopedOverride ~= nil then
			loaded.Looped = loopedOverride
		elseif entry.Looped ~= nil then
			loaded.Looped = entry.Looped
		end
		state.Tracks[animKey] = loaded
		track = loaded
	elseif loopedOverride ~= nil then
		track.Looped = loopedOverride
	end

	if state.ActiveCombatTrack ~= nil and state.ActiveCombatTrack ~= track and state.ActiveCombatTrack.IsPlaying then
		state.ActiveCombatTrack:Stop(0.05)
	end

	local speed = if attackSpeed ~= nil and attackSpeed > 0 then math.clamp(attackSpeed, 0.25, 4.0) else 1.0
	if not isChargeLoop and totalSeconds ~= nil and totalSeconds > 0.02 and track.Length > 0.02 then
		speed = math.clamp(track.Length / totalSeconds, 0.25, 4.0)
	end

	track:Play(entry.FadeTime, 1.0, speed)
	state.ActiveCombatTrack = track
	if isChargeLoop then
		state.ActiveChargeTrack = track
		_activeChargeTracksByEntityId[entityId] = track
	elseif state.ActiveChargeTrack == track then
		state.ActiveChargeTrack = nil
		_activeChargeTracksByEntityId[entityId] = nil
	end
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if typeof(eventType) ~= "string" or typeof(rawPayload) ~= "table" then
		return
	end
	local payload = rawPayload :: { [string]: unknown }

	if eventType == "WeaponEquipped" then
		local entityId = payload["EntityId"]
		local weaponId = payload["WeaponId"]
		if typeof(entityId) == "string" then
			stopActiveChargeTrack(entityId)
			local weaponStr = if typeof(weaponId) == "string" then weaponId else nil
			if entityId == _localEntityId then
				_localWeaponId = weaponStr
			end
			local model = findEntityModelById(entityId)
			if model ~= nil then
				applyLocomotionForCharacter(model, weaponStr)
			end
		end
	elseif eventType == "M2ChargeCancel" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			stopActiveChargeTrack(entityId)
		end
		return
	elseif
		eventType == "WeaponM2"
		or eventType == "DashStart"
		or eventType == "ParryStart"
		or eventType == "PoiseBreak"
		or eventType == "EntityKilled"
	then
		local entityId = payload["EntityId"] or payload["VictimId"]
		if typeof(entityId) == "string" then
			stopActiveChargeTrack(entityId)
		end
	elseif eventType == "ArenaLoaded" then
		_hitstopToken += 1
		restoreHitstopTracks()
		for entityId in pairs(table.clone(_activeChargeTracksByEntityId)) do
			stopActiveChargeTrack(entityId)
		end
		for entityId in pairs(table.clone(_activeWobblesByEntityId)) do
			clearWobbleForEntity(entityId)
		end
	end

	local animKey = payload["AnimKey"]
	if typeof(animKey) ~= "string" or animKey == "" then
		return
	end

	local entityId: unknown
	if eventType == "PlayAnim" then
		entityId = payload["TargetId"] or payload["EntityId"] or payload["VictimId"]
	else
		entityId = payload["EntityId"] or payload["TargetId"] or payload["DefenderId"] or payload["VictimId"]
	end
	if typeof(entityId) ~= "string" or entityId == "" then
		return
	end

	local windup = if typeof(payload["WindupSeconds"]) == "number" then payload["WindupSeconds"] :: number else nil
	local active = if typeof(payload["ActiveSeconds"]) == "number" then payload["ActiveSeconds"] :: number else nil
	local recovery = if typeof(payload["RecoverySeconds"]) == "number" then payload["RecoverySeconds"] :: number else nil
	local explicitDuration = if typeof(payload["Duration"]) == "number" then payload["Duration"] :: number else nil
	local totalSeconds = if typeof(payload["TotalSeconds"]) == "number"
		then payload["TotalSeconds"] :: number
		elseif explicitDuration ~= nil then explicitDuration
		elseif windup ~= nil and active ~= nil and recovery ~= nil then (windup + active + recovery)
		else nil
	local attackSpeed = if typeof(payload["AttackSpeed"]) == "number" then payload["AttackSpeed"] :: number else nil
	local isChargeLoop = eventType == "M2ChargeStart"
	local loopedOverride = if isChargeLoop
		then true
		elseif typeof(payload["Looped"]) == "boolean" then payload["Looped"] :: boolean
		else nil
	local allowFallback = eventType == "PlayAnim" and payload["FallbackWobble"] ~= false

	if isChargeLoop then
		stopActiveChargeTrack(entityId)
	end
	playCombatAnim(entityId, animKey, totalSeconds, attackSpeed, allowFallback, loopedOverride, isChargeLoop)
end

local function handleStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local sync = rawSync :: { [string]: unknown }
	local hud = sync["Hud"]
	if typeof(hud) ~= "table" then
		return
	end
	local hudTbl = hud :: { [string]: unknown }
	local entityId = hudTbl["EntityId"]
	local weaponId = hudTbl["WeaponId"]

	if typeof(entityId) == "string" and entityId ~= "" then
		_localEntityId = entityId
	end

	local weaponStr = if typeof(weaponId) == "string" then weaponId else nil
	if weaponStr ~= _localWeaponId then
		_localWeaponId = weaponStr
		local localPlayer = Players.LocalPlayer
		if localPlayer ~= nil and localPlayer.Character ~= nil then
			applyLocomotionForCharacter(localPlayer.Character, weaponStr)
		end
	end
end

local AnimationRouter = {}

function AnimationRouter:TriggerHitstop(durationSeconds: number): ()
	if not _running then
		return
	end
	triggerLocalHitstop(durationSeconds)
end

function AnimationRouter:Start(): ()
	if _running then
		return
	end
	_running = true

	preloadRegisteredAnimations()

	local gameRemotes = Remotes.GetGameRemotes()
	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
	_stateSyncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleStateSync)
	_renderConn = RunService.RenderStepped:Connect(stepProceduralWobbles)

	local localPlayer = Players.LocalPlayer
	if localPlayer ~= nil then
		_charAddedConn = localPlayer.CharacterAdded:Connect(function(character: Model)
			task.defer(function()
				applyLocomotionForCharacter(character, _localWeaponId)
			end)
		end)
		if localPlayer.Character ~= nil then
			applyLocomotionForCharacter(localPlayer.Character, _localWeaponId)
		end
	end
end

function AnimationRouter:Stop(): ()
	if not _running then
		return
	end
	_running = false

	if _presentationConn ~= nil then
		_presentationConn:Disconnect()
		_presentationConn = nil
	end
	if _stateSyncConn ~= nil then
		_stateSyncConn:Disconnect()
		_stateSyncConn = nil
	end
	if _charAddedConn ~= nil then
		_charAddedConn:Disconnect()
		_charAddedConn = nil
	end
	if _renderConn ~= nil then
		_renderConn:Disconnect()
		_renderConn = nil
	end
	_hitstopToken += 1
	restoreHitstopTracks()
	for entityId in pairs(table.clone(_activeChargeTracksByEntityId)) do
		stopActiveChargeTrack(entityId)
	end
	for entityId in pairs(table.clone(_activeWobblesByEntityId)) do
		clearWobbleForEntity(entityId)
	end
	table.clear(_activeChargeTracksByEntityId)
	table.clear(_animatorCache)
	table.clear(_defaultAnimateIds)
end

return AnimationRouter
