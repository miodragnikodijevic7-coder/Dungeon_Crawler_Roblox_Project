--!strict

-- Minimal Game client input controller (zero UI/VFX/SFX).
-- Maps M1, M2, Q (Dash), F (Parry), and 1/2 (Scroll1/Scroll2) to CombatIntent RemoteEvent.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

export type ClientCombatIntent = "M1" | "M2" | "Dash" | "Parry" | "Scroll1" | "Scroll2"

export type IntentPayload = {
	Origin: CFrame?,
	Direction: Vector3?,
	TargetPosition: Vector3?,
}

local DEFAULT_AIM_DISTANCE = 20

local _inputConn: RBXScriptConnection? = nil
local _combatIntentRemote: RemoteEvent? = nil

local function getAimSnapshot(): (CFrame?, Vector3?, Vector3?)
	local origin: CFrame? = nil
	local direction: Vector3? = nil

	local localPlayer = Players.LocalPlayer
	if localPlayer ~= nil then
		local character = localPlayer.Character
		if character ~= nil then
			local hrp = character:FindFirstChild("HumanoidRootPart")
			if hrp ~= nil and hrp:IsA("BasePart") then
				origin = hrp.CFrame
				direction = hrp.CFrame.LookVector
			end
		end
	end

	local camera = Workspace.CurrentCamera
	if camera ~= nil then
		local camLook = camera.CFrame.LookVector
		if camLook.Magnitude > 1e-4 then
			direction = camLook.Unit
		end
		if origin == nil then
			origin = camera.CFrame
		end
	end

	local targetPosition: Vector3? = nil
	if origin ~= nil and direction ~= nil then
		targetPosition = origin.Position + direction * DEFAULT_AIM_DISTANCE
	end

	return origin, direction, targetPosition
end

local InputController = {}

function InputController:SendIntent(intent: ClientCombatIntent, payloadOverride: IntentPayload?): ()
	local remote = _combatIntentRemote
	if remote == nil then
		remote = Remotes.GetGameRemotes().CombatIntent
		_combatIntentRemote = remote
	end

	local payload: IntentPayload
	if payloadOverride ~= nil then
		payload = payloadOverride
	else
		local origin, direction, targetPosition = getAimSnapshot()
		payload = {
			Origin = origin,
			Direction = direction,
			TargetPosition = targetPosition,
		}
	end

	remote:FireServer(intent, payload)
end

function InputController:Start(): ()
	if _inputConn ~= nil then
		return
	end

	_combatIntentRemote = Remotes.GetGameRemotes().CombatIntent

	_inputConn = UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
		if gameProcessedEvent then
			return
		end

		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			InputController:SendIntent("M1")
		elseif input.UserInputType == Enum.UserInputType.MouseButton2 then
			InputController:SendIntent("M2")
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
end

function InputController:Stop(): ()
	if _inputConn ~= nil then
		_inputConn:Disconnect()
		_inputConn = nil
	end
end

return InputController
