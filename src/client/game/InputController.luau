--!strict

-- Game client input controller.
-- Maps M1, M2, Q (Dash), F (Parry), and 1/2 (Scroll1/Scroll2) to CombatIntent RemoteEvent
-- with live mouse/cursor world TargetPosition raycasting (and MoveDirection for Dash).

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

local DEFAULT_AIM_DISTANCE = 60
local MAX_AIM_RAY_DISTANCE = 250

local _inputConn: RBXScriptConnection? = nil
local _combatIntentRemote: RemoteEvent? = nil

local function buildAimRaycastParams(character: Model?): RaycastParams
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.RespectCanCollide = false

	local exclude: { Instance } = {}
	if character ~= nil then
		table.insert(exclude, character)
	end
	local vfxFolder = Workspace:FindFirstChild("CombatVfx")
	if vfxFolder ~= nil then
		table.insert(exclude, vfxFolder)
	end
	local projFolder = Workspace:FindFirstChild("CombatProjectiles")
	if projFolder ~= nil then
		table.insert(exclude, projFolder)
	end

	params.FilterDescendantsInstances = exclude
	return params
end

local function computeMouseWorldTarget(origin: CFrame?, character: Model?): Vector3?
	local camera = Workspace.CurrentCamera
	if camera == nil then
		return nil
	end

	local mouseLocation = UserInputService:GetMouseLocation()
	local unitRay = camera:ViewportPointToRay(mouseLocation.X, mouseLocation.Y)
	local rayDir = unitRay.Direction
	if rayDir.Magnitude < 1e-4 then
		return nil
	end

	local rayParams = buildAimRaycastParams(character)
	local hit = Workspace:Raycast(unitRay.Origin, rayDir.Unit * MAX_AIM_RAY_DISTANCE, rayParams)
	if hit ~= nil then
		return hit.Position
	end

	-- Fallback: intersect horizontal plane at character height when aiming toward open sky/horizon.
	if origin ~= nil and math.abs(rayDir.Y) > 1e-4 then
		local planeT = (origin.Position.Y - unitRay.Origin.Y) / rayDir.Y
		if planeT > 0 and planeT <= MAX_AIM_RAY_DISTANCE then
			return unitRay.Origin + rayDir * planeT
		end
	end

	return unitRay.Origin + rayDir.Unit * DEFAULT_AIM_DISTANCE
end

local function getAimSnapshot(intent: ClientCombatIntent): (CFrame?, Vector3?, Vector3?)
	local origin: CFrame? = nil
	local direction: Vector3? = nil
	local character: Model? = nil
	local humanoid: Humanoid? = nil

	local localPlayer = Players.LocalPlayer
	if localPlayer ~= nil then
		character = localPlayer.Character
		if character ~= nil then
			local hrp = character:FindFirstChild("HumanoidRootPart")
			if hrp ~= nil and hrp:IsA("BasePart") then
				origin = hrp.CFrame
				direction = hrp.CFrame.LookVector
			end
			local hum = character:FindFirstChildOfClass("Humanoid")
			if hum ~= nil then
				humanoid = hum
			end
		end
	end

	local targetPosition = computeMouseWorldTarget(origin, character)

	if intent == "Dash" then
		-- Dash prefers active WASD movement direction; falls back to flattened look/aim direction.
		if humanoid ~= nil and humanoid.MoveDirection.Magnitude > 0.1 then
			local flatMove = Vector3.new(humanoid.MoveDirection.X, 0, humanoid.MoveDirection.Z)
			if flatMove.Magnitude > 1e-4 then
				direction = flatMove.Unit
			end
		elseif origin ~= nil and targetPosition ~= nil then
			local flatAim = Vector3.new(targetPosition.X - origin.Position.X, 0, targetPosition.Z - origin.Position.Z)
			if flatAim.Magnitude > 1e-3 then
				direction = flatAim.Unit
			end
		end
	else
		if origin ~= nil and targetPosition ~= nil then
			local aimDelta = targetPosition - origin.Position
			if aimDelta.Magnitude > 1e-3 then
				direction = aimDelta.Unit
			end
		else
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
		end
	end

	if targetPosition == nil and origin ~= nil and direction ~= nil then
		targetPosition = origin.Position + direction * DEFAULT_AIM_DISTANCE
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
		local origin, direction, targetPosition = getAimSnapshot(intent)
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
