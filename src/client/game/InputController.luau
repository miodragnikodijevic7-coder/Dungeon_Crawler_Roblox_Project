--!strict

-- Game client input controller (full 8-way / 360° XZ character-facing aim; zero mouse/camera raycasting).
-- Uses Roblox's built-in PlayerModule:GetControls():GetMoveVector() projected onto the active camera's
-- flattened XZ forward/right axes (with Humanoid.MoveDirection fallback) so WASD, Arrow keys, Gamepad,
-- and Touch all snap facing instantaneously on RenderStepped with zero interpolation or spin.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local UiModalState = require(script.Parent.Presentation.UiModalState)

export type ClientCombatIntent = "M1" | "M2" | "M2Start" | "M2Release" | "Dash" | "Parry" | "Scroll1" | "Scroll2"

export type IntentPayload = {
	Origin: CFrame?,
	Direction: Vector3?,
	TargetPosition: Vector3?,
}

type PlayerControls = {
	GetMoveVector: (self: PlayerControls) -> Vector3,
}

type PlayerModuleApi = {
	GetControls: (self: PlayerModuleApi) -> PlayerControls,
}

local FACING_RENDER_STEP_NAME = "InstantFacing8Way"
local DEFAULT_FACING_TARGET_RANGE = 14
local MOVE_DIRECTION_THRESHOLD = 0.01
local YAW_ALIGNED_DOT_THRESHOLD = 0.999
local DASH_ATTACK_CANCEL_RATIO = CombatConstants.Dash.AttackCancelRatio
local LUNGE_CONSTRAINT_NAME = "LocalM1LungeLinearVelocity"
local LUNGE_ATTACHMENT_NAME = "LocalM1LungeAttachment"
local LUNGE_LINEAR_MAX_FORCE = 35000
local LUNGE_CRUISE_END_RATIO = 0.35
local LUNGE_WALL_INSET_STUDS = 1.50
local LUNGE_MAX_SPEED = 52
local LUNGE_MIN_DURATION = 0.05
local LUNGE_MAX_DURATION = 0.35

type LocalLungeState = {
	DirectionXZ: Vector3,
	PeakSpeed: number,
	StartedAt: number,
	EndsAt: number,
	Duration: number,
	Constraint: LinearVelocity,
	RootPart: BasePart,
}

local _inputConn: RBXScriptConnection? = nil
local _inputEndedConn: RBXScriptConnection? = nil
local _focusReleasedConn: RBXScriptConnection? = nil
local _charAddedConn: RBXScriptConnection? = nil
local _presentationConn: RBXScriptConnection? = nil
local _runStateConn: RBXScriptConnection? = nil
local _modalUnsub: (() -> ())? = nil
local _isHoldingM2 = false
local _combatIntentRemote: RemoteEvent? = nil
local _playerControls: PlayerControls? = nil
local _playerModuleAttempted = false

local _localEntityId: string? = nil
local _lastSnappedFacingXZ: Vector3? = nil
local _isDashing = false
local _dashStartedAt = 0
local _dashDuration = CombatConstants.Dash.DurationSeconds
local _swingLockedUntil = 0
local _isControlLocked = false
local _isChargingM2 = false
local _activeLunge: LocalLungeState? = nil

local function tryFlattenXZ(vec: Vector3): Vector3?
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > MOVE_DIRECTION_THRESHOLD then
		return flat.Unit
	end
	return nil
end

local function flattenXZ(vec: Vector3): Vector3
	local flat = tryFlattenXZ(vec)
	if flat ~= nil then
		return flat
	end
	return Vector3.new(0, 0, -1)
end

