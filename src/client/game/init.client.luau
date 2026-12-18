--!strict

-- Game client bootstrap.
-- Initializes ContentRegistry, starts Presentation mediums (AnimationRouter, VfxRouter, SfxRouter,
-- CameraController, ShadowController, AtmosphereRouter, CombatHud) and Run Loop UI mediums (MapUi,
-- EncounterUi, CampfireUi, ExtractionUi), wires InputController (modal-guarded), and binds runtime & Studio keys:
--   - M: Toggle Act Map DAG (clickable in MapSelect, read-only peek during combat).
--   - F6 (Studio only): Step through rooms / complete current node / descend into next Act.
--   - F7 (Studio only): Toggle Steep Isometric 2.5D camera <-> default Roblox orbit free-cam.
--   - F8: Toggle DebugPresentation output logging (OFF by default).
--   - F9 (Studio only, bound inside CameraController): Swap SteepIso25D <-> Side25D camera presets live.

local Players = game:GetService("Players")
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
local CampfireUi = require(script.Presentation.CampfireUi)
local CombatHud = require(script.Presentation.CombatHud)
local EncounterUi = require(script.Presentation.EncounterUi)
local ExtractionUi = require(script.Presentation.ExtractionUi)
local MapUi = require(script.Presentation.MapUi)
local SfxRouter = require(script.Presentation.SfxRouter)
local ShadowController = require(script.Presentation.ShadowController)
local TelegraphRouter = require(script.Presentation.TelegraphRouter)
local UiModalState = require(script.Presentation.UiModalState)
local VfxRouter = require(script.Presentation.VfxRouter)

ContentRegistry:Init()

AnimationRouter:Start()
VfxRouter:Start()
SfxRouter:Start()
TelegraphRouter:Start()
AtmosphereRouter:Start()
CameraController:Start()
ShadowController:Start()
CombatHud:Start()

-- Start Run Loop UI mediums (Pass 2B) before requesting initial RunStateSync.
EncounterUi:Start()
CampfireUi:Start()
ExtractionUi:Start()
MapUi:Start()

InputController:Start()

local gameRemotes = Remotes.GetGameRemotes()

-- Sync Lobby UI modal state in combined dev mode and guarantee unblock when ArenaLoaded fires.
local localPlayer = Players.LocalPlayer
if localPlayer ~= nil then
	UiModalState:SetModalOpen("Lobby", localPlayer:GetAttribute("LobbyUiOpen") == true)
	localPlayer:GetAttributeChangedSignal("LobbyUiOpen"):Connect(function()
		UiModalState:SetModalOpen("Lobby", localPlayer:GetAttribute("LobbyUiOpen") == true)
	end)
end

gameRemotes.PresentationEvent.OnClientEvent:Connect(function(eventType: unknown)
	if eventType == "ArenaLoaded" then
		if localPlayer ~= nil then
			localPlayer:SetAttribute("LobbyUiOpen", false)
		end
		UiModalState:SetModalOpen("Lobby", false)
	end
end)

-- Runtime & Studio keybinds (DebugPresentation OFF by default for clean Output).
UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
	if UserInputService:GetFocusedTextBox() ~= nil then
		return
	end

	-- Allow M to close MapUi even if Roblox marked modal UI input as processed.
	if input.KeyCode == Enum.KeyCode.M then
		if MapUi:IsOpen() or not gameProcessedEvent then
			MapUi:Toggle()
		end
		return
	end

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
				if orbitEnabled then "STUDIO ORBIT (Custom)" else CameraController:GetActivePreset()
			)
		)
	elseif input.KeyCode == Enum.KeyCode.F6 and RunService:IsStudio() then
		gameRemotes.MapAction:FireServer("StudioStepRoom")
	end
end)

gameRemotes.MapAction:FireServer("RequestSync")
