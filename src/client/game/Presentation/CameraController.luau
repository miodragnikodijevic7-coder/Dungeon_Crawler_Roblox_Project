--!strict

-- Client 2.5D Angled Side-Follow Camera Controller:
--   - Drives Workspace.CurrentCamera (CameraType.Scriptable) from +Z looking toward -Z so A/D moves cleanly along X
--     and W/S moves smoothly in Z depth.
--   - Reads biome CameraDefaults from BiomePresentationRegistry and clamps focus X/Z inside Workspace/ActiveArena's
--     Markers/CameraBounds attributes (MinX, MaxX, MinZ, MaxZ).
--   - Applies subtle damped screen-shake impulses on WeaponCritical, PoiseBreak, and heavy DamageApplied.
--   - Exposes Studio debug orbit toggle (F7 in init.client.luau) to switch cleanly to default Roblox orbit camera.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local BiomePresentationRegistry = require(ReplicatedStorage.Shared.Assets.BiomePresentationRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

type ArenaCameraBounds = {
	MinX: number,
	MaxX: number,
	MinZ: number,
	MaxZ: number,
}

local RENDER_STEP_NAME = "GameCamera25D"
local FOCUS_SMOOTH_RATE = 7.5
local LOOKAHEAD_SMOOTH_RATE = 3.2
local PARAMS_SMOOTH_RATE = 4.0
local TELEPORT_SNAP_DISTANCE = 20.0
local SHAKE_DECAY_RATE = 2.6
local MAX_SHAKE_POS_OFFSET = 0.72
local MAX_SHAKE_ROLL_RAD = math.rad(1.35)
local DEFAULT_ORBIT_FOV = 70

local _running = false
local _debugOrbitEnabled = false
local _needsSnap = true

local _stateActId: string? = nil
local _stateActIndex: number? = nil
local _lastRoomGeneration: number = -1
local _lastKnownRootPos: Vector3? = nil

local _currentFocus = Vector3.new(0, 3, 0)
local _currentLookAheadX = 4.5
local _facingSign = 1
local _currentOffsetZ = 34
local _currentHeightY = 15.5
local _currentPitchOffsetY = 2.0
local _currentFov = 54

local _shakeTrauma = 0
local _shakeClock = 0

local _syncConn: RBXScriptConnection? = nil
local _presentationConn: RBXScriptConnection? = nil
local _workspaceAddedConn: RBXScriptConnection? = nil
local _arenaAttrConns: { RBXScriptConnection } = {}
local _observedArena: Instance? = nil

local function disconnectArenaAttrConns(): ()
	for _, conn in ipairs(_arenaAttrConns) do
		conn:Disconnect()
	end
	table.clear(_arenaAttrConns)
	_observedArena = nil
end

local function addShakeImpulse(amount: number): ()
	if amount <= 0 or _debugOrbitEnabled then
		return
	end
	_shakeTrauma = math.clamp(_shakeTrauma + amount, 0, 1.0)
end

local function getActiveArena(): Instance?
	return Workspace:FindFirstChild("ActiveArena")
end

local function readArenaCameraBounds(arena: Instance?): ArenaCameraBounds?
	if arena == nil then
		return nil
	end

	local boundsInst: Instance? = nil
	local markers = arena:FindFirstChild("Markers")
	if markers ~= nil then
		boundsInst = markers:FindFirstChild("CameraBounds")
	end
	if boundsInst == nil then
		boundsInst = arena:FindFirstChild("CameraBounds")
	end
	local targetInst: Instance = if boundsInst ~= nil then boundsInst else arena

	local minX = targetInst:GetAttribute("MinX")
	local maxX = targetInst:GetAttribute("MaxX")
	local minZ = targetInst:GetAttribute("MinZ")
	local maxZ = targetInst:GetAttribute("MaxZ")

	if
		typeof(minX) == "number"
		and typeof(maxX) == "number"
		and typeof(minZ) == "number"
		and typeof(maxZ) == "number"
	then
		return {
			MinX = math.min(minX, maxX),
			MaxX = math.max(minX, maxX),
			MinZ = math.min(minZ, maxZ),
			MaxZ = math.max(minZ, maxZ),
		}
	end

	return nil
end

local function resolveCameraDefaults(arena: Instance?): BiomePresentationRegistry.CameraDefaults
	local actId = _stateActId
	local actIndex = _stateActIndex

	if arena ~= nil then
		local arenaActId = arena:GetAttribute("ActId")
		if typeof(arenaActId) == "string" and arenaActId ~= "" then
			actId = arenaActId
		end
		local arenaActIdx = arena:GetAttribute("ActIndex")
		if typeof(arenaActIdx) == "number" then
			actIndex = arenaActIdx
		end
	end

	return BiomePresentationRegistry:GetCameraDefaults(actId, actIndex)
end

local function observeArenaInstance(arena: Instance?): ()
	if arena == _observedArena then
		return
	end
	disconnectArenaAttrConns()
	if arena == nil then
		return
	end
	_observedArena = arena

	local genAttr = arena:GetAttribute("RoomGeneration")
	if typeof(genAttr) == "number" and genAttr ~= _lastRoomGeneration then
		_lastRoomGeneration = genAttr
		_needsSnap = true
		_facingSign = 1
	end

	table.insert(
		_arenaAttrConns,
		arena:GetAttributeChangedSignal("RoomGeneration"):Connect(function()
			local nextGen = arena:GetAttribute("RoomGeneration")
			if typeof(nextGen) == "number" and nextGen ~= _lastRoomGeneration then
				_lastRoomGeneration = nextGen
				_needsSnap = true
				_facingSign = 1
			end
		end)
	)
end

local function getLocalRootPart(): (BasePart?, Humanoid?)
	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return nil, nil
	end
	local character = localPlayer.Character
	if character == nil then
		return nil, nil
	end
	local hrp = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if hrp ~= nil and hrp:IsA("BasePart") then
		return hrp, humanoid
	end
	return nil, humanoid
end

local function restoreDefaultOrbitCamera(): ()
	local camera = Workspace.CurrentCamera
	if camera == nil then
		return
	end
	camera.CameraType = Enum.CameraType.Custom
	camera.FieldOfView = DEFAULT_ORBIT_FOV
	local _, humanoid = getLocalRootPart()
	if humanoid ~= nil then
		camera.CameraSubject = humanoid
	end
end

local function updateCamera(dt: number): ()
	if not _running or _debugOrbitEnabled then
		return
	end

	local camera = Workspace.CurrentCamera
	if camera == nil then
		return
	end

	local arena = getActiveArena()
	if arena ~= nil then
		observeArenaInstance(arena)
	end

	local hrp, _ = getLocalRootPart()
	if hrp == nil then
		return
	end

	if camera.CameraType ~= Enum.CameraType.Scriptable then
		camera.CameraType = Enum.CameraType.Scriptable
	end

	local defaults = resolveCameraDefaults(arena)
	local bounds = readArenaCameraBounds(arena)
	local rootPos = hrp.Position

	-- Snap smoothly on room transitions or large teleports so the camera never sweeps through void space.
	if _lastKnownRootPos ~= nil and (rootPos - _lastKnownRootPos).Magnitude > TELEPORT_SNAP_DISTANCE then
		_needsSnap = true
		_facingSign = 1
	end
	_lastKnownRootPos = rootPos

	-- Track horizontal facing sign gently for subtle X look-ahead along the 2.5D corridor.
	local lookX = hrp.CFrame.LookVector.X
	if math.abs(lookX) > 0.25 then
		_facingSign = if lookX >= 0 then 1 else -1
	end
	local targetLookAheadX = _facingSign * defaults.LookAheadX

	local rawTargetX = rootPos.X + targetLookAheadX
	local rawTargetZ = rootPos.Z
	if bounds ~= nil then
		rawTargetX = math.clamp(rawTargetX, bounds.MinX, bounds.MaxX)
		rawTargetZ = math.clamp(rawTargetZ, bounds.MinZ, bounds.MaxZ)
	end
	local targetFocus = Vector3.new(rawTargetX, rootPos.Y, rawTargetZ)

	if _needsSnap then
		_needsSnap = false
		_currentFocus = targetFocus
		_currentLookAheadX = targetLookAheadX
		_currentOffsetZ = defaults.OffsetZ
		_currentHeightY = defaults.HeightY
		_currentPitchOffsetY = defaults.PitchLookOffsetY
		_currentFov = defaults.Fov
	else
		local safeDt = math.clamp(dt, 0, 0.1)
		local focusAlpha = 1 - math.exp(-FOCUS_SMOOTH_RATE * safeDt)
		local lookAlpha = 1 - math.exp(-LOOKAHEAD_SMOOTH_RATE * safeDt)
		local paramAlpha = 1 - math.exp(-PARAMS_SMOOTH_RATE * safeDt)

		_currentLookAheadX += (targetLookAheadX - _currentLookAheadX) * lookAlpha
		local desiredX = rootPos.X + _currentLookAheadX
		local desiredZ = rootPos.Z
		if bounds ~= nil then
			desiredX = math.clamp(desiredX, bounds.MinX, bounds.MaxX)
			desiredZ = math.clamp(desiredZ, bounds.MinZ, bounds.MaxZ)
		end

		local smoothedDesired = Vector3.new(desiredX, rootPos.Y, desiredZ)
		_currentFocus = _currentFocus:Lerp(smoothedDesired, focusAlpha)
		_currentOffsetZ += (defaults.OffsetZ - _currentOffsetZ) * paramAlpha
		_currentHeightY += (defaults.HeightY - _currentHeightY) * paramAlpha
		_currentPitchOffsetY += (defaults.PitchLookOffsetY - _currentPitchOffsetY) * paramAlpha
		_currentFov += (defaults.Fov - _currentFov) * paramAlpha
	end

	-- Decay trauma and apply subtle screen-shake offset without mutating damped focus state.
	local shakeOffset = Vector3.zero
	local shakeRoll = 0
	if _shakeTrauma > 0 then
		_shakeClock += dt
		local intensity = _shakeTrauma * _shakeTrauma
		local ox = math.sin(_shakeClock * 43.0) * MAX_SHAKE_POS_OFFSET * intensity
		local oy = math.cos(_shakeClock * 59.0) * MAX_SHAKE_POS_OFFSET * 0.85 * intensity
		shakeOffset = Vector3.new(ox, oy, 0)
		shakeRoll = math.sin(_shakeClock * 31.0) * MAX_SHAKE_ROLL_RAD * intensity
		_shakeTrauma = math.max(0, _shakeTrauma - dt * SHAKE_DECAY_RATE)
	end

	-- Position camera on +Z looking strictly toward -Z so A/D maps to -X/+X and W/S maps to -Z/+Z.
	local camPos = Vector3.new(
		_currentFocus.X,
		_currentFocus.Y + _currentHeightY,
		_currentFocus.Z + _currentOffsetZ
	) + shakeOffset
	local lookTarget = Vector3.new(
		_currentFocus.X,
		_currentFocus.Y + _currentPitchOffsetY,
		_currentFocus.Z
	) + shakeOffset * 0.35

	local baseCF = CFrame.lookAt(camPos, lookTarget, Vector3.yAxis)
	if math.abs(shakeRoll) > 1e-5 then
		baseCF *= CFrame.Angles(0, 0, shakeRoll)
	end

	camera.CFrame = baseCF
	camera.FieldOfView = _currentFov
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if typeof(eventType) ~= "string" or typeof(rawPayload) ~= "table" then
		return
	end
	local payload = rawPayload :: { [string]: unknown }

	if eventType == "WeaponCritical" then
		addShakeImpulse(0.46)
	elseif eventType == "PoiseBreak" then
		addShakeImpulse(0.75)
	elseif eventType == "DamageApplied" then
		local isCrit = payload["IsCritical"] == true
		local poiseBroken = payload["PoiseBroken"] == true
		local amount = if typeof(payload["Amount"]) == "number" then payload["Amount"] :: number else 0
		if poiseBroken then
			addShakeImpulse(0.58)
		elseif isCrit then
			addShakeImpulse(0.42)
		elseif amount >= 25 then
			local scaled = math.clamp((amount - 15) / 55, 0.20, 0.45)
			addShakeImpulse(scaled)
		end
	elseif eventType == "ArenaLoaded" then
		_needsSnap = true
		_facingSign = 1
	end
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }
	local state = tbl["State"]
	if typeof(state) ~= "table" then
		return
	end
	local stateTbl = state :: { [string]: unknown }
	if typeof(stateTbl["CurrentActId"]) == "string" then
		_stateActId = stateTbl["CurrentActId"] :: string
	elseif typeof(stateTbl["ActId"]) == "string" then
		_stateActId = stateTbl["ActId"] :: string
	end
	if typeof(stateTbl["ActIndex"]) == "number" then
		_stateActIndex = stateTbl["ActIndex"] :: number
	end