local function getPlayerControls(): PlayerControls?
	if _playerControls ~= nil then
		return _playerControls
	end
	if _playerModuleAttempted then
		return nil
	end
	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return nil
	end
	local playerScripts = localPlayer:FindFirstChildOfClass("PlayerScripts")
	if playerScripts == nil then
		return nil
	end
	local mod = playerScripts:FindFirstChild("PlayerModule")
	if mod == nil or not mod:IsA("ModuleScript") then
		return nil
	end
	_playerModuleAttempted = true
	local ok, result = pcall(function(): PlayerControls?
		local requireFn = require :: (ModuleScript) -> unknown
		local playerModule = (requireFn(mod) :: unknown) :: PlayerModuleApi
		if typeof(playerModule) == "table" and typeof(playerModule.GetControls) == "function" then
			return playerModule:GetControls()
		end
		return nil
	end)
	if ok and result ~= nil then
		_playerControls = result
	end
	return _playerControls
end

local function getLocalCharacterParts(): (Model?, BasePart?, Humanoid?)
	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return nil, nil, nil
	end
	local character = localPlayer.Character
	if character == nil then
		return nil, nil, nil
	end
	local hrp = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local rootPart: BasePart? = if hrp ~= nil and hrp:IsA("BasePart") then hrp else nil
	return character, rootPart, humanoid
end

local function disableAutoRotate(character: Model?): ()
	if character == nil then
		return
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if humanoid ~= nil then
		humanoid.AutoRotate = false
		return
	end
	task.spawn(function()
		local waited = character:WaitForChild("Humanoid", 5)
		if waited ~= nil and waited:IsA("Humanoid") then
			waited.AutoRotate = false
		end
	end)
end

local function getLiveEntityId(character: Model?): string?
	if _localEntityId ~= nil then
		return _localEntityId
	end
	if character ~= nil then
		local attr = character:GetAttribute("EntityId")
		if typeof(attr) == "string" and attr ~= "" then
			_localEntityId = attr
			return attr
		end
	end
	return nil
end

local function isLocalEntityEvent(payload: { [string]: unknown }): boolean
	local character = select(1, getLocalCharacterParts())
	local localId = getLiveEntityId(character)
	if localId == nil then
		return false
	end
	local eventEntityId = payload["EntityId"]
	return typeof(eventEntityId) == "string" and eventEntityId == localId
end

local function zeroLocalVelocityXZ(hrp: BasePart?): ()
	if hrp == nil or hrp.Parent == nil or hrp.Anchored then
		return
	end
	local curVel = hrp.AssemblyLinearVelocity
	hrp.AssemblyLinearVelocity = Vector3.new(0, curVel.Y, 0)
	hrp.AssemblyAngularVelocity = Vector3.zero
end

local function buildLocalWallRaycastParams(character: Model?): RaycastParams
	local rayParams = RaycastParams.new()
	rayParams.FilterType = Enum.RaycastFilterType.Exclude
	rayParams.RespectCanCollide = true
	local exclude: { Instance } = {}
	if character ~= nil then
		table.insert(exclude, character)
	end
	for _, folderName in ipairs({ "ActiveEncounter", "CombatProjectiles", "CombatVfx" }) do
		local folder = Workspace:FindFirstChild(folderName)
		if folder ~= nil then
			table.insert(exclude, folder)
		end
	end
	local activeArena = Workspace:FindFirstChild("ActiveArena")
	if activeArena ~= nil then
		for _, ignoreName in ipairs({ "Backdrop", "Markers", "Interactables", "ExitPortalVisual" }) do
			local sub = activeArena:FindFirstChild(ignoreName)
			if sub ~= nil then
				table.insert(exclude, sub)
			end
		end
	end
	rayParams.FilterDescendantsInstances = exclude
	return rayParams
end

local function stopLocalLunge(hrpOverride: BasePart?, stopVelocity: boolean): ()
	local active = _activeLunge
	_activeLunge = nil

	local hrp = hrpOverride
	if active ~= nil then
		if active.Constraint.Parent ~= nil then
			active.Constraint:Destroy()
		end
		if hrp == nil then
			hrp = active.RootPart
		end
	end

	if hrp ~= nil and hrp.Parent ~= nil then
		local stray = hrp:FindFirstChild(LUNGE_CONSTRAINT_NAME)
		if stray ~= nil then
			stray:Destroy()
		end
		if stopVelocity then
			zeroLocalVelocityXZ(hrp)
		end
	end
