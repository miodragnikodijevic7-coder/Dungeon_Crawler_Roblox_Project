--!strict

-- Game client bootstrap.
-- Initializes ContentRegistry, starts Presentation mediums (AnimationRouter, VfxRouter, SfxRouter, CombatHud),
-- wires InputController, and keeps DebugPresentation toggleable (OFF by default; press F8 to toggle).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local DebugPresentation = require(script.DebugPresentation)
local InputController = require(script.InputController)
local AnimationRouter = require(script.Presentation.AnimationRouter)
local CombatHud = require(script.Presentation.CombatHud)
local SfxRouter = require(script.Presentation.SfxRouter)
local VfxRouter = require(script.Presentation.VfxRouter)

ContentRegistry:Init()

AnimationRouter:Start()
VfxRouter:Start()
SfxRouter:Start()
CombatHud:Start()
InputController:Start()

-- Keep DebugPresentation OFF by default for clean Output; F8 toggles logging on/off at runtime.
UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
	if gameProcessedEvent then
		return
	end
	if input.KeyCode == Enum.KeyCode.F8 then
		local nowEnabled = DebugPresentation:Toggle()
		print(string.format("[GameClient] DebugPresentation %s", if nowEnabled then "ENABLED" else "DISABLED"))
	end
end)

local gameRemotes = Remotes.GetGameRemotes()
gameRemotes.MapAction:FireServer("RequestSync")