end

local CameraController = {}

function CameraController:AddShake(intensity: number): ()
	addShakeImpulse(intensity)
end

function CameraController:IsDebugOrbitEnabled(): boolean
	return _debugOrbitEnabled
end

function CameraController:SetDebugOrbitEnabled(enabled: boolean): ()
	if _debugOrbitEnabled == enabled then
		return
	end
	_debugOrbitEnabled = enabled
	if enabled then
		_shakeTrauma = 0
		restoreDefaultOrbitCamera()
	else
		_needsSnap = true
	end
end

function CameraController:ToggleDebugOrbit(): boolean
	CameraController:SetDebugOrbitEnabled(not _debugOrbitEnabled)
	return _debugOrbitEnabled
end

function CameraController:Start(): ()
	if _running then
		return
	end
	_running = true
	_needsSnap = true
	_facingSign = 1

	local existingArena = getActiveArena()
	if existingArena ~= nil then
		observeArenaInstance(existingArena)
	end

	_workspaceAddedConn = Workspace.ChildAdded:Connect(function(child: Instance)
		if child.Name == "ActiveArena" then
			observeArenaInstance(child)
			_needsSnap = true
			_facingSign = 1
		end
	end)

	local gameRemotes = Remotes.GetGameRemotes()
	_syncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)
	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)

	RunService:BindToRenderStep(RENDER_STEP_NAME, Enum.RenderPriority.Camera.Value + 1, updateCamera)
end

function CameraController:Stop(): ()
	if not _running then
		return
	end
	_running = false

	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_STEP_NAME)
	end)

	if _syncConn ~= nil then
		_syncConn:Disconnect()
		_syncConn = nil
	end
	if _presentationConn ~= nil then
		_presentationConn:Disconnect()
		_presentationConn = nil
	end
	if _workspaceAddedConn ~= nil then
		_workspaceAddedConn:Disconnect()
		_workspaceAddedConn = nil
	end
	disconnectArenaAttrConns()

	_shakeTrauma = 0
	restoreDefaultOrbitCamera()
end

return CameraController