end

local function ensureLocalLungeAttachment(hrp: BasePart): Attachment
	local existing = hrp:FindFirstChild(LUNGE_ATTACHMENT_NAME)
	if existing ~= nil and existing:IsA("Attachment") then
		return existing
	end
	local created = Instance.new("Attachment")
	created.Name = LUNGE_ATTACHMENT_NAME
	created.CFrame = CFrame.identity
	created.Parent = hrp
	return created
end

local function computeLocalLungeSpeed(lunge: LocalLungeState, now: number): number
	local progress = math.clamp((now - lunge.StartedAt) / math.max(0.01, lunge.Duration), 0, 1)
	if progress >= 1 then
		return 0
	end
	if progress <= LUNGE_CRUISE_END_RATIO then
		return lunge.PeakSpeed
	end
	local decelT = math.clamp((progress - LUNGE_CRUISE_END_RATIO) / math.max(0.01, 1 - LUNGE_CRUISE_END_RATIO), 0, 1)
	return lunge.PeakSpeed * (1 - decelT)
end

local function startLocalLunge(
	character: Model?,
	hrp: BasePart?,
	dirXZ: Vector3,
	stepImpulse: number,
	stepDuration: number
): ()
	if hrp == nil or hrp.Parent == nil or hrp.Anchored then
		return
	end
	local flatDir = tryFlattenXZ(dirXZ)
	if flatDir == nil or stepImpulse <= 0 or stepDuration <= 0 then
		return
	end

	-- Clean replacement on rapid M1 spam: never stack velocities.
	stopLocalLunge(hrp, false)

	local duration = math.clamp(stepDuration, LUNGE_MIN_DURATION, LUNGE_MAX_DURATION)
	local distance = math.max(0, stepImpulse * duration)
	local rayParams = buildLocalWallRaycastParams(character)
	local wallHit = Workspace:Raycast(hrp.Position, flatDir * (distance + LUNGE_WALL_INSET_STUDS), rayParams)
	local safeDistance = distance
	if wallHit ~= nil then
		safeDistance = math.max(0, (wallHit.Position - hrp.Position).Magnitude - LUNGE_WALL_INSET_STUDS)
	end
	if safeDistance <= 0.15 then
		zeroLocalVelocityXZ(hrp)
		return
	end

	local areaFactor = 0.5 * (1 + LUNGE_CRUISE_END_RATIO)
	local peakSpeed = math.clamp(safeDistance / (duration * areaFactor), 14, LUNGE_MAX_SPEED)
	local attachment = ensureLocalLungeAttachment(hrp)

	local lv = Instance.new("LinearVelocity")
	lv.Name = LUNGE_CONSTRAINT_NAME
	lv.Attachment0 = attachment
	lv.RelativeTo = Enum.ActuatorRelativeTo.World
	lv.VelocityConstraintMode = Enum.VelocityConstraintMode.Plane
	lv.PrimaryTangentAxis = Vector3.xAxis
	lv.SecondaryTangentAxis = Vector3.zAxis
	lv.PlaneVelocity = Vector2.new(flatDir.X * peakSpeed, flatDir.Z * peakSpeed)
	lv.ForceLimitMode = Enum.ForceLimitMode.Magnitude
	lv.MaxForce = LUNGE_LINEAR_MAX_FORCE
	lv.Parent = hrp

	hrp.AssemblyAngularVelocity = Vector3.zero

	local now = os.clock()
	_activeLunge = {
		DirectionXZ = flatDir,
		PeakSpeed = peakSpeed,
		StartedAt = now,
		EndsAt = now + duration,
		Duration = duration,
		Constraint = lv,
		RootPart = hrp,
	}
end

