--!strict

-- Client Steep Isometric 2.5D Camera Controller:
--   - Drives Workspace.CurrentCamera (CameraType.Scriptable) from +Z looking toward -Z so WASD maps 1:1
--     to screen axes and -Z backdrops remain cleanly open.
--   - Defaults to Steep Isometric 2.5D (~49° downward pitch) via BiomePresentationRegistry and supports
--     live Studio preset swapping via F9 (SteepIso25D <-> Side25D) with a 2-second corner toast.
--   - Follows the local player smoothly in both X and Z with slight XZ velocity look-ahead and soft
--     clamping to Workspace/ActiveArena's Markers/CameraBounds (MinX, MaxX, MinZ, MaxZ).
--   - Applies subtle damped screen-shake impulses on WeaponCritical, PoiseBreak, and heavy DamageApplied.
--   - Keeps F7 Studio free-cam toggle (bound in init.client.luau) to switch cleanly to Roblox orbit camera.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local BiomePresentationRegistry = require(ReplicatedStorage.Shared.Assets.BiomePresentationRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local InputController = require(script.Parent.Parent.InputController)

type ArenaCameraBounds = {
	MinX: number,
	MaxX: number,
	MinZ: number,
	MaxZ: number,
}

local RENDER_STEP_NAME = "GameCamera25D"
local TOAST_GUI_NAME = "CameraPresetToast"
local FOCUS_SMOOTH_RATE = 7.5
local LOOKAHEAD_SMOOTH_RATE = 3.8
local PARAMS_SMOOTH_RATE = 5.0
local SOFT_BOUND_SLACK = 2.5
local TELEPORT_SNAP_DISTANCE = 20.0
local SHAKE_DECAY_RATE = 2.6
local MAX_SHAKE_POS_OFFSET = 0.72
local MAX_SHAKE_ROLL_RAD = math.rad(1.35)
local DEFAULT_ORBIT_FOV = 70
local TOAST_DURATION_SECONDS = 2.0

local _running = false
local _debugOrbitEnabled = false
local _needsSnap = true
local _activePresetId: BiomePresentationRegistry.CameraPresetId = BiomePresentationRegistry.DefaultCameraPreset

local _stateActId: string? = nil
local _stateActIndex: number? = nil
local _localEntityId: string? = nil
local _lastRoomGeneration: number = -1
local _lastKnownRootPos: Vector3? = nil

local _currentFocus = Vector3.new(0, 3, 0)
local _currentLookAheadX = 0
local _currentLookAheadZ = 0
local _currentOffsetZ = 28
local _currentHeightY = 34
local _currentPitchOffsetY = 1.5
local _currentFov = 46

local _shakeTrauma = 0
local _shakeClock = 0

local _syncConn: RBXScriptConnection? = nil
local _presentationConn: RBXScriptConnection? = nil
local _workspaceAddedConn: RBXScriptConnection? = nil
local _presetKeyConn: RBXScriptConnection? = nil
local _arenaAttrConns: { RBXScriptConnection } = {}
local _observedArena: Instance? = nil

local _toastGui: ScreenGui? = nil
local _toastFrame: Frame? = nil
local _toastStroke: UIStroke? = nil
local _toastTitleLabel: TextLabel? = nil
local _toastDetailLabel: TextLabel? = nil
local _toastSeq = 0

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

local function softClamp(value: number, minVal: number, maxVal: number, slack: number): number
	if value < minVal then
		local excess = minVal - value
		return minVal - slack * (excess / (excess + slack))
	elseif value > maxVal then
		local excess = value - maxVal
		return maxVal + slack * (excess / (excess + slack))
	end
	return value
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

	return BiomePresentationRegistry:GetCameraDefaults(actId, actIndex, _activePresetId)
end

local function ensurePresetToastUi(): ()
	if _toastGui ~= nil and _toastGui.Parent ~= nil and _toastFrame ~= nil then
		return
	end

	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return
	end
	local playerGui = localPlayer:FindFirstChildOfClass("PlayerGui")
	if playerGui == nil then
		return
	end

	local existing = playerGui:FindFirstChild(TOAST_GUI_NAME)
	if existing ~= nil then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = TOAST_GUI_NAME
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 40
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = playerGui

	local frame = Instance.new("Frame")
	frame.Name = "ToastCard"
	frame.AnchorPoint = Vector2.new(1, 0)
	frame.Position = UDim2.new(1, -16, 0, 14)
	frame.Size = UDim2.fromOffset(304, 50)
	frame.BackgroundColor3 = Color3.fromRGB(16, 20, 28)
	frame.BackgroundTransparency = 0.12
	frame.BorderSizePixel = 0
	frame.Visible = false
	frame.Parent = gui

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 8)
	corner.Parent = frame

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(95, 212, 255)
	stroke.Thickness = 1.4
	stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	stroke.Parent = frame

	local titleLbl = Instance.new("TextLabel")
	titleLbl.Name = "Title"
	titleLbl.Position = UDim2.fromOffset(12, 6)
	titleLbl.Size = UDim2.new(1, -24, 0, 18)
	titleLbl.BackgroundTransparency = 1
	titleLbl.Font = Enum.Font.GothamBlack
	titleLbl.Text = ""
	titleLbl.TextColor3 = Color3.fromRGB(238, 242, 248)
	titleLbl.TextSize = 12
	titleLbl.TextXAlignment = Enum.TextXAlignment.Left
	titleLbl.Parent = frame

	local detailLbl = Instance.new("TextLabel")
	detailLbl.Name = "Detail"
	detailLbl.Position = UDim2.fromOffset(12, 25)
	detailLbl.Size = UDim2.new(1, -24, 0, 18)
	detailLbl.BackgroundTransparency = 1
	detailLbl.Font = Enum.Font.GothamMedium
	detailLbl.Text = ""
	detailLbl.TextColor3 = Color3.fromRGB(164, 186, 212)
	detailLbl.TextSize = 11
	detailLbl.TextXAlignment = Enum.TextXAlignment.Left
	detailLbl.Parent = frame

	_toastGui = gui
	_toastFrame = frame
	_toastStroke = stroke
	_toastTitleLabel = titleLbl
	_toastDetailLabel = detailLbl
