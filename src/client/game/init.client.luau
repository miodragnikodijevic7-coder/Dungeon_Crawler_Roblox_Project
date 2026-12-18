--!strict

-- Game client bootstrap.
-- Initializes ContentRegistry, starts Presentation mediums (AnimationRouter, VfxRouter, SfxRouter,
-- CameraController, AtmosphereRouter, CombatHud), wires InputController, and binds Studio debug keys:
--   - F6 (Studio only): Step through rooms / complete current node / descend into next Act before Pass 2B Map UI.
--   - F7 (Studio only): Toggle 2.5D angled camera <-> default Roblox orbit camera.
--   - F8: Toggle DebugPresentation output logging (OFF by default).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local DebugPresentation = require(script.DebugPresentation)
local InputController = require(script.InputController)
local AnimationRouter = require(script.Presentation.AnimationRouter)
local AtmosphereRouter = require(script.Presentation.AtmosphereRouter)
local CameraController = require(script.Presentation.CameraController)
local CombatHud = require(script.Presentation.CombatHud)
local SfxRouter = require(script.Presentation.SfxRouter)
local VfxRouter = require(script.Presentation.VfxRouter)

ContentRegistry:Init()

AnimationRouter:Start()
VfxRouter:Start()
SfxRouter:Start()
AtmosphereRouter:Start()
CameraController:Start()
CombatHud:Start()
InputController:Start()

local gameRemotes = Remotes.GetGameRemotes()

-- Studio & runtime debug keybinds (DebugPresentation OFF by default for clean Output).
UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
	if gameProcessedEvent then
		return
	end
	if input.KeyCode == Enum.KeyCode.F8 then
		local nowEnabled = DebugPresentation:Toggle()
		print(string.format("[GameClient] DebugPresentation %s", if nowEnabled then "ENABLED" else "DISABLED"))
	elseif input.KeyCode == Enum.KeyCode.F7 and RunService:IsStudio() then
		local orbitEnabled = CameraController:ToggleDebugOrbit()
		print(
			string.format(
				"[GameClient] Camera mode: %s",
				if orbitEnabled then "STUDIO ORBIT (Custom)" else "2.5D SIDE-FOLLOW"
			)
		)
	elseif input.KeyCode == Enum.KeyCode.F6 and RunService:IsStudio() then
		gameRemotes.MapAction:FireServer("StudioStepRoom")
	end
end)

gameRemotes.MapAction:FireServer("RequestSync")