local function updateLocalLunge(character: Model?, hrp: BasePart?, now: number): ()
	local active = _activeLunge
	if active == nil then
		return
	end
	if hrp == nil or hrp.Parent == nil or hrp.Anchored or active.Constraint.Parent == nil or now >= active.EndsAt then
		stopLocalLunge(hrp, true)
		return
	end
	if _isControlLocked then
		stopLocalLunge(hrp, true)
		return
	end

	local speed = computeLocalLungeSpeed(active, now)
	if speed <= 0.1 then
		stopLocalLunge(hrp, true)
		return
	end

	local lookAhead = LUNGE_WALL_INSET_STUDS + 0.5
	local rayParams = buildLocalWallRaycastParams(character)
	local wallHit = Workspace:Raycast(hrp.Position, active.DirectionXZ * lookAhead, rayParams)
	if wallHit ~= nil then
		stopLocalLunge(hrp, true)
		return
	end

	active.Constraint.PlaneVelocity = Vector2.new(active.DirectionXZ.X * speed, active.DirectionXZ.Z * speed)
end

-- Single source of truth for 8-way / 360° live movement direction on XZ.
-- Projects Roblox's built-in PlayerModule:GetControls():GetMoveVector() onto the active camera's
-- flattened XZ forward/right vectors (covering WASD, Arrows, Gamepad, Touch), falling back to
-- Humanoid.MoveDirection flattened to XZ. Returns nil when idle.
local function getLiveMoveDirectionXZ(): Vector3?
	local controls = getPlayerControls()
	if controls ~= nil then
		local ok, moveVec = pcall(function(): Vector3
			return controls:GetMoveVector()
		end)
		if ok and typeof(moveVec) == "Vector3" then
			local moveMag = Vector2.new(moveVec.X, moveVec.Z).Magnitude
			if moveMag > MOVE_DIRECTION_THRESHOLD then
				local camera = Workspace.CurrentCamera
				local camFwd = Vector3.new(0, 0, -1)
				local camRight = Vector3.new(1, 0, 0)
				if camera ~= nil then
					local flatFwd = tryFlattenXZ(camera.CFrame.LookVector)
					local flatRight = tryFlattenXZ(camera.CFrame.RightVector)
					if flatFwd ~= nil then
						camFwd = flatFwd
					end
					if flatRight ~= nil then
						camRight = flatRight
					end
				end
				-- GetMoveVector uses +X right, -Z forward.
				local worldDir = camRight * moveVec.X + camFwd * (-moveVec.Z)
				local flatWorld = tryFlattenXZ(worldDir)
				if flatWorld ~= nil then
					return flatWorld
				end
			end
		end
	end

	local _, _, humanoid = getLocalCharacterParts()
	if humanoid ~= nil and humanoid.MoveDirection.Magnitude > MOVE_DIRECTION_THRESHOLD then
		return tryFlattenXZ(humanoid.MoveDirection)
	end

	return nil
end

local function shouldSnapFacing(intent: ClientCombatIntent): boolean
	return intent == "M1"
		or intent == "M2"
		or intent == "M2Start"
		or intent == "M2Release"
		or intent == "Scroll1"
		or intent == "Scroll2"
		or intent == "Dash"
end

local function isDashCancelIntent(intent: ClientCombatIntent): boolean
	return intent == "M1"
		or intent == "M2"
		or intent == "M2Start"
		or intent == "Scroll1"
		or intent == "Scroll2"
end

local function snapRootFacingXZ(hrp: BasePart, dirXZ: Vector3): CFrame
	local currentLook = flattenXZ(hrp.CFrame.LookVector)
	if currentLook:Dot(dirXZ) < YAW_ALIGNED_DOT_THRESHOLD then
		local pos = hrp.Position
		local prevVel = hrp.AssemblyLinearVelocity
		local snappedCF = CFrame.lookAt(pos, pos + dirXZ, Vector3.yAxis)
		hrp.CFrame = snappedCF
		hrp.AssemblyLinearVelocity = prevVel
		hrp.AssemblyAngularVelocity = Vector3.zero
		_lastSnappedFacingXZ = dirXZ
		return snappedCF
	end
	hrp.AssemblyAngularVelocity = Vector3.zero
	_lastSnappedFacingXZ = dirXZ
	return hrp.CFrame
end