end

local function showPresetToast(
	presetId: BiomePresentationRegistry.CameraPresetId,
	defaults: BiomePresentationRegistry.CameraDefaults
): ()
	ensurePresetToastUi()
	local frame = _toastFrame
	local titleLbl = _toastTitleLabel
	local detailLbl = _toastDetailLabel
	if frame == nil or titleLbl == nil or detailLbl == nil then
		return
	end

	local accent = if presetId == BiomePresentationRegistry.DefaultCameraPreset
		then Color3.fromRGB(95, 212, 255)
		else Color3.fromRGB(245, 174, 86)

	if _toastStroke ~= nil then
		_toastStroke.Color = accent
	end
	titleLbl.Text = string.format("CAMERA: %s  (F9)", presetId)
	titleLbl.TextColor3 = accent
	detailLbl.Text = string.format(
		"HeightY %.1f  |  OffsetZ %.1f  |  FOV %.0f",
		defaults.HeightY,
		defaults.OffsetZ,
		defaults.Fov
	)

	frame.Visible = true
	_toastSeq += 1
	local capturedSeq = _toastSeq
	task.delay(TOAST_DURATION_SECONDS, function()
		if _toastSeq == capturedSeq and _toastFrame ~= nil and _toastFrame.Parent ~= nil then
			_toastFrame.Visible = false
		end
	end)
end

