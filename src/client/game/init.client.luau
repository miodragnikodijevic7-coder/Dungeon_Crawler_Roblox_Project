--!strict

-- Minimal Game client debug bootstrap (zero UI/VFX/SFX).
-- Starts DebugPresentation (logs PresentationEvent & RunStateSync) and InputController (M1, M2, Q, F, 1/2).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local DebugPresentation = require(script.DebugPresentation)
local InputController = require(script.InputController)

DebugPresentation:Start()
InputController:Start()

local gameRemotes = Remotes.GetGameRemotes()
gameRemotes.MapAction:FireServer("RequestSync")

print("[GameClient] Debug stubs ready (M1, M2, Q=Dash, F=Parry, 1/2=Scrolls)")