local function updateInstantFacing(): ()
	local character, hrp, humanoid = getLocalCharacterParts()
	if hrp == nil or hrp.Parent == nil or humanoid == nil or humanoid.Health <= 0 then
		if _activeLunge ~= nil then
			stopLocalLunge(hrp, true)
		end
		return
	end

	if humanoid.AutoRotate then
		humanoid.AutoRotate = false
	end

	-- Clear expired dash flag safely in case a DashEnd packet is delayed.
	local now = os.clock()
	if _isDashing and (now - _dashStartedAt) >= _dashDuration + 0.08 then
		_isDashing = false
	end

	-- Always step/clean up the client-owned M1 lunge even if a modal opens mid-swing.
	updateLocalLunge(character, hrp, now)

	if UiModalState:IsAnyModalOpen() or UserInputService:GetFocusedTextBox() ~= nil then
		return
	end

	-- Never rotate mid-dash, mid-active-swing/lunge lock, or while control-locked.
	-- M2 Charge explicitly ALLOWS instant facing snap so players can redirect before releasing.
	local inSwingLock = (not _isChargingM2) and (now < _swingLockedUntil)
	if _isDashing or inSwingLock or _isControlLocked then
		return
	end

	local liveDirXZ = getLiveMoveDirectionXZ()
	if liveDirXZ ~= nil then
		snapRootFacingXZ(hrp, liveDirXZ)
	else
		-- Preserve last snapped facing when idle; clear stray spin from walls/enemies.
		if hrp.AssemblyAngularVelocity.Magnitude > 1e-4 then
			hrp.AssemblyAngularVelocity = Vector3.zero
		end
	end
end