local function destroyPresetToastUi(): ()
	_toastSeq += 1
	if _toastGui ~= nil then
		_toastGui:Destroy()
		_toastGui = nil
	end
	_toastFrame = nil
	_toastStroke = nil
	_toastTitleLabel = nil
	_toastDetailLabel = nil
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
	end

	table.insert(
		_arenaAttrConns,
		arena:GetAttributeChangedSignal("RoomGeneration"):Connect(function()
			local nextGen = arena:GetAttribute("RoomGeneration")
			if typeof(nextGen) == "number" and nextGen ~= _lastRoomGeneration then
				_lastRoomGeneration = nextGen
				_needsSnap = true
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

local function computeVelocityLookAhead(
	hrp: BasePart,
	humanoid: Humanoid?,
	defaults: BiomePresentationRegistry.CameraDefaults
): (number, number)
	local moveSpeed = if humanoid ~= nil and humanoid.WalkSpeed > 1 then humanoid.WalkSpeed else 16
	local vel = hrp.AssemblyLinearVelocity
	local velX = vel.X
	local velZ = vel.Z
	local speedXZ = math.sqrt(velX * velX + velZ * velZ)

	if speedXZ < 0.75 then
		local liveDirXZ = InputController:GetLiveMoveDirectionXZ()
		if liveDirXZ ~= nil then
			velX = liveDirXZ.X * moveSpeed
			velZ = liveDirXZ.Z * moveSpeed
			speedXZ = math.sqrt(velX * velX + velZ * velZ)
		elseif humanoid ~= nil and humanoid.MoveDirection.Magnitude > 0.1 then
			velX = humanoid.MoveDirection.X * moveSpeed
			velZ = humanoid.MoveDirection.Z * moveSpeed
			speedXZ = math.sqrt(velX * velX + velZ * velZ)
		end
	end

	if speedXZ < 0.75 then
		return 0, 0
	end

	local normX = math.clamp(velX / moveSpeed, -1, 1)
	local normZ = math.clamp(velZ / moveSpeed, -1, 1)
	local maxAheadX = defaults.LookAheadX
	local maxAheadZ = defaults.LookAheadZ or 0
	return normX * maxAheadX, normZ * maxAheadZ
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

	local hrp, humanoid = getLocalRootPart()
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
	end
	_lastKnownRootPos = rootPos

	local targetLookAheadX, targetLookAheadZ = computeVelocityLookAhead(hrp, humanoid, defaults)

	if _needsSnap then
		_needsSnap = false
		_currentLookAheadX = 0
		_currentLookAheadZ = 0
		local snapX = rootPos.X
		local snapZ = rootPos.Z
		if bounds ~= nil then
			snapX = softClamp(snapX, bounds.MinX, bounds.MaxX, SOFT_BOUND_SLACK)
			snapZ = softClamp(snapZ, bounds.MinZ, bounds.MaxZ, SOFT_BOUND_SLACK)
		end
		_currentFocus = Vector3.new(snapX, rootPos.Y, snapZ)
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
		_currentLookAheadZ += (targetLookAheadZ - _currentLookAheadZ) * lookAlpha

		local desiredX = rootPos.X + _currentLookAheadX
		local desiredZ = rootPos.Z + _currentLookAheadZ
		if bounds ~= nil then
			desiredX = softClamp(desiredX, bounds.MinX, bounds.MaxX, SOFT_BOUND_SLACK)
			desiredZ = softClamp(desiredZ, bounds.MinZ, bounds.MaxZ, SOFT_BOUND_SLACK)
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

	-- Position camera on +Z looking strictly toward -Z so WASD maps 1:1 to screen axes (-X/+X, -Z/+Z).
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

local function resolveLocalEntityId(): string?
	if _localEntityId ~= nil and _localEntityId ~= "" then
		return _localEntityId
	end
	local localPlayer = Players.LocalPlayer
	local char = if localPlayer ~= nil then localPlayer.Character else nil
	if char ~= nil then
		local rawId = char:GetAttribute("EntityId")
		if typeof(rawId) == "string" and rawId ~= "" then
			_localEntityId = rawId
			return rawId
		end
	end
	return nil
end

local function findEntityWorldPosition(entityId: unknown): Vector3?
	if typeof(entityId) ~= "string" or entityId == "" then
		return nil
	end
	for _, player in ipairs(Players:GetPlayers()) do
		local char = player.Character
		if char ~= nil and char:GetAttribute("EntityId") == entityId then
			local hrp = char:FindFirstChild("HumanoidRootPart")
			if hrp ~= nil and hrp:IsA("BasePart") then
				return hrp.Position
			end
		end
	end
	local encounter = Workspace:FindFirstChild("ActiveEncounter")
	if encounter ~= nil then
		for _, child in ipairs(encounter:GetChildren()) do
			if child:IsA("Model") and child:GetAttribute("EntityId") == entityId then
				local primary = child.PrimaryPart or child:FindFirstChild("HumanoidRootPart")
				if primary ~= nil and primary:IsA("BasePart") then
					return primary.Position
				end
			end
		end
	end
	return nil
end

local function isLocalPlayerParticipant(payload: { [string]: unknown }): boolean
	local localId = resolveLocalEntityId()
	if localId == nil then
		return false
	end
	for _, field in ipairs({ "EntityId", "SourceId", "TargetId", "DefenderId", "AttackerId", "VictimId" }) do
		if payload[field] == localId then
			return true
		end
	end
	return false
end

local function isWithinLocalProximity(payload: { [string]: unknown }, maxDist: number): boolean
	local hrp, _ = getLocalRootPart()
	if hrp == nil then
		return false
	end
	local eventPos: Vector3? = if typeof(payload["Position"]) == "Vector3"
		then payload["Position"] :: Vector3
		else (
			findEntityWorldPosition(payload["TargetId"])
			or findEntityWorldPosition(payload["EntityId"])
			or findEntityWorldPosition(payload["SourceId"])
			or findEntityWorldPosition(payload["AttackerId"])
		)
	if eventPos == nil then
		return false
	end
	return (eventPos - hrp.Position).Magnitude <= maxDist
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if typeof(eventType) ~= "string" or typeof(rawPayload) ~= "table" then
		return
	end
	local payload = rawPayload :: { [string]: unknown }

	if eventType == "ParrySuccess" then
		if isLocalPlayerParticipant(payload) then
			local isPerfect = payload["IsPerfect"] == true
			addShakeImpulse(if isPerfect then 0.62 else 0.50)
		end
	elseif eventType == "ShieldBreak" then
		if isLocalPlayerParticipant(payload) then
			addShakeImpulse(0.48)
		end
	elseif eventType == "WeaponM2" then
		if isLocalPlayerParticipant(payload) then
			local rawCharge = payload["ChargeRatio"]
			local chargeRatio = if typeof(rawCharge) == "number" then math.clamp(rawCharge :: number, 0, 1) else 0.4
			addShakeImpulse(0.30 + chargeRatio * 0.24)
		elseif isWithinLocalProximity(payload, 18.0) then
			addShakeImpulse(0.14)
		end
	elseif eventType == "WeaponCritical" then
		if isLocalPlayerParticipant(payload) then
			addShakeImpulse(0.46)
		elseif isWithinLocalProximity(payload, 20.0) then
			addShakeImpulse(0.20)
		end
	elseif eventType == "PoiseBreak" then
		if isLocalPlayerParticipant(payload) then
			addShakeImpulse(0.75)
		elseif isWithinLocalProximity(payload, 28.0) then
			addShakeImpulse(0.38)
		end
	elseif eventType == "DamageApplied" then
		local isCrit = payload["IsCritical"] == true
		local poiseBroken = payload["PoiseBroken"] == true
		local amount = if typeof(payload["Amount"]) == "number" then payload["Amount"] :: number else 0
		if isLocalPlayerParticipant(payload) then
			if poiseBroken then
				addShakeImpulse(0.58)
			elseif isCrit then
				addShakeImpulse(0.42)
			elseif amount >= 25 then
				local scaled = math.clamp((amount - 15) / 55, 0.20, 0.45)
				addShakeImpulse(scaled)
			end
		elseif amount >= 30 and isWithinLocalProximity(payload, 26.0) then
			-- Subtle co-op proximity shake only for nearby Boss / heavy slams.
			addShakeImpulse(math.clamp((amount - 20) / 80, 0.14, 0.30))
		end
	elseif eventType == "ArenaLoaded" then
		_needsSnap = true
	end
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }
	local hud = tbl["Hud"]
	if typeof(hud) == "table" then
		local entityId = (hud :: { [string]: unknown })["EntityId"]
		if typeof(entityId) == "string" and entityId ~= "" then
			_localEntityId = entityId
		end
	end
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

function CameraController:GetActivePreset(): BiomePresentationRegistry.CameraPresetId
	return _activePresetId
end

function CameraController:SetPreset(
	presetId: BiomePresentationRegistry.CameraPresetId,
	showToast: boolean?
): BiomePresentationRegistry.CameraDefaults
	_activePresetId = presetId
	if _debugOrbitEnabled then
		_debugOrbitEnabled = false
		_needsSnap = true
	end
	local defaults = resolveCameraDefaults(getActiveArena())
	if showToast == true then
		showPresetToast(_activePresetId, defaults)
	end
	return defaults
end

function CameraController:TogglePreset(): (BiomePresentationRegistry.CameraPresetId, BiomePresentationRegistry.CameraDefaults)
	local nextPreset: BiomePresentationRegistry.CameraPresetId =
		if _activePresetId == BiomePresentationRegistry.DefaultCameraPreset
		then BiomePresentationRegistry.Side25DCameraPreset
		else BiomePresentationRegistry.DefaultCameraPreset
	local defaults = CameraController:SetPreset(nextPreset, true)
	print(
		string.format(
			"[CameraController] Preset: %s (HeightY=%.1f, OffsetZ=%.1f, FOV=%.0f)",
			nextPreset,
			defaults.HeightY,
			defaults.OffsetZ,
			defaults.Fov
		)
	)
	return nextPreset, defaults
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
	_activePresetId = BiomePresentationRegistry.DefaultCameraPreset

	local existingArena = getActiveArena()
	if existingArena ~= nil then
		observeArenaInstance(existingArena)
	end

	_workspaceAddedConn = Workspace.ChildAdded:Connect(function(child: Instance)
		if child.Name == "ActiveArena" then
			observeArenaInstance(child)
			_needsSnap = true
		end
	end)

	local gameRemotes = Remotes.GetGameRemotes()
	_syncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)
	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)

	if RunService:IsStudio() then
		_presetKeyConn = UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
			if gameProcessedEvent or UserInputService:GetFocusedTextBox() ~= nil then
				return
			end
			if input.KeyCode == Enum.KeyCode.F9 then
				CameraController:TogglePreset()
			end
		end)
	end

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
	if _presetKeyConn ~= nil then
		_presetKeyConn:Disconnect()
		_presetKeyConn = nil
	end
	disconnectArenaAttrConns()
	destroyPresetToastUi()

	_shakeTrauma = 0
	restoreDefaultOrbitCamera()
end

return CameraController
