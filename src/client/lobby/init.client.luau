--!strict

-- Lobby client bootstrap.
-- Initializes ContentRegistry and mounts the modular Vespera LobbyUi ScreenGui wired to
-- LobbyAction, LoadoutAction, MetaShopAction, and LobbyStateSync.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)

local LobbyUi = require(script.LobbyUi)

ContentRegistry:Init()
LobbyUi:Start()