local function getCharacterFacingSnapshot(intent: ClientCombatIntent): (CFrame?, Vector3?, Vector3?)
	local _, hrp, humanoid = getLocalCharacterParts()
	if hrp == nil then
		return nil, nil, nil
	end

	local flatLook = flattenXZ(hrp.CFrame.LookVector)
	local liveDirXZ = getLiveMoveDirectionXZ()
	local intendedDir = if liveDirXZ ~= nil
		then liveDirXZ
		elseif _lastSnappedFacingXZ ~= nil then _lastSnappedFacingXZ :: Vector3
		else flatLook

	local origin = hrp.CFrame
	local direction = flatLook
	local targetPosition: Vector3? = nil

	if shouldSnapFacing(intent) then
		direction = intendedDir

		-- Late-dash attack cancel: stop local dash slide cleanly before snapping facing for the attack.
		if _isDashing and isDashCancelIntent(intent) then
			local elapsed = os.clock() - _dashStartedAt
			local progress = if _dashDuration > 1e-4 then elapsed / _dashDuration else 1.0
			if progress >= DASH_ATTACK_CANCEL_RATIO then
				_isDashing = false
				zeroLocalVelocityXZ(hrp)
			end
		end

		if humanoid == nil or humanoid.Health > 0 then
			local canSnapNow = (not _isDashing) or (intent == "Dash")
			if canSnapNow and (liveDirXZ ~= nil or _lastSnappedFacingXZ ~= nil) then
				origin = snapRootFacingXZ(hrp, intendedDir)
			end
		end

		if intent ~= "Dash" then
			-- Strictly HumanoidRootPart-originated forward point (zero mouse or camera raycasting).
			targetPosition = hrp.Position + intendedDir * DEFAULT_FACING_TARGET_RANGE
		end
	end

	return origin, direction, targetPosition
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if typeof(eventType) ~= "string" or typeof(rawPayload) ~= "table" then
		return
	end
	local payload = rawPayload :: { [string]: unknown }
	if not isLocalEntityEvent(payload) then
		return
	end

	local character, hrp = getLocalCharacterParts()
	local now = os.clock()

	if eventType == "DashStart" then
		stopLocalLunge(hrp, false)
		local isBlink = payload["IsBlink"] == true or payload["DashMode"] == "PhaseBlink"
		local rawIFrames = payload["IFrameSeconds"]
		local dur = if typeof(rawIFrames) == "number" then math.clamp(rawIFrames, 0.16, 0.28) else CombatConstants.Dash.DurationSeconds
		_swingLockedUntil = 0
		_isChargingM2 = false
		if isBlink then
			_isDashing = false
			zeroLocalVelocityXZ(hrp)
		else
			_isDashing = true
			_dashStartedAt = now
			_dashDuration = dur
		end
	elseif eventType == "DashEnd" then
		_isDashing = false
		if _activeLunge == nil then
			zeroLocalVelocityXZ(hrp)
		end
	elseif eventType == "M2ChargeStart" then
		stopLocalLunge(hrp, false)
		_isDashing = false
		_isChargingM2 = true
		_swingLockedUntil = 0
	elseif eventType == "M2ChargeCancel" then
		_isChargingM2 = false
	elseif eventType == "WeaponM1" or eventType == "WeaponCritical" or eventType == "WeaponM2" then
		_isDashing = false
		if eventType == "WeaponM2" then
			_isChargingM2 = false
		end
		local windup = if typeof(payload["WindupSeconds"]) == "number" then payload["WindupSeconds"] :: number else 0.12
		local active = if typeof(payload["ActiveSeconds"]) == "number" then payload["ActiveSeconds"] :: number else 0.10
		local rawStepImpulse = payload["StepImpulse"]
		local stepImpulse = if typeof(rawStepImpulse) == "number" then rawStepImpulse else 0
		local rawStepDur = payload["StepDuration"]
		local stepDur = if typeof(rawStepDur) == "number" then rawStepDur else 0
		local lockDur = math.max(windup + active, stepDur)
		_swingLockedUntil = now + lockDur

		if eventType == "WeaponM1" or eventType == "WeaponCritical" then
			local rawFacing = payload["FacingDirection"]
			local facingDir = if typeof(rawFacing) == "Vector3" then tryFlattenXZ(rawFacing :: Vector3) else nil
			local resolvedDir = facingDir or _lastSnappedFacingXZ or (if hrp ~= nil then flattenXZ(hrp.CFrame.LookVector) else Vector3.new(0, 0, -1))
			if hrp ~= nil and hrp.Parent ~= nil and facingDir ~= nil then
				snapRootFacingXZ(hrp, resolvedDir)
			end
			if stepImpulse > 0 and stepDur > 0 then
				startLocalLunge(character, hrp, resolvedDir, stepImpulse, stepDur)
			end
		end
	elseif eventType == "MeleeSwingStopped" or eventType == "PoiseBreak" then
		_swingLockedUntil = 0
		_isChargingM2 = false
		stopLocalLunge(hrp, eventType == "PoiseBreak")
		if eventType == "PoiseBreak" then
			_isDashing = false
			zeroLocalVelocityXZ(hrp)
		end
	end
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }
	local hud = tbl["Hud"]
	if typeof(hud) ~= "table" then
		return
	end
	local hudTbl = hud :: { [string]: unknown }
	if typeof(hudTbl["EntityId"]) == "string" and hudTbl["EntityId"] ~= "" then
		_localEntityId = hudTbl["EntityId"] :: string
	end
	local combatState = hudTbl["CombatState"]
	if typeof(combatState) == "string" then
		_isControlLocked = (combatState == "Staggered" or combatState == "Dead")
		_isChargingM2 = (combatState == "Charging")
		if combatState ~= "Dashing" and _isDashing and (os.clock() - _dashStartedAt) >= 0.05 then
			_isDashing = false
		end
	end
end

local InputController = {}

function InputController:GetLiveMoveDirectionXZ(): Vector3?
	return getLiveMoveDirectionXZ()
end

function InputController:GetDashCancelRatio(): number
	return DASH_ATTACK_CANCEL_RATIO
end

