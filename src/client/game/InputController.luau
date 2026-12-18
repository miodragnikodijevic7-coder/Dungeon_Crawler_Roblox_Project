--!strict

-- Game client input controller (full 360° XZ character-facing aim; zero mouse/camera raycasting).
-- Maps M1, M2, Q (Dash), F (Parry), and 1/2 (Scroll1/Scroll2) to CombatIntent RemoteEvent
-- strictly from HumanoidRootPart, attaching flattened XZ MoveDirection (or LookVector when idle)
-- and snapping local HRP XZ yaw on attack/ability/dash start for instant 360° kiting responsiveness.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local UiModalState = require(script.Parent.Presentation.UiModalState)

export type ClientCombatIntent = "M1" | "M2" | "M2Start" | "M2Release" | "Dash" | "Parry" | "Scroll1" | "Scroll2"

export type IntentPayload = {
	Origin: CFrame?,
	Direction: Vector3?,
	TargetPosition: Vector3?,
}

local DEFAULT_FACING_TARGET_RANGE = 14
local MOVE_DIRECTION_THRESHOLD = 0.1
local YAW_ALIGNED_DOT_THRESHOLD = 0.995

local _inputConn: RBXScriptConnection? = nil
local _inputEndedConn: RBXScriptConnection? = nil
local _focusReleasedConn: RBXScriptConnection? = nil
local _modalUnsub: (() -> ())? = nil
local _isHoldingM2 = false
local _combatIntentRemote: RemoteEvent? = nil

local function flattenXZ(vec: Vector3): Vector3
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return Vector3.new(0, 0, -1)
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

local function getCharacterFacingSnapshot(intent: ClientCombatIntent): (CFrame?, Vector3?, Vector3?)
	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return nil, nil, nil
	end

	local character = localPlayer.Character
	if character == nil then
		return nil, nil, nil
	end

	local hrp = character:FindFirstChild("HumanoidRootPart")
	if hrp == nil or not hrp:IsA("BasePart") then
		return nil, nil, nil
	end

	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local flatLook = flattenXZ(hrp.CFrame.LookVector)
	local intendedDir = flatLook
	local hasMoveInput = false

	-- Use flattened XZ MoveDirection when actively moving, else current XZ LookVector (never mouse/camera raycast).
	if humanoid ~= nil and humanoid.MoveDirection.Magnitude > MOVE_DIRECTION_THRESHOLD then
		local flatMove = Vector3.new(humanoid.MoveDirection.X, 0, humanoid.MoveDirection.Z)
		if flatMove.Magnitude > 1e-4 then
			intendedDir = flatMove.Unit
			hasMoveInput = true
		end
	end

	local origin = hrp.CFrame
	local direction = flatLook
	local targetPosition: Vector3? = nil

	if shouldSnapFacing(intent) then
		direction = intendedDir

		-- Immediately orient local HumanoidRootPart XZ yaw toward intended direction when misaligned,
		-- preserving AssemblyLinearVelocity so dashing/kiting while moving in WASD never loses momentum.
		if
			hasMoveInput
			and flatLook:Dot(intendedDir) < YAW_ALIGNED_DOT_THRESHOLD
			and (humanoid == nil or (humanoid.Health > 0 and humanoid.WalkSpeed > 0.1))
		then
			local pos = hrp.Position
			local prevVel = hrp.AssemblyLinearVelocity
			local snappedCF = CFrame.lookAt(pos, pos + intendedDir, Vector3.yAxis)
			hrp.CFrame = snappedCF
			hrp.AssemblyLinearVelocity = prevVel
			origin = snappedCF
		end

		if intent ~= "Dash" then
			-- Strictly HumanoidRootPart-originated forward point (zero mouse or camera raycasting).
			targetPosition = hrp.Position + intendedDir * DEFAULT_FACING_TARGET_RANGE
		end
	end

	return origin, direction, targetPosition
end

local InputController = {}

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
	InputController:SendIntent("M2Release")
end

function InputController:Start(): ()
	if _inputConn ~= nil then
		return
	end

	_combatIntentRemote = Remotes.GetGameRemotes().CombatIntent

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
	if _modalUnsub ~= nil then
		_modalUnsub()
		_modalUnsub = nil
	end
	_isHoldingM2 = false
end

return InputController
