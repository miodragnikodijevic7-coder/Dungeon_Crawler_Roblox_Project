--!strict

-- Client Animation Router:
--   1. Preloads non-empty AnimationIds via ContentProvider:PreloadAsync (skips empty "" placeholders cleanly).
--   2. Plays combat AnimKey tracks through Humanoid.Animator scaled to server Windup + Active + Recovery.
--   3. Swaps default Animate script AnimationId strings in place on weapon equip (ZERO reparenting).

local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local AnimationRegistry = require(script.Parent.AnimationRegistry)

type CachedAnimatorState = {
	Animator: Animator,
	Tracks: { [string]: AnimationTrack },
	ActiveCombatTrack: AnimationTrack?,
}

local _running = false
local _presentationConn: RBXScriptConnection? = nil
local _stateSyncConn: RBXScriptConnection? = nil
local _charAddedConn: RBXScriptConnection? = nil

local _animatorCache: { [Animator]: CachedAnimatorState } = {}
local _defaultAnimateIds: { [Animation]: string } = {}
local _localEntityId: string? = nil
local _localWeaponId: string? = nil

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
	if humanoid == nil then
		return nil
	end
	local animator = humanoid:FindFirstChildOfClass("Animator")
	if animator == nil then
		local created = Instance.new("Animator")
		created.Parent = humanoid
		animator = created
	end
	return animator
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

local function playCombatAnim(
	entityId: string,
	animKey: string,
	totalSeconds: number?,
	attackSpeed: number?
): ()
	local entry = AnimationRegistry:GetCombatTrack(animKey)
	if entry == nil or entry.AnimationId == "" then
		-- Safe silent skip when AnimationId placeholder is "".
		return
	end

	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end

	local animator = getOrCreateAnimator(model)
	if animator == nil then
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
			return
		end
		loaded.Priority = entry.Priority
		if entry.Looped ~= nil then
			loaded.Looped = entry.Looped
		end
		state.Tracks[animKey] = loaded
		track = loaded
	end

	if state.ActiveCombatTrack ~= nil and state.ActiveCombatTrack ~= track and state.ActiveCombatTrack.IsPlaying then
		state.ActiveCombatTrack:Stop(0.05)
	end

	local speed = if attackSpeed ~= nil and attackSpeed > 0 then math.clamp(attackSpeed, 0.25, 4.0) else 1.0
	if totalSeconds ~= nil and totalSeconds > 0.02 and track.Length > 0.02 then
		speed = math.clamp(track.Length / totalSeconds, 0.25, 4.0)
	end

	track:Play(entry.FadeTime, 1.0, speed)
	state.ActiveCombatTrack = track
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
			local weaponStr = if typeof(weaponId) == "string" then weaponId else nil
			if entityId == _localEntityId then
				_localWeaponId = weaponStr
			end
			local model = findEntityModelById(entityId)
			if model ~= nil then
				applyLocomotionForCharacter(model, weaponStr)
			end
		end
	end

	local animKey = payload["AnimKey"]
	if typeof(animKey) ~= "string" or animKey == "" then
		return
	end

	local entityId = payload["EntityId"] or payload["TargetId"] or payload["DefenderId"] or payload["VictimId"]
	if typeof(entityId) ~= "string" or entityId == "" then
		return
	end

	local windup = if typeof(payload["WindupSeconds"]) == "number" then payload["WindupSeconds"] :: number else nil
	local active = if typeof(payload["ActiveSeconds"]) == "number" then payload["ActiveSeconds"] :: number else nil
	local recovery = if typeof(payload["RecoverySeconds"]) == "number" then payload["RecoverySeconds"] :: number else nil
	local totalSeconds = if typeof(payload["TotalSeconds"]) == "number"
		then payload["TotalSeconds"] :: number
		elseif windup ~= nil and active ~= nil and recovery ~= nil then (windup + active + recovery)
		else nil
	local attackSpeed = if typeof(payload["AttackSpeed"]) == "number" then payload["AttackSpeed"] :: number else nil

	playCombatAnim(entityId, animKey, totalSeconds, attackSpeed)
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

function AnimationRouter:Start(): ()
	if _running then
		return
	end
	_running = true

	preloadRegisteredAnimations()

	local gameRemotes = Remotes.GetGameRemotes()
	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
	_stateSyncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleStateSync)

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
	table.clear(_animatorCache)
	table.clear(_defaultAnimateIds)
end

return AnimationRouter