function InputController:SendIntent(intent: ClientCombatIntent, payloadOverride: IntentPayload?): ()
	local remote: RemoteEvent
	if _combatIntentRemote ~= nil then
		remote = _combatIntentRemote
	else
		remote = Remotes.GetGameRemotes().CombatIntent
		_combatIntentRemote = remote
	end

	local payload: IntentPayload
	if payloadOverride ~= nil then
		payload = payloadOverride
	else
		local origin, direction, targetPosition = getCharacterFacingSnapshot(intent)
		payload = {
			Origin = origin,
			Direction = direction,
			TargetPosition = targetPosition,
		}
	end

	remote:FireServer(intent, payload)
end

local function releaseM2IfHeld(): ()
	if not _isHoldingM2 then
		return
	end
	_isHoldingM2 = false
	_isChargingM2 = false
	InputController:SendIntent("M2Release")
end

function InputController:Start(): ()
	if _inputConn ~= nil then
		return
	end

	local gameRemotes = Remotes.GetGameRemotes()
	_combatIntentRemote = gameRemotes.CombatIntent

	local localPlayer = Players.LocalPlayer
	if localPlayer ~= nil then
		disableAutoRotate(localPlayer.Character)
		_charAddedConn = localPlayer.CharacterAdded:Connect(function(character: Model)
			stopLocalLunge(nil, false)
			_isDashing = false
			_swingLockedUntil = 0
			_isControlLocked = false
			_isChargingM2 = false
			_lastSnappedFacingXZ = nil
			disableAutoRotate(character)
		end)
	end

	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
	_runStateConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)

	RunService:BindToRenderStep(FACING_RENDER_STEP_NAME, Enum.RenderPriority.Input.Value + 10, updateInstantFacing)

	_inputConn = UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
		if gameProcessedEvent or UiModalState:IsAnyModalOpen() then
			return
		end

		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			InputController:SendIntent("M1")
		elseif input.UserInputType == Enum.UserInputType.MouseButton2 then
			if not _isHoldingM2 then
				_isHoldingM2 = true
				InputController:SendIntent("M2Start")
			end
		elseif input.KeyCode == Enum.KeyCode.Q then
			InputController:SendIntent("Dash")
		elseif input.KeyCode == Enum.KeyCode.F then
			InputController:SendIntent("Parry")
		elseif input.KeyCode == Enum.KeyCode.One then
			InputController:SendIntent("Scroll1")
		elseif input.KeyCode == Enum.KeyCode.Two then
			InputController:SendIntent("Scroll2")
		end
	end)

	_inputEndedConn = UserInputService.InputEnded:Connect(function(input: InputObject, _gameProcessedEvent: boolean)
		if input.UserInputType == Enum.UserInputType.MouseButton2 then
			releaseM2IfHeld()
		end
	end)

	_focusReleasedConn = UserInputService.WindowFocusReleased:Connect(function()
		releaseM2IfHeld()
	end)

	_modalUnsub = UiModalState:OnChanged(function(anyOpen: boolean)
		if anyOpen then
			releaseM2IfHeld()
		end
	end)
end

function InputController:Stop(): ()
	releaseM2IfHeld()
	pcall(function()
		RunService:UnbindFromRenderStep(FACING_RENDER_STEP_NAME)
	end)
	if _inputConn ~= nil then
		_inputConn:Disconnect()
		_inputConn = nil
	end
	if _inputEndedConn ~= nil then
		_inputEndedConn:Disconnect()
		_inputEndedConn = nil
	end
	if _focusReleasedConn ~= nil then
		_focusReleasedConn:Disconnect()
		_focusReleasedConn = nil
	end
	if _charAddedConn ~= nil then
		_charAddedConn:Disconnect()
		_charAddedConn = nil
	end
	if _presentationConn ~= nil then
		_presentationConn:Disconnect()
		_presentationConn = nil
	end
	if _runStateConn ~= nil then
		_runStateConn:Disconnect()
		_runStateConn = nil
	end
	if _modalUnsub ~= nil then
		_modalUnsub()
		_modalUnsub = nil
	end
	stopLocalLunge(nil, true)
	_isHoldingM2 = false
	_isDashing = false
	_swingLockedUntil = 0
	_isControlLocked = false
	_isChargingM2 = false
end

return InputController
